import Testing
@testable import shroud

/// How the test engine cleans one decoded piece of Qwen3-ASR output. The first five inputs are raw
/// texts the 1.7B model returned through sherpa-onnx on real recordings, verbatim. Same cases as
/// Android's `QwenOutputTest`.
struct QwenOutputTests {
    @Test func leakedGermanHeaderIsDropped() {
        #expect(
            QwenOutput.text(from: "language German<asr_text>und sie hatte es auch lieber als alles auf der Welt.")
                == "und sie hatte es auch lieber als alles auf der Welt."
        )
    }

    @Test func leakedGermanHeaderBeforeALongSentenceIsDropped() {
        let sentence = "Bald darauf aber, nachdem es begraben war, zeigte sich das Kind nachts an dem Platzen, "
            + "wo es sonst im Leben gesessen und gespielt hatte."
        #expect(QwenOutput.text(from: "language German<asr_text>" + sentence) == sentence)
    }

    @Test func bareMarkerIsDropped() {
        #expect(QwenOutput.text(from: "<asr_text>By O. Henry.") == "By O. Henry.")
    }

    @Test func leakedEnglishHeadersAreDropped() {
        #expect(
            QwenOutput.text(from: "language English<asr_text>And sixty cents of it was in pennies.")
                == "And sixty cents of it was in pennies."
        )
        #expect(QwenOutput.text(from: "language English<asr_text>So Della did it.") == "So Della did it.")
    }

    @Test func cleanTextIsUnchanged() {
        let clean = "One dollar and eighty-seven cents. That was all."
        #expect(QwenOutput.text(from: clean) == clean)
    }

    @Test func emptyStaysEmpty() {
        #expect(QwenOutput.text(from: "") == "")
    }

    @Test func headerAloneIsEmpty() {
        #expect(QwenOutput.text(from: "language German<asr_text>") == "")
    }

    @Test func theWordLanguageWithoutTheMarkerIsKept() {
        #expect(QwenOutput.text(from: "language German is hard to learn.") == "language German is hard to learn.")
        #expect(QwenOutput.text(from: "Body language matters.") == "Body language matters.")
    }

    @Test func trailingEndTokenIsRemoved() {
        #expect(QwenOutput.text(from: "So Della did it.<|im_end|>") == "So Della did it.")
    }

    @Test func otherSpecialTokensAreRemovedAnywhere() {
        #expect(QwenOutput.text(from: "<|im_start|>Hallo<|endoftext|> Welt.<|im_end|>\n") == "Hallo Welt.")
    }

    @Test func onlyTheTextAfterTheLastMarkerIsKept() {
        #expect(QwenOutput.text(from: "language German<asr_text>foo language German<asr_text>bar") == "bar")
    }

    @Test func surroundingWhitespaceIsTrimmed() {
        #expect(QwenOutput.text(from: "language German<asr_text>  Hallo. \n") == "Hallo.")
    }

    @Test func otherAngleBracketTextIsKept() {
        #expect(QwenOutput.text(from: "a <b> c") == "a <b> c")
    }

    @Test func languageNameIsReadFromALeadingHeader() {
        #expect(QwenOutput.languageName(from: "language German<asr_text>und sie hatte es auch lieber.") == "German")
        #expect(QwenOutput.languageName(from: "language English<asr_text>So Della did it.") == "English")
    }

    @Test func languageNameIsNilWithoutALeadingHeader() {
        #expect(QwenOutput.languageName(from: "<asr_text>By O. Henry.") == nil)
        #expect(QwenOutput.languageName(from: "One dollar and eighty-seven cents.") == nil)
        #expect(QwenOutput.languageName(from: "language German is hard to learn.") == nil)
        #expect(QwenOutput.languageName(from: "") == nil)
    }
}
