package de.corespace.shroud.core.transcription

/**
 * Cleans the text sherpa-onnx returns for one piece of audio decoded by the debug-only Qwen3-ASR
 * test engine. The model's raw output is `language <Name><asr_text><transcript>`; sherpa-onnx strips
 * that header most of the time, but with the 1.7B model it leaves it in for some pieces, and the app
 * would show it. Pure string work, so it is testable without the engine.
 */
object QwenOutput {
    private const val ASR_TEXT = "<asr_text>"
    private const val HEADER_PREFIX = "language "

    /** Special tokens removed wherever they appear; nothing else in angle brackets is touched. */
    private val SPECIAL_TOKENS = listOf("<|im_start|>", "<|im_end|>", "<|endoftext|>", ASR_TEXT)

    /**
     * The transcript in [raw]: everything up to and including the last `<asr_text>` dropped (the
     * header always comes first; a second one means the model started over), the special tokens in
     * [SPECIAL_TOKENS] removed, whitespace trimmed. A text without the marker keeps its start, even
     * one beginning with "language" — a header is never guessed at.
     */
    fun text(raw: String): String {
        val marker = raw.lastIndexOf(ASR_TEXT)
        var text = if (marker < 0) raw else raw.substring(marker + ASR_TEXT.length)
        for (token in SPECIAL_TOKENS) text = text.replace(token, "")
        return text.trim()
    }

    /**
     * The language name of a leading `language <Name><asr_text>` header in [raw] (`German`), or null
     * when [raw] does not start with one. Not used by the engine yet.
     */
    fun languageName(raw: String): String? {
        val text = raw.trimStart()
        if (!text.startsWith(HEADER_PREFIX)) return null
        val marker = text.indexOf(ASR_TEXT)
        if (marker < 0) return null
        val name = text.substring(HEADER_PREFIX.length, marker).trim()
        return name.takeIf { it.isNotEmpty() && '<' !in it }
    }
}
