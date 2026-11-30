package de.corespace.shroud.core.transcription

/**
 * The Qwen3-ASR test engine, release builds: there is none. sherpa-onnx is a debug-only
 * dependency, so this file must not name any of its classes; the debug source set's
 * `QwenEngineProvider` builds the real engine.
 */
object QwenEngineProvider {
    /** Always null: release builds have no test engine. */
    fun create(store: QwenModelStore): TranscriptionEngine? = null
}
