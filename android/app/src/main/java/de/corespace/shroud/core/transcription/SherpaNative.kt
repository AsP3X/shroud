package de.corespace.shroud.core.transcription

/**
 * Whether sherpa-onnx's native library (`libsherpa-onnx-jni.so`, which pulls in
 * `libonnxruntime.so`) loads on this device: the availability gate of the app's transcription
 * ([VoiceTranscriber]). sherpa-onnx's own classes load the same library by name the first time one
 * is used, so loading it here first changes nothing for them.
 */
// Human: the probe loads a native library, which can take a moment on a slow phone. It is lazy and
// runs once; VoiceTranscriber asks it on its compute dispatcher, never on the main thread and never
// at app start.
// Agent: READS nothing; first access calls System.loadLibrary once. Never call from the main thread.
object SherpaNative {
    /** The library's name as sherpa-onnx's Kotlin classes load it. */
    const val LIBRARY = "sherpa-onnx-jni"

    /**
     * True once the library is loaded; false on a build or ABI without it (JVM unit tests) or when
     * the linker or a security policy refuses it. Loads on first access, then answers from memory.
     */
    val isLoadable: Boolean by lazy {
        try {
            System.loadLibrary(LIBRARY)
            true
        } catch (_: LinkageError) {
            false
        } catch (_: SecurityException) {
            false
        }
    }
}
