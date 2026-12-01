package de.corespace.shroud.core.transcription

import android.content.SharedPreferences
import androidx.core.content.edit
import de.corespace.shroud.core.storage.StorageSeal
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlin.coroutines.coroutineContext

/**
 * App-wide owner of the active engine and the loaded model (iOS `TranscriptionSession`,
 * `TranscriptionSession.swift:11-123`). [prepare] is single-flight per model: a second caller
 * waits on the first, and a failure leaves the flight clear so the next call retries.
 * Transcriptions run one at a time, in the order they arrived (the queue mutex is fair).
 *
 * Prefs `<modelKey>` and `transcription.<engine id>.ready` live in `shroud.voice` and are kept
 * across Log Out. The app's session ([forApp]) reads [QWEN_MODEL_KEY] and runs only
 * [TranscriptionModelId.appModels]; `transcription.model`, where Whisper builds stored `base` or
 * `small`, is ignored and left in place. A test engine's id (`sherpa-qwen3-test`,
 * `whispercpp-test`) is not the app engine's `sherpa-qwen3`, so it cannot mark the app's model
 * ready. [StorageSeal] drops a write during a wipe. Model ids are not secrets.
 *
 * With a [slot] (debug builds only), [prepare] and [transcribe] each run inside
 * `slot.run(slotOwner)`, so this session never loads or decodes while the other owner does. Without
 * one the calls run directly, as before.
 *
 * With a [lock] (the app's session shares its engine's [EngineLockState]), each request takes a
 * ticket when it is made ([admission]) and is refused once the chats locked after that: before it
 * prepares, and again when its turn in the queue comes. So a note queued behind a run the lock
 * stopped never loads the model, even if its turn comes after the unlock. A refusal is the
 * generic [TranscriptionEngineError.FAILED], as the engine's own lock-abort.
 */
