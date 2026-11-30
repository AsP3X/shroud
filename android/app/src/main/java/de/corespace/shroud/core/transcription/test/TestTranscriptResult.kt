package de.corespace.shroud.core.transcription.test

import java.util.Locale

/**
 * One finished test transcription: the text and what it cost. Lives in memory only; it is shown
 * beside the normal transcript and never stored or sent.
 *
 * [peakMemoryBytes] is the process's high-water mark of resident memory (`VmHWM`) when the run
 * ended. It is a process-lifetime peak that never goes down between runs, and it counts the whole
 * app, not only the test model; label it as such.
 */
data class TestTranscriptResult(
    val modelName: String,
    val text: String,
    /** ISO code of the language the decode used or detected; null when the engine does not say. */
    val language: String?,
    val audioSeconds: Double,
    /**
     * Seconds the model took to decode, excluding the model load and the audio decode to PCM. In
     * the rare case the normal path evicts the test model between the load and the decode, it
     * includes a reload.
     */
    val decodeSeconds: Double,
    val peakMemoryBytes: Long,
) {
    /** [decodeSeconds] per second of audio; 0 for an empty note. */
    val realTimeFactor: Double
        get() = if (audioSeconds > 0.0) decodeSeconds / audioSeconds else 0.0

    /** `12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB`, plus ` · de` when the language is known. */
    val summaryLine: String
        get() {
            val base = String.format(
                Locale.US, "%.1f s audio · %.1f s · RTF %.2f · %s",
                audioSeconds, decodeSeconds, realTimeFactor, memoryLabel(peakMemoryBytes),
            )
            return if (language != null) "$base · $language" else base
        }

    private fun memoryLabel(bytes: Long): String =
        if (bytes >= GIGABYTE) {
            String.format(Locale.US, "%.1f GB", bytes / GIGABYTE.toDouble())
        } else {
            String.format(Locale.US, "%d MB", bytes / MEGABYTE)
        }

    private companion object {
        const val MEGABYTE = 1024L * 1024
        const val GIGABYTE = 1024L * MEGABYTE
    }
}

/** Where a test transcription of one message stands. */
sealed interface TestTranscriptState {
    /** The test model is being loaded. */
    data object LoadingModel : TestTranscriptState

    /** The model is decoding the note. */
    data object Transcribing : TestTranscriptState

    data class Done(val result: TestTranscriptResult) : TestTranscriptState

    /** [message] is a sentence for the owner; it never carries a path or text from the note. */
    data class Failed(val message: String) : TestTranscriptState
}
