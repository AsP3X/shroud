package de.corespace.shroud.core.transcription

/**
 * A loaded Qwen3-ASR model and the Silero VAD that segments its input, as [SherpaQwenEngine]'s
 * decode loop uses them. The engine's own implementation wraps sherpa-onnx's `OfflineRecognizer`
 * and `Vad`; unit tests pass a fake, so the loop's lock, trim and cancellation decisions run
 * without a native object. Every call runs on the engine's one thread. Implementations keep no
 * audio or text beyond a call, except what the VAD buffers until [resetVad].
 */
internal interface QwenRuntime {
    /** The model this runtime was built from. */
    val model: TranscriptionModelId

    /** Drops the VAD's buffered audio and queued segments. */
    fun resetVad()

    /** Feeds one VAD window of 16 kHz samples. */
    fun acceptWindow(samples: FloatArray)

    /** Emits the samples still waiting for a full window as a last segment, if they are speech. */
    fun flushVad()

    /** The next finished speech segment as (first sample since the last [resetVad], sample count), or null when none is queued. */
    fun popSegment(): Pair<Long, Int>?

    /** Decodes one piece of at most `SherpaQwenEngine.MAX_SEGMENT_SECONDS` on its own stream, freed before this returns. Cannot be interrupted. */
    fun decode(samples: FloatArray, language: String?): String

    /** Frees the recogniser and the VAD. */
    fun release()
}
