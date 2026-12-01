package de.corespace.shroud.core.transcription

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The language the debug test model is told: the pin, else the chat's clear favourite, else the phone's. iOS `TestLanguageHintTests`. */
class TestLanguageHintTest {
    @Test
    fun thePinWins() {
        assertEquals("fr", TestLanguageHint.pick(pinned = "fr", chatHistory = mapOf("de" to 10.0), deviceLanguages = listOf("en")))
    }

    @Test
    fun aPinQwenLacksMeansDetectEvenWithHistoryAndDeviceLanguages() {
        assertNull(TestLanguageHint.pick(pinned = "uk", chatHistory = mapOf("de" to 10.0), deviceLanguages = listOf("en")))
    }

    @Test
    fun aChatLeaderWithSixtyPercentWinsOverTheDeviceLanguage() {
        assertEquals("de", TestLanguageHint.pick(pinned = null, chatHistory = mapOf("de" to 6.0, "en" to 4.0), deviceLanguages = listOf("en")))
    }

    @Test
    fun aChatLeaderWithFiftyNinePercentGivesWayToTheDeviceLanguage() {
        assertEquals("en", TestLanguageHint.pick(pinned = null, chatHistory = mapOf("de" to 5.9, "fr" to 4.1), deviceLanguages = listOf("en")))
    }

    @Test
    fun aTwoWayTieGivesWayToTheDeviceLanguage() {
        assertEquals("en", TestLanguageHint.pick(pinned = null, chatHistory = mapOf("de" to 3.0, "fr" to 3.0), deviceLanguages = listOf("en")))
    }

    @Test
    fun aChatLeaderQwenLacksGivesWayToTheDeviceLanguage() {
        assertEquals("de", TestLanguageHint.pick(pinned = null, chatHistory = mapOf("uk" to 9.0, "de" to 1.0), deviceLanguages = listOf("de")))
    }

    @Test
    fun anEmptyHistoryGivesTheFirstDeviceLanguageQwenKnows() {
        assertEquals("de", TestLanguageHint.pick(pinned = null, chatHistory = emptyMap(), deviceLanguages = listOf("uk", "de-DE")))
    }

    @Test
    fun nothingUsableMeansDetect() {
        assertNull(TestLanguageHint.pick(pinned = null, chatHistory = mapOf("uk" to 1.0), deviceLanguages = listOf("he", "nb")))
        assertNull(TestLanguageHint.pick(pinned = null, chatHistory = emptyMap(), deviceLanguages = emptyList()))
    }

    @Test
    fun junkWeightsAreIgnored() {
        val history = mapOf(
            "de" to 3.0,
            "fr" to Double.NaN,
            "es" to Double.POSITIVE_INFINITY,
            "it" to -50.0,
            "nl" to 0.0,
        )
        assertEquals("de", TestLanguageHint.pick(pinned = null, chatHistory = history, deviceLanguages = listOf("en")))
        assertEquals("en", TestLanguageHint.pick(pinned = null, chatHistory = mapOf("de" to Double.NaN), deviceLanguages = listOf("en")))
    }

    @Test
    fun codesAreNormalisedLikeQwenLanguage() {
        assertEquals("de", TestLanguageHint.pick(pinned = "DE", chatHistory = emptyMap(), deviceLanguages = emptyList()))
        assertEquals("pt", TestLanguageHint.pick(pinned = null, chatHistory = mapOf("pt_BR" to 1.0), deviceLanguages = listOf("en")))
        assertEquals("de", TestLanguageHint.pick(pinned = null, chatHistory = emptyMap(), deviceLanguages = listOf("de-DE")))
    }

    @Test
    fun switchedOffTheModelDetectsEvenWithAPin() {
        assertNull(TestLanguageHint.forRun(enabled = false, pinned = "de", chatHistory = mapOf("de" to 1.0), deviceLanguages = listOf("de")))
        assertEquals("de", TestLanguageHint.forRun(enabled = true, pinned = "de", chatHistory = emptyMap(), deviceLanguages = emptyList()))
    }
}
