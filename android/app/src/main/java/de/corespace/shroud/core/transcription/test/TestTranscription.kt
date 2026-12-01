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
import kotlinx.coroutines.withContext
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
 * at once. Qwen and Whisper engines are each created once, wrapped in [TimedEngine] and reused;
 * switching family releases the one that is no longer used.
 */
class TestTranscription(
    private val prefs: SharedPreferences,
    private val seal: StorageSeal,
    /** Builds the test session around its first engine; later engines are swapped in with `use`. */
    private val newSession: (TranscriptionEngine) -> TranscriptionSession,
    /** The test path's own Qwen3-ASR engine (`sherpa-qwen3-test`, never downloads), or null when there is none. Called at most once. */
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
    /** The global language pin, or null on Automatic. Read for a Whisper test model only; a Qwen run gets its language from [run]. */
    private val pinnedLanguage: () -> String?,
    /** The process's peak resident memory in bytes. */
    private val peakMemoryBytes: () -> Long,
    /** Lowers that peak to the current resident memory, where the kernel allows; called as each run starts. */
    private val resetPeakMemory: () -> Unit = {},
    /** Monotonic nanoseconds, for the engine's transcribe time ([TimedEngine]). */
    private val clock: () -> Long,
    private val scope: CoroutineScope,
    /** The debug model slot shared with normal transcription, or null. Releases from a suspending context run inside it. */
    private val slot: TranscriptionModelSlot? = null,
) {
    private val qwen by lazy { qwenEngine()?.let { TimedEngine(it, clock) } }
    private val whisper by lazy { TimedEngine(whisperTestEngine(), clock) }

    private val _selectedModel = MutableStateFlow(TranscriptionModelId.fromRaw(prefs.getString(MODEL_KEY, null)))

    /** The test model, or null for Off. */
    val selectedModel: StateFlow<TranscriptionModelId?> = _selectedModel.asStateFlow()

    private val _states = MutableStateFlow<Map<String, TestTranscriptState>>(emptyMap())

    private val _languageHintEnabled = MutableStateFlow(prefs.getBoolean(LANGUAGE_HINT_KEY, true))

    /**
     * Settings › Developer's "Tell the model the language" switch, kept in [prefs] under
     * [LANGUAGE_HINT_KEY]; on when never set. The caller of [run] reads it and, when it is off,
     * passes no hint at all, not even the pin: off means the model detects the language, full stop.
     */
    val languageHintEnabled: StateFlow<Boolean> = _languageHintEnabled.asStateFlow()

    /** Sets [languageHintEnabled]. Runs in progress and finished results stay; the next run reads the new value. */
    fun setLanguageHintEnabled(enabled: Boolean) {
        _languageHintEnabled.value = enabled
        if (!seal.isSealed) prefs.edit(commit = true) { putBoolean(LANGUAGE_HINT_KEY, enabled) }
    }

    /** Per message id: where its test run stands. Memory only. */
    val states: StateFlow<Map<String, TestTranscriptState>> = _states.asStateFlow()

    /**
     * Guards [jobs], [session], [current], [warmModel], [releases] and every write to [_states] and [_selectedModel]. Nothing
     * suspends while it is held. A running job writes a state only while it is still its message's
     * job in [jobs], so [cancel], [clear] and [select] cannot be undone by a late write.
     */
    private val lock = Any()
    private val swap = Mutex()
    private val jobs = HashMap<String, Job>()
    private var session: TranscriptionSession? = null
    private var current: TranscriptionEngine? = null

    /**
     * The model the test session holds as far as this coordinator knows; picks a run's first state.
     * Conservative: forgotten when any release starts, even one that then fails. The session's
     * `isPrepared` cannot tell this: its ready marker stays true after the model was freed.
     */
    private var warmModel: TranscriptionModelId? = null

    /** Bumped by every release, so a load that raced one does not mark its model warm. */
    private var releases = 0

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
     *
     * [languageHint] is the ISO 639-1 code a Qwen3-ASR test model is told, or null to let it detect
     * the language. The caller works it out (`TestLanguageHint.forRun`, from the pin, the chat's
     * usual language and the phone's languages), so this coordinator never sees a language history.
     * A Whisper test model ignores it and gets the global pin only, as before: forcing a language
     * on Whisper would compare something other than its normal detection.
     */
    fun run(messageId: String, audio: ByteArray, languageHint: String?) {
        synchronized(lock) {
            val model = _selectedModel.value ?: return
            if (jobs[messageId]?.isActive == true) return
            val ready = warmModel == model
            _states.update { it + (messageId to if (ready) TestTranscriptState.Transcribing else TestTranscriptState.LoadingModel) }
            val job = scope.launch(start = CoroutineStart.LAZY) { execute(messageId, model, audio, languageHint) }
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
     * Frees the test engine's model and makes the next run load it again. Runs inside the slot when
     * the slot calls it as the evictor (through [evict]); any other caller uses [releaseInBackground].
     */
    suspend fun release() {
        val live = synchronized(lock) {
            markColdLocked()
            session
        }
        live?.release()
    }

    /**
     * The slot's `Test` evictor: [release], except that a failure to free is swallowed, so it can
     * never fail the normal transcription that triggered the eviction. The model may then still be
     * loaded; [warmModel] was already forgotten, and lock, trim and Off still release it.
     */
    suspend fun evict() {
        try {
            release()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
        }
    }

    /** [release] for callers that cannot suspend (memory trim, app lock), after any decode in progress. */
    fun releaseInBackground() {
        scope.launch { releaseAfterDecode() }
    }

    /**
     * [release] inside the slot when there is one, so it waits for a decode in progress. It frees
     * the session's engine at the moment it runs. Never call this from inside a slot block: the
     * slot is not re-entrant.
     */
    private suspend fun releaseAfterDecode() {
        if (synchronized(lock) { session } == null) return
        if (slot == null) release() else slot.run(SlotOwner.Test) { release() }
    }

    private fun markColdLocked() {
        warmModel = null
        releases += 1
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

    private suspend fun execute(messageId: String, model: TranscriptionModelId, audio: ByteArray, languageHint: String?) {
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
            // A per-run peak where the kernel allows it. A run started while another is in progress
            // lowers that run's figure too.
            resetPeakMemory()
            val pcm = decode(audio)
            val live = swapTo(engine)
            val releasesAtStart = synchronized(lock) {
                if (warmModel != model) write(messageId, me, TestTranscriptState.LoadingModel)
                releases
            }
            // A run from the menu is the user asking: a load that once ended the app is tried again.
            live.retryFailedLoad()
            live.prepare(model)
            synchronized(lock) { if (releases == releasesAtStart) warmModel = model }
            write(messageId, me, TestTranscriptState.Transcribing)
            // The engine's own transcribe only: not the slot or queue wait, nor a reload by the session.
            val span = DecodeSpan()
            val language = when (model.family) {
                TranscriptionModelFamily.Qwen3 -> languageHint
                TranscriptionModelFamily.Whisper -> pinnedLanguage()
            }
            val output = withContext(span) {
                live.transcribe(pcm, TranscriptionRequest.voiceNote(language = language))
            }
            val seconds = (span.nanos ?: error("untimed engine")) / NANOS_PER_SECOND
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
                    releaseAfterDecode()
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
            // Frees the session's engine, which is still [previous] here.
            releaseAfterDecode()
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
        const val LANGUAGE_HINT_KEY = "transcription.test.languageHint"
        const val NO_SPEECH = "No speech found"
        const val NOT_DOWNLOADED = "This test model is not downloaded."
        const val GENERIC_FAILURE = "The test model could not transcribe this note."
        /** The Qwen engine's sentence for installed files it could not load; the same text as iOS. */
        const val COULD_NOT_LOAD = "The test model could not be loaded on this phone."
        private const val SAMPLE_RATE = 16_000.0
        private const val NANOS_PER_SECOND = 1_000_000_000.0
    }
}
