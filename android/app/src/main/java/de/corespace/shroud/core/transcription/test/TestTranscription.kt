package de.corespace.shroud.core.transcription.test

import android.content.SharedPreferences
import androidx.core.content.edit
import de.corespace.shroud.core.storage.StorageSeal
import de.corespace.shroud.core.transcription.TranscriptionEngine
import de.corespace.shroud.core.transcription.TranscriptionEngineError
import de.corespace.shroud.core.transcription.TranscriptionModelFamily
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.TranscriptionModelSlot
import de.corespace.shroud.core.transcription.SlotOwner
import de.corespace.shroud.core.transcription.TranscriptionRequest
import de.corespace.shroud.core.transcription.TranscriptionSession
import de.corespace.shroud.core.transcription.family
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.job
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlin.coroutines.coroutineContext

/**
 * Debug-only: runs a second model (Qwen3-ASR, or a second Whisper instance) on a voice note so the
 * owner can compare it with the normal transcript. The results live in [states], in memory only.
 *
 * It is handed only what it needs: a session for the test model, the two engines, a PCM decoder
 * and a few readers. It has no message store, no way to share or send a transcript and no
 * per-chat language history, so a test result cannot reach any of them. It keeps no file and
 * writes no log; failures reach [states] as fixed sentences, never as exception text.
 *
 * The chosen model is kept in [prefs] under [MODEL_KEY]; a missing or unknown value is Off (null).
 * The test session shares the model slot with normal transcription, so the two never hold a model
 * at once. Qwen and Whisper engines are each created once and reused; switching family releases
 * the one that is no longer used.
 */
