package de.corespace.shroud.core.transcription.test

import org.junit.Assert.assertEquals
import org.junit.Test

/** The numbers line under a test transcript. */
class TestTranscriptResultTest {
    @Test
    fun summaryLineMatchesTheDesign() {
        val r = TestTranscriptResult("Qwen3-ASR 0.6B", "x", null, 12.4, 3.1, 1_503_238_554)
        assertEquals(0.25, r.realTimeFactor, 0.001)
        assertEquals("12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB", r.summaryLine)
        assertEquals("12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB · de", r.copy(language = "de").summaryLine)
    }

    @Test
    fun memoryUnderOneGigabyteShowsMegabytes() {
        val r = TestTranscriptResult("m", "x", null, 10.0, 1.0, 524_288_000)
        assertEquals("10.0 s audio · 1.0 s · RTF 0.10 · 500 MB", r.summaryLine)
    }

    @Test
    fun zeroLengthAudioHasRtfZero() {
        val r = TestTranscriptResult("m", "", null, 0.0, 0.4, 0)
        assertEquals(0.0, r.realTimeFactor, 0.0)
        assertEquals("0.0 s audio · 0.4 s · RTF 0.00 · 0 MB", r.summaryLine)
    }
}
