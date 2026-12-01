import Testing
@testable import shroud

/// The language the debug test model is told: the pin, else the chat's clear favourite, else the
/// phone's. Same cases as Android's `TestLanguageHintTest`.
struct TestLanguageHintTests {
    @Test func thePinWins() {
        #expect(TestLanguageHint.pick(pinned: "fr", chatHistory: ["de": 10], deviceLanguages: ["en"]) == "fr")
    }

    @Test func aPinQwenLacksMeansDetectEvenWithHistoryAndDeviceLanguages() {
        #expect(TestLanguageHint.pick(pinned: "uk", chatHistory: ["de": 10], deviceLanguages: ["en"]) == nil)
    }

    @Test func aChatLeaderWithSixtyPercentWinsOverTheDeviceLanguage() {
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: ["de": 6, "en": 4], deviceLanguages: ["en"]) == "de")
    }

    @Test func aChatLeaderWithFiftyNinePercentGivesWayToTheDeviceLanguage() {
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: ["de": 5.9, "fr": 4.1], deviceLanguages: ["en"]) == "en")
    }

    @Test func aTwoWayTieGivesWayToTheDeviceLanguage() {
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: ["de": 3, "fr": 3], deviceLanguages: ["en"]) == "en")
    }

    @Test func aChatLeaderQwenLacksGivesWayToTheDeviceLanguage() {
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: ["uk": 9, "de": 1], deviceLanguages: ["de"]) == "de")
    }

    @Test func anEmptyHistoryGivesTheFirstDeviceLanguageQwenKnows() {
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: [:], deviceLanguages: ["uk", "de-DE"]) == "de")
    }

    @Test func nothingUsableMeansDetect() {
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: ["uk": 1], deviceLanguages: ["he", "nb"]) == nil)
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: [:], deviceLanguages: []) == nil)
    }

    @Test func junkWeightsAreIgnored() {
        let history: [String: Double] = ["de": 3, "fr": .nan, "es": .infinity, "it": -50, "nl": 0]
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: history, deviceLanguages: ["en"]) == "de")
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: ["de": .nan], deviceLanguages: ["en"]) == "en")
    }

    @Test func codesAreNormalisedLikeQwenLanguage() {
        #expect(TestLanguageHint.pick(pinned: "DE", chatHistory: [:], deviceLanguages: []) == "de")
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: ["pt_BR": 1], deviceLanguages: ["en"]) == "pt")
        #expect(TestLanguageHint.pick(pinned: nil, chatHistory: [:], deviceLanguages: ["de-DE"]) == "de")
    }

    @Test func switchedOffTheModelDetectsEvenWithAPin() {
        #expect(TestLanguageHint.forRun(enabled: false, pinned: "de", chatHistory: ["de": 1], deviceLanguages: ["de"]) == nil)
        #expect(TestLanguageHint.forRun(enabled: true, pinned: "de", chatHistory: [:], deviceLanguages: []) == "de")
    }
}
