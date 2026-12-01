package de.corespace.shroud.core.transcription.test

import de.corespace.shroud.core.transcription.TranscriptionEngine
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.TranscriptionOutput
import de.corespace.shroud.core.transcription.TranscriptionRequest
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.coroutineContext

/**
 * Debug-only: a test engine wrapped so the panel's decode time is the engine's own work. It times
 * only the wrapped engine's [transcribe] and hands the figure to the caller's [DecodeSpan]; it
 * forwards [id], [prepare], [download], [retryFailedLoad] and [release] untouched, so ready markers and model loads are the
 * wrapped engine's. It holds no audio and no text.
 *
 * Waiting for the model slot and for the session's one-at-a-time queue happens outside this span,
 * and so does a reload the session runs through [prepare] after an eviction.
 */
// Human: What remains inside the span is work the engine does in its own transcribe. For the Qwen
// engine and the Whisper test engine that includes a lazy model reload when their model was freed
// without the session knowing (the Whisper test engine's own lock listener, say) between the
// coordinator's prepare and this call; the coordinator prepares again after every release it makes.
// Agent: READS clock before and after delegate.transcribe; WRITES the caller's DecodeSpan only.
class TimedEngine(
    private val engine: TranscriptionEngine,
    /** Monotonic nanoseconds; the coordinator's clock. */
    private val clock: () -> Long,
) : TranscriptionEngine {
    override val id: String
        get() = engine.id

    override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) =
        engine.prepare(model, progress)

    override suspend fun download(model: TranscriptionModelId, progress: ((Double) -> Unit)?) =
        engine.download(model, progress)

    override suspend fun retryFailedLoad() = engine.retryFailedLoad()

    /** Forwards to the wrapped engine and records the nanoseconds it took in the caller's [DecodeSpan], if any. */
    override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput {
        val span = coroutineContext[DecodeSpan]
        val started = clock()
        val output = engine.transcribe(pcm16k, request)
        span?.record(clock() - started)
        return output
    }

    override suspend fun release() = engine.release()
}

/**
 * Debug-only: carries one test run's decode time from [TimedEngine] back to the coordinator. The
 * coordinator adds a fresh span to its own coroutine context around `session.transcribe`; the
 * session, the slot and the queue call the engine in that same coroutine, so the engine finds this
 * run's span and no other. Written once by the engine and read after `transcribe` returns, in the
 * same coroutine; [nanos] is volatile because the two may run on different threads of the pool.
 */
class DecodeSpan : AbstractCoroutineContextElement(DecodeSpan) {
    /** Nanoseconds the engine's transcribe took, or null until it returned. */
    @Volatile
    var nanos: Long? = null
        private set

    fun record(elapsed: Long) {
        nanos = elapsed
    }

    companion object Key : CoroutineContext.Key<DecodeSpan>
}
