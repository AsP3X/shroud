package de.corespace.shroud.core.transcription

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The ISO-code → Qwen3-ASR language-name map the test engine passes as the per-stream `language` option. */
class QwenLanguageTest {
    @Test
    fun mapsTheTwentyFiveSharedLanguages() {
        val expected = mapOf(
            "en" to "English", "de" to "German", "es" to "Spanish", "fr" to "French",
            "it" to "Italian", "pt" to "Portuguese", "nl" to "Dutch", "pl" to "Polish", "ru" to "Russian",
            "tr" to "Turkish", "ar" to "Arabic", "hi" to "Hindi", "ja" to "Japanese", "ko" to "Korean",
            "zh" to "Chinese", "sv" to "Swedish", "da" to "Danish", "fi" to "Finnish", "cs" to "Czech",
            "el" to "Greek", "id" to "Indonesian", "th" to "Thai", "vi" to "Vietnamese", "ro" to "Romanian",
            "hu" to "Hungarian",
        )
        expected.forEach { (code, name) -> assertEquals(name, QwenLanguage.name(code)) }
    }

    @Test
    fun theFiveMissingLanguagesAndNullMeanDetect() {
        listOf("uk", "he", "nb", "ca", "hr", null, "", "xx").forEach { assertNull(QwenLanguage.name(it)) }
    }
}
