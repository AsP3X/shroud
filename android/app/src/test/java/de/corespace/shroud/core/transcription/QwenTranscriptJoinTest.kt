package de.corespace.shroud.core.transcription

import org.junit.Assert.assertEquals
import org.junit.Test

/** How the test engine joins the texts of its speech segments into one transcript. */
class QwenTranscriptJoinTest {
    @Test
    fun joinTrimsDropsEmptiesAndUsesOneSpace() {
        assertEquals("Hallo. Wie geht's?", QwenTranscriptJoin.join(listOf(" Hallo. ", "", "  ", "Wie geht's?\n")))
        assertEquals("", QwenTranscriptJoin.join(emptyList()))
    }
}
