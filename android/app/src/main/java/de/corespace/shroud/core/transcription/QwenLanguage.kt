package de.corespace.shroud.core.transcription

import java.util.Locale

/**
 * The language hint [SherpaQwenEngine] gives Qwen3-ASR (the app's engine, and the debug test
 * path's). sherpa-onnx puts the per-stream
 * `language` option into the decoder prompt as `"language " + value`, so the value is the English
 * name Qwen3-ASR was trained with (`German`, `English`), not an ISO code.
 *
 * Only the 25 languages both the app's transcription settings and Qwen3-ASR know are mapped. The
 * app's other five (Ukrainian, Hebrew, Norwegian Bokmål, Catalan, Croatian) are not Qwen3-ASR
 * languages; for them, as for no pin at all, the model detects the language per segment.
 */
object QwenLanguage {
    private val NAMES = mapOf(
        "en" to "English",
        "de" to "German",
        "es" to "Spanish",
        "fr" to "French",
        "it" to "Italian",
        "pt" to "Portuguese",
        "nl" to "Dutch",
        "pl" to "Polish",
        "ru" to "Russian",
        "tr" to "Turkish",
        "ar" to "Arabic",
        "hi" to "Hindi",
        "ja" to "Japanese",
        "ko" to "Korean",
        "zh" to "Chinese",
        "sv" to "Swedish",
        "da" to "Danish",
        "fi" to "Finnish",
        "cs" to "Czech",
        "el" to "Greek",
        "id" to "Indonesian",
        "th" to "Thai",
        "vi" to "Vietnamese",
        "ro" to "Romanian",
        "hu" to "Hungarian",
    )

    /**
     * The Qwen3-ASR name of the ISO 639-1 [code] (a region suffix such as `de-DE` is ignored), or
     * null when [code] is null, blank or a language Qwen3-ASR lacks: null means "let the model detect".
     */
    fun name(code: String?): String? {
        val base = code?.trim()?.substringBefore('-')?.substringBefore('_')?.lowercase(Locale.ROOT) ?: return null
        return NAMES[base]
    }
}
