package de.corespace.shroud.core.transcription

/**
 * Joins the texts [SherpaQwenEngine] decodes per speech segment into one transcript: each part
 * trimmed, empty parts dropped, the rest separated by one space.
 */
object QwenTranscriptJoin {
    /** [parts] in order, trimmed, blanks dropped, joined with a single space; "" when nothing is left. */
    fun join(parts: List<String>): String =
        parts.map { it.trim() }.filter { it.isNotEmpty() }.joinToString(" ")
}