class TranscriptionSession(
    engine: TranscriptionEngine,
    private val prefs: SharedPreferences,
    private val seal: StorageSeal,
    private val modelKey: String = MODEL_KEY,
    private val slot: TranscriptionModelSlot? = null,
    private val slotOwner: SlotOwner = SlotOwner.Normal,
    /** The models [selectedModel] may name; a stored model outside them reads as [TranscriptionModelId.DEFAULT]. Null allows any. */
    private val models: List<TranscriptionModelId>? = null,
    /** The chat lock's state for this session's engine, or null when nothing refuses requests. */
    private val lock: EngineLockState? = null,
) {
    private val gate = Mutex()
    private val queue = Mutex()

    @Volatile
    private var engine: TranscriptionEngine = engine

    @Volatile
    private var loaded: TranscriptionModelId? = null

    /** Guards [inFlight] and [releaseOnDrain]. Nothing suspends while it is held. */
    private val drain = Any()

    /** [transcribe] calls between their start and their end, waiting ones included. */
    private var inFlight = 0

    /** Set by [releaseWhenDrained] while work was in flight; the last call to end frees the model. */
    private var releaseOnDrain = false

    private var generation = 0
    private var preparing: InFlight? = null

    /** The [download] in flight, so concurrent callers share one download. Guarded by [gate]. */
    private var downloading: InFlight? = null

    private class InFlight(
        val model: TranscriptionModelId,
        val generation: Int,
        val deferred: CompletableDeferred<Unit>,
    )

    /**
     * The [modelKey] pref (`transcription.model` by default) when it names one of [models], else
     * [TranscriptionModelId.DEFAULT] (`selectedModel`, `:34-41`).
     */
    val selectedModel: TranscriptionModelId
        get() = TranscriptionModelId.fromRaw(prefs.getString(modelKey, null))
            ?.takeIf { models == null || it in models }
            ?: TranscriptionModelId.DEFAULT

    fun selectModel(model: TranscriptionModelId) {
        if (seal.isSealed) return
        prefs.edit(commit = true) { putString(modelKey, model.raw) }
    }

    /**
     * True when this process has loaded the selected model, or a [download] or [prepare] (this
     * launch or an earlier one) finished putting its files on disk (`isPrepared`, `:51-53`). The
     * ready marker means "downloaded", never "loaded": a download-only [download] writes it too.
     */
    val isPrepared: Boolean
        get() = loaded != null || prefs.getString(readyKey(engine.id), null) == selectedModel.raw

    /**
     * Forwards to the active engine's [TranscriptionEngine.release] and forgets that a model is
     * loaded, so the next [prepare] really loads it again (as iOS `unload()` does). The ready
     * marker stays: [isPrepared] still means "was downloaded before".
     *
     * Only the debug test path calls this; the app session's evictor and its lock and trim hooks
     * call the Qwen engine's own release, and its next transcribe reloads inside the engine.
     */
    suspend fun release() {
        gate.withLock {
            loaded = null
            engine
        }.release()
    }

    /** Swaps the backend. The next [prepare] loads its model (`use`, `:27-32`). */
    suspend fun use(engine: TranscriptionEngine) {
        val flight = gate.withLock {
            generation += 1
            loaded = null
            this.engine = engine
            preparing.also { preparing = null }
        }
        flight?.deferred?.cancel()
    }

    /**
     * A ticket for a request made now: pass it to [prepare] and [transcribe] when the request has
     * more than one step (`VoiceTranscriber` decodes the audio in between), so a lock in between
     * still refuses it. Without a [lock] every ticket is admitted.
     */
    fun admission(): Long = lock?.ticket() ?: 0L

    /**
     * Memory trim: when transcriptions are in flight (running or queued), the last of them to end
     * frees the engine's model, so the notes queued at the trim are still transcribed (the user
     * asked for them) but the model they reload is not left resident in the background. With
     * nothing in flight it does nothing: the trim hook's own release has already freed the idle
     * model. Non-suspending, for the trim callback on the main thread.
     */
    fun releaseWhenDrained() {
        synchronized(drain) { if (inFlight > 0) releaseOnDrain = true }
    }

    /** Refuses a request whose [ticket] the chat lock has invalidated. */
    private fun admit(ticket: Long) {
        if (lock != null && !lock.admits(ticket)) throw TranscriptionEngineError.Failed(TranscriptionEngineError.FAILED)
    }

    /**
     * Loads [model] (or [selectedModel]). Callers for the model already in flight wait for it.
     * Failure clears the flight. Success records the ready marker unless the engine was swapped.
     * A [ticket] the chat lock invalidated is refused before anything starts.
     */
    suspend fun prepare(model: TranscriptionModelId? = null, ticket: Long = admission(), progress: ((Double) -> Unit)? = null) {
        if (slot == null) prepareBody(model, ticket, progress) else slot.run(slotOwner) { prepareBody(model, ticket, progress) }
    }

    private suspend fun prepareBody(model: TranscriptionModelId?, ticket: Long, progress: ((Double) -> Unit)?) {
        admit(ticket)
        val target = model ?: selectedModel
        val flight: InFlight
        val mine: TranscriptionEngine?
        val generationAtStart: Int
        gate.withLock {
            if (loaded == target) return
            val existing = preparing
            if (existing != null && existing.model == target) {
                flight = existing
                mine = null
                generationAtStart = existing.generation
            } else {
                generation += 1
                val created = InFlight(target, generation, CompletableDeferred())
                preparing = created
                flight = created
                mine = engine
                generationAtStart = created.generation
            }
        }
        if (mine == null) {
            flight.deferred.await()
            return
        }
        try {
            mine.prepare(target, progress)
            gate.withLock {
                if (preparing === flight) preparing = null
                if (generation == generationAtStart && engine.id == mine.id) {
                    loaded = target
                    if (!seal.isSealed) prefs.edit(commit = true) { putString(readyKey(mine.id), target.raw) }
                }
            }
            flight.deferred.complete(Unit)
        } catch (t: Throwable) {
            gate.withLock { if (preparing === flight) preparing = null }
            flight.deferred.completeExceptionally(t)
            throw t
        }
    }

    /**
     * Downloads the [selectedModel]'s files if they are missing, without loading the model
     * ([TranscriptionEngine.download]), and records the ready marker, so [isPrepared] is true with
     * nothing in memory. Concurrent callers share one download; a failure leaves it clear for the
     * next call. A [ticket] the chat lock invalidated is refused first. Runs outside the slot: it
     * loads nothing, so it cannot put two models in memory.
     */
    suspend fun download(ticket: Long = admission(), progress: ((Double) -> Unit)? = null) {
        admit(ticket)
        val target = selectedModel
        val flight: InFlight
        val mine: TranscriptionEngine?
        gate.withLock {
            val existing = downloading
            if (existing != null && existing.model == target) {
                flight = existing
                mine = null
            } else {
                val created = InFlight(target, generation, CompletableDeferred())
                downloading = created
                flight = created
                mine = engine
            }
        }
        if (mine == null) {
            flight.deferred.await()
            return
        }
        try {
            mine.download(target, progress)
            gate.withLock {
                if (downloading === flight) downloading = null
                if (engine.id == mine.id && !seal.isSealed) prefs.edit(commit = true) { putString(readyKey(mine.id), target.raw) }
            }
            flight.deferred.complete(Unit)
        } catch (t: Throwable) {
            gate.withLock { if (downloading === flight) downloading = null }
            flight.deferred.completeExceptionally(t)
            throw t
        }
    }

    /**
     * The user asked for the coming run (a tap on Transcribe, a test run from the menu): forwards to
     * [TranscriptionEngine.retryFailedLoad], so an engine that refused to load after a load ended the
     * process tries once more. Automatic runs and [download] never call it.
     */
    suspend fun retryFailedLoad() {
        gate.withLock { engine }.retryFailedLoad()
    }

    /**
     * [prepare], then one decode at a time. Cancelling the caller cancels only its wait. [ticket]
     * is checked before the prepare and again when this call's turn in the queue comes.
     */
    suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest, ticket: Long = admission()): TranscriptionOutput {
        synchronized(drain) { inFlight += 1 }
        try {
            return if (slot == null) {
                transcribeBody(pcm16k, request, ticket)
            } else {
                slot.run(slotOwner) { transcribeBody(pcm16k, request, ticket) }
            }
        } finally {
            val last = synchronized(drain) {
                inFlight -= 1
                (inFlight == 0 && releaseOnDrain).also { if (it) releaseOnDrain = false }
            }
            if (last) releaseDrained()
        }
    }

    /** Calls [prepareBody], not [prepare]: the slot's lock is already held here and is not re-entrant. */
    private suspend fun transcribeBody(pcm16k: FloatArray, request: TranscriptionRequest, ticket: Long): TranscriptionOutput {
        prepareBody(null, ticket, null)
        val current = gate.withLock { engine }
        return queue.withLock {
            coroutineContext.ensureActive()
            admit(ticket)
            current.transcribe(pcm16k, request)
        }
    }

    /**
     * The trim's deferred release ([releaseWhenDrained]): the engine frees its model; this session's
     * [loaded] stays, as after the hooks' own release, and the next transcribe reloads inside the
     * engine. Runs even for a cancelled caller, and a failure to free does not replace the
     * caller's own result or error.
     */
    private suspend fun releaseDrained() {
        try {
            withContext(NonCancellable) { gate.withLock { engine }.release() }
        } catch (_: Exception) {
        }
    }

    companion object {
        /** The default [modelKey]: Whisper builds stored the app's model here. The app's session no longer reads it. */
        const val MODEL_KEY = "transcription.model"

        /** The app session's [modelKey]. Nothing writes it yet; absent, the app runs [TranscriptionModelId.DEFAULT]. */
        const val QWEN_MODEL_KEY = "transcription.qwen.model"

        /**
         * The app's own session (tap to transcribe, automatic transcription of sent notes): reads
         * [QWEN_MODEL_KEY] and can only ever run one of [TranscriptionModelId.appModels].
         */
        fun forApp(
            engine: TranscriptionEngine,
            prefs: SharedPreferences,
            seal: StorageSeal,
            slot: TranscriptionModelSlot? = null,
            /** The app engine's [SherpaQwenEngine.lockState]. */
            lock: EngineLockState? = null,
        ) = TranscriptionSession(
            engine, prefs, seal,
            modelKey = QWEN_MODEL_KEY,
            slot = slot,
            slotOwner = SlotOwner.Normal,
            models = TranscriptionModelId.appModels,
            lock = lock,
        )

        fun readyKey(engineId: String) = "transcription.$engineId.ready"
    }
}
