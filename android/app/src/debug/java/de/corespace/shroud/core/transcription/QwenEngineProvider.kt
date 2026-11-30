package de.corespace.shroud.core.transcription

/**
 * The Qwen3-ASR test engine, debug builds. The release source set has its own
 * `QwenEngineProvider` that answers null and never names a sherpa-onnx class, because release
 * builds do not contain the library.
 */
object QwenEngineProvider {
    /** A [SherpaQwenEngine] reading its weights from [store]. */
    fun create(store: QwenModelStore): TranscriptionEngine? = SherpaQwenEngine(store)
}
