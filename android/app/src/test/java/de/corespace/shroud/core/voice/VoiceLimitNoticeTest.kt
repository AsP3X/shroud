package de.corespace.shroud.core.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * The note above the recording bar: nothing while a take fits one voice note
 * ([VoiceFormat.MAX_SECONDS]), then which message the recording has reached.
 */
class VoiceLimitNoticeTest {
    private val note = VoiceFormat.MAX_SECONDS.toDouble()

    @Test
    fun aTakeThatFitsOneNoteShowsNothing() {
        assertNull(VoiceLimitNotice.at(0.0))
        assertNull(VoiceLimitNotice.at(note - 0.5))
    }

    @Test
    fun pastOneNoteItSaysWhichMessageTheRecordingHasReached() {
        assertEquals(VoiceLimitNotice(stopped = false, text = "Continues as voice message 2"), VoiceLimitNotice.at(note))
        assertEquals("Continues as voice message 2", VoiceLimitNotice.at(note * 2 - 1)?.text)
        assertEquals("Continues as voice message 3", VoiceLimitNotice.at(note * 2 + 5)?.text)
    }
}
