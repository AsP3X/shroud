#if DEBUG
import Foundation
import Testing
@testable import shroud

/// The numbers line under a test transcript. Same values and strings as Android's
/// `TestTranscriptResultTest`.
struct TestTranscriptResultTests {
    @Test func summaryLineMatchesTheDesign() {
        let result = TestTranscriptResult(
            modelName: "Qwen3-ASR 0.6B", text: "x", language: nil,
            audioSeconds: 12.4, decodeSeconds: 3.1, peakMemoryBytes: 1_503_238_554
        )
        #expect(abs(result.realTimeFactor - 0.25) < 0.001)
        #expect(result.summaryLine == "12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB")
        let german = TestTranscriptResult(
            modelName: "Qwen3-ASR 0.6B", text: "x", language: "de",
            audioSeconds: 12.4, decodeSeconds: 3.1, peakMemoryBytes: 1_503_238_554
        )
        #expect(german.summaryLine == "12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB · de")
    }

    @Test func memoryUnderOneGigabyteShowsMegabytes() {
        let result = TestTranscriptResult(
            modelName: "m", text: "x", language: nil,
            audioSeconds: 10.0, decodeSeconds: 1.0, peakMemoryBytes: 524_288_000
        )
        #expect(result.summaryLine == "10.0 s audio · 1.0 s · RTF 0.10 · 500 MB")
    }

    @Test func zeroLengthAudioHasRtfZero() {
        let result = TestTranscriptResult(
            modelName: "m", text: "", language: nil,
            audioSeconds: 0.0, decodeSeconds: 0.4, peakMemoryBytes: 0
        )
        #expect(result.realTimeFactor == 0.0)
        #expect(result.summaryLine == "0.0 s audio · 0.4 s · RTF 0.00 · 0 MB")
    }
}
#endif
