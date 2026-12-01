import Testing
@testable import shroud

/// The ISO-code → Qwen3-ASR language-name map the test engine passes as the per-stream `language`
/// option. Same table and cases as Android's `QwenLanguageTest`.
struct QwenLanguageTests {
    @Test func mapsTheTwentyFiveSharedLanguages() {
        let expected = [
            "en": "English", "de": "German", "es": "Spanish", "fr": "French",
            "it": "Italian", "pt": "Portuguese", "nl": "Dutch", "pl": "Polish", "ru": "Russian",
            "tr": "Turkish", "ar": "Arabic", "hi": "Hindi", "ja": "Japanese", "ko": "Korean",
            "zh": "Chinese", "sv": "Swedish", "da": "Danish", "fi": "Finnish", "cs": "Czech",
            "el": "Greek", "id": "Indonesian", "th": "Thai", "vi": "Vietnamese", "ro": "Romanian",
            "hu": "Hungarian",
        ]
        for (code, name) in expected {
            #expect(QwenLanguage.name(for: code) == name, "\(code)")
        }
    }

    @Test func theFiveMissingLanguagesAndNullMeanDetect() {
        for code in ["uk", "he", "nb", "ca", "hr", nil, "", "xx"] as [String?] {
            #expect(QwenLanguage.name(for: code) == nil, "\(code ?? "nil")")
        }
    }

    @Test func aRegionSuffixIsIgnored() {
        #expect(QwenLanguage.name(for: "de-DE") == "German")
        #expect(QwenLanguage.name(for: " PT_br ") == "Portuguese")
    }
}

/// How the test engine joins the texts of its speech segments into one transcript. Same case as
/// Android's `QwenTranscriptJoinTest`.
struct QwenTranscriptJoinTests {
    @Test func joinTrimsDropsEmptiesAndUsesOneSpace() {
        #expect(QwenTranscriptJoin.join([" Hallo. ", "", "  ", "Wie geht's?\n"]) == "Hallo. Wie geht's?")
        #expect(QwenTranscriptJoin.join([]) == "")
    }
}
