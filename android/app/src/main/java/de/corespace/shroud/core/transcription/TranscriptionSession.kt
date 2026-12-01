package de.corespace.shroud.core.transcription

import android.content.SharedPreferences
import androidx.core.content.edit
import de.corespace.shroud.core.storage.StorageSeal
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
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
) {
    private val gate = Mutex()
    private val queue = Mutex()

    @Volatile
    private var engine: TranscriptionEngine = engine

    @Volatile
    private var loaded: TranscriptionModelId? = null

    private var generation = 0
    private var preparing: InFlight? = null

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
     * True when this process has loaded the selected model, or a previous launch finished
     * downloading it (`isPrepared`, `:51-53`).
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
     * Loads [model] (or [selectedModel]). Callers for the model already in flight wait for it.
     * Failure clears the flight. Success records the ready marker unless the engine was swapped.
     */
    suspend fun prepare(model: TranscriptionModelId? = null, progress: ((Double) -> Unit)? = null) {
        if (slot == null) prepareBody(model, progress) else slot.run(slotOwner) { prepareBody(model, progress) }
    }

    private suspend fun prepareBody(model: TranscriptionModelId?, progress: ((Double) -> Unit)?) {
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

    /** [prepare], then one decode at a time. Cancelling the caller cancels only its wait. */
    suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput =
        if (slot == null) transcribeBody(pcm16k, request) else slot.run(slotOwner) { transcribeBody(pcm16k, request) }

    /** Calls [prepareBody], not [prepare]: the slot's lock is already held here and is not re-entrant. */
    private suspend fun transcribeBody(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput {
        prepareBody(null, null)
        val current = gate.withLock { engine }
        return queue.withLock {
            coroutineContext.ensureActive()
            current.transcribe(pcm16k, request)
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
        ) = TranscriptionSession(
            engine, prefs, seal,
            modelKey = QWEN_MODEL_KEY,
            slot = slot,
            slotOwner = SlotOwner.Normal,
            models = TranscriptionModelId.appModels,
        )

        fun readyKey(engineId: String) = "transcription.$engineId.ready"
    }
}