class TestTranscription(
    private val prefs: SharedPreferences,
    private val seal: StorageSeal,
    /** Builds the test session around its first engine; later engines are swapped in with `use`. */
    private val newSession: (TranscriptionEngine) -> TranscriptionSession,
    /** The Qwen3-ASR engine, or null where it does not exist (a release build). Called at most once. */
    qwenEngine: () -> TranscriptionEngine?,
    /** The second Whisper instance, with its own ready marker. Called at most once. */
    whisperTestEngine: () -> TranscriptionEngine,
    /** True when [model]'s Qwen files are on disk. */
    private val qwenInstalled: (TranscriptionModelId) -> Boolean,
    /** True when [model]'s Whisper file is on disk; checked first so a run never starts a download. */
    private val whisperInstalled: (TranscriptionModelId) -> Boolean,
    /** 16 kHz mono PCM of the voice note's container. */
    private val decode: suspend (ByteArray) -> FloatArray,
    /** The cleaning the normal transcript gets. */
    private val clean: (String) -> String,
    /** The global language pin, or null on Automatic. */
    private val pinnedLanguage: () -> String?,
    /** The process's peak resident memory in bytes. */
    private val peakMemoryBytes: () -> Long,
    /** Monotonic nanoseconds. */
    private val clock: () -> Long,
    private val scope: CoroutineScope,
    /** The debug model slot shared with normal transcription, or null. Releases from a suspending context run inside it. */
    private val slot: TranscriptionModelSlot? = null,
) {
    private val qwen by lazy(qwenEngine)
    private val whisper by lazy(whisperTestEngine)

    private val _selectedModel = MutableStateFlow(TranscriptionModelId.fromRaw(prefs.getString(MODEL_KEY, null)))

    /** The test model, or null for Off. */
    val selectedModel: StateFlow<TranscriptionModelId?> = _selectedModel.asStateFlow()

    private val _states = MutableStateFlow<Map<String, TestTranscriptState>>(emptyMap())

    /** Per message id: where its test run stands. Memory only. */
    val states: StateFlow<Map<String, TestTranscriptState>> = _states.asStateFlow()

    /**
     * Guards [jobs], [session], [current] and every write to [_states] and [_selectedModel]. Nothing
     * suspends while it is held. A running job writes a state only while it is still its message's
     * job in [jobs], so [cancel], [clear] and [select] cannot be undone by a late write.
     */
    private val lock = Any()
    private val swap = Mutex()
    private val jobs = HashMap<String, Job>()
    private var session: TranscriptionSession? = null
    private var current: TranscriptionEngine? = null

    /** Chooses the test model; null is Off. A change cancels every run and clears [states]. Off also frees the engine. */
    fun select(model: TranscriptionModelId?) {
        synchronized(lock) {
            if (model == _selectedModel.value) return
            if (model == null) {
                prefs.edit(commit = true) { remove(MODEL_KEY) }
            } else if (!seal.isSealed) {
                prefs.edit(commit = true) { putString(MODEL_KEY, model.raw) }
            }
            _selectedModel.value = model
            clearLocked()
        }
        if (model == null) releaseInBackground()
    }

    /**
     * Starts a test run of [audio] for [messageId]. Ignored with no model selected or while that
     * message already has a run in progress; a finished run (done or failed) starts again.
     */
    fun run(messageId: String, audio: ByteArray) {
        synchronized(lock) {
            val model = _selectedModel.value ?: return
            if (jobs[messageId]?.isActive == true) return
            val ready = session?.let { it.isPrepared && it.selectedModel == model } == true
            _states.update { it + (messageId to if (ready) TestTranscriptState.Transcribing else TestTranscriptState.LoadingModel) }
            val job = scope.launch(start = CoroutineStart.LAZY) { execute(messageId, model, audio) }
            jobs[messageId] = job
            job.invokeOnCompletion { synchronized(lock) { if (jobs[messageId] === job) jobs.remove(messageId) } }
            job.start()
        }
    }

    /** Stops [messageId]'s run, if any, and removes its state. */
    fun cancel(messageId: String) {
        synchronized(lock) {
            jobs.remove(messageId)?.cancel()
            _states.update { it - messageId }
        }
    }

    /** Cancels every run and empties [states]. */
    fun clear() {
        synchronized(lock) { clearLocked() }
    }

    /**
     * The app locked: drops every run and result, so no transcript text stays in memory behind the
     * lock, and frees the model. Memory pressure alone only calls [releaseInBackground].
     */
    fun onAppLocked() {
        clear()
        releaseInBackground()
    }

    /**
     * Frees the test engine's model. This is the slot's own evictor, which already runs inside the
     * slot; any other caller uses [releaseInBackground].
     */
    suspend fun release() {
        synchronized(lock) { session }?.release()
    }

    /** [release] for callers that cannot suspend (memory trim, app lock), after any decode in progress. */
    fun releaseInBackground() {
        scope.launch { releaseAfterDecode(synchronized(lock) { current }) }
    }

    /**
     * Releases [engine] inside the slot when there is one, so it waits for a decode in progress.
     * Never call this from inside a slot block: the slot is not re-entrant.
     */
    private suspend fun releaseAfterDecode(engine: TranscriptionEngine?) {
        if (engine == null) return
        if (slot == null) engine.release() else slot.run(SlotOwner.Test) { engine.release() }
    }

    private fun clearLocked() {
        jobs.values.forEach { it.cancel() }
        jobs.clear()
        _states.value = emptyMap()
    }

    /** Writes [state] for [messageId] only while [job] is still that message's run. */
    private fun write(messageId: String, job: Job, state: TestTranscriptState) {
        synchronized(lock) {
            if (jobs[messageId] === job) _states.update { it + (messageId to state) }
        }
    }

    private suspend fun execute(messageId: String, model: TranscriptionModelId, audio: ByteArray) {
        val me = coroutineContext.job
        try {
            val engine = engineFor(model)
            val installed = when (model.family) {
                TranscriptionModelFamily.Qwen3 -> qwenInstalled(model)
                TranscriptionModelFamily.Whisper -> whisperInstalled(model)
            }
            if (engine == null || !installed) {
                write(messageId, me, TestTranscriptState.Failed(NOT_DOWNLOADED))
                return
            }
            val pcm = decode(audio)
            val live = swapTo(engine)
            if (!live.isPrepared) write(messageId, me, TestTranscriptState.LoadingModel)
            live.prepare(model)
            write(messageId, me, TestTranscriptState.Transcribing)
            val started = clock()
            val output = live.transcribe(pcm, TranscriptionRequest.voiceNote(language = pinnedLanguage()))
            val seconds = (clock() - started) / NANOS_PER_SECOND
            val text = clean(output.text)
            write(
                messageId, me,
                if (text.isEmpty()) {
                    TestTranscriptState.Failed(NO_SPEECH)
                } else {
                    TestTranscriptState.Done(
                        TestTranscriptResult(
                            modelName = modelName(model),
                            text = text,
                            language = output.language,
                            audioSeconds = pcm.size / SAMPLE_RATE,
                            decodeSeconds = seconds,
                            peakMemoryBytes = peakMemoryBytes(),
                        ),
                    )
                },
            )
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (e: Throwable) {
            val sentence = (e as? TranscriptionEngineError)?.message?.takeIf { it.isNotBlank() } ?: GENERIC_FAILURE
            write(messageId, me, TestTranscriptState.Failed(sentence))
            // A load that ran out of memory must not leave the half-loaded model behind.
            if (e is Error) {
                try {
                    releaseAfterDecode(synchronized(lock) { current })
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Throwable) {
                }
            }
        }
    }

    private fun engineFor(model: TranscriptionModelId): TranscriptionEngine? = when (model.family) {
        TranscriptionModelFamily.Qwen3 -> qwen
        TranscriptionModelFamily.Whisper -> whisper
    }

    /**
     * The test session on [engine]; the engine it leaves is released first so two models never sit
     * in memory. Serialised by [swap]; the suspending calls run outside [lock].
     */
    private suspend fun swapTo(engine: TranscriptionEngine): TranscriptionSession = swap.withLock {
        val (live, previous) = synchronized(lock) {
            val existing = session
            if (existing == null) {
                val created = newSession(engine)
                session = created
                current = engine
                created to null
            } else {
                existing to current
            }
        }
        if (previous != null && previous !== engine) {
            releaseAfterDecode(previous)
            live.use(engine)
            synchronized(lock) { current = engine }
        }
        live
    }

    companion object {
        /** How a test model is named beside a result: "Qwen3-ASR 0.6B", "Whisper Base". */
        fun modelName(model: TranscriptionModelId): String =
            if (model.family == TranscriptionModelFamily.Whisper) "Whisper ${model.displayName}" else model.displayName

        const val MODEL_KEY = "transcription.test.model"
        const val NO_SPEECH = "No speech found"
        const val NOT_DOWNLOADED = "This test model is not downloaded."
        const val GENERIC_FAILURE = "The test model could not transcribe this note."
        private const val SAMPLE_RATE = 16_000.0
        private const val NANOS_PER_SECOND = 1_000_000_000.0
    }
}
