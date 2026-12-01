package de.corespace.shroud.core.transcription

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * How the test engine cleans one decoded piece of Qwen3-ASR output. The first five inputs are raw
 * texts the 1.7B model returned through sherpa-onnx on real recordings, verbatim.
 */
class QwenOutputTest {
    @Test
    fun leakedGermanHeaderIsDropped() {
        assertEquals(
            "und sie hatte es auch lieber als alles auf der Welt.",
            QwenOutput.text("language German<asr_text>und sie hatte es auch lieber als alles auf der Welt."),
        )
    }

    @Test
    fun leakedGermanHeaderBeforeALongSentenceIsDropped() {
        assertEquals(
            "Bald darauf aber, nachdem es begraben war, zeigte sich das Kind nachts an dem Platzen, wo es sonst im Leben gesessen und gespielt hatte.",
            QwenOutput.text(
                "language German<asr_text>Bald darauf aber, nachdem es begraben war, zeigte sich das Kind nachts an dem Platzen, wo es sonst im Leben gesessen und gespielt hatte.",
            ),
        )
    }

    @Test
    fun bareMarkerIsDropped() {
        assertEquals("By O. Henry.", QwenOutput.text("<asr_text>By O. Henry."))
    }

    @Test
    fun leakedEnglishHeadersAreDropped() {
        assertEquals("And sixty cents of it was in pennies.", QwenOutput.text("language English<asr_text>And sixty cents of it was in pennies."))
        assertEquals("So Della did it.", QwenOutput.text("language English<asr_text>So Della did it."))
    }

    @Test
    fun cleanTextIsUnchanged() {
        assertEquals("One dollar and eighty-seven cents. That was all.", QwenOutput.text("One dollar and eighty-seven cents. That was all."))
    }

    @Test
    fun emptyStaysEmpty() {
        assertEquals("", QwenOutput.text(""))
    }

    @Test
    fun headerAloneIsEmpty() {
        assertEquals("", QwenOutput.text("language German<asr_text>"))
    }

    @Test
    fun theWordLanguageWithoutTheMarkerIsKept() {
        assertEquals("language German is hard to learn.", QwenOutput.text("language German is hard to learn."))
        assertEquals("Body language matters.", QwenOutput.text("Body language matters."))
    }

    @Test
    fun trailingEndTokenIsRemoved() {
        assertEquals("So Della did it.", QwenOutput.text("So Della did it.<|im_end|>"))
    }

    @Test
    fun otherSpecialTokensAreRemovedAnywhere() {
        assertEquals("Hallo Welt.", QwenOutput.text("<|im_start|>Hallo<|endoftext|> Welt.<|im_end|>\n"))
    }

    @Test
    fun onlyTheTextAfterTheLastMarkerIsKept() {
        assertEquals("bar", QwenOutput.text("language German<asr_text>foo language German<asr_text>bar"))
    }

    @Test
    fun surroundingWhitespaceIsTrimmed() {
        assertEquals("Hallo.", QwenOutput.text("language German<asr_text>  Hallo. \n"))
    }

    @Test
    fun otherAngleBracketTextIsKept() {
        assertEquals("a <b> c", QwenOutput.text("a <b> c"))
    }

    @Test
    fun languageNameIsReadFromALeadingHeader() {
        assertEquals("German", QwenOutput.languageName("language German<asr_text>und sie hatte es auch lieber."))
        assertEquals("English", QwenOutput.languageName("language English<asr_text>So Della did it."))
    }

    @Test
    fun languageNameIsNullWithoutALeadingHeader() {
        assertNull(QwenOutput.languageName("<asr_text>By O. Henry."))
        assertNull(QwenOutput.languageName("One dollar and eighty-seven cents."))
        assertNull(QwenOutput.languageName("language German is hard to learn."))
        assertNull(QwenOutput.languageName(""))
    }
}
