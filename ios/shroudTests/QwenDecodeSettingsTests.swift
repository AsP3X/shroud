import Testing
@testable import shroud

/// The one place the Qwen3-ASR decode constants live: the engine reads them, and the Mac
/// evaluation harness (`tools/transcription-eval`) compiles the same file, so a change here is
/// measured there before it ships.
struct QwenDecodeSettingsTests {
    @Test func valuesAreTheEnginesTuning() {
        #expect(QwenDecodeSettings.maxSegmentSeconds == 20)
        #expect(QwenDecodeSettings.vadMaxSpeechSeconds == 15)
        #expect(QwenDecodeSettings.minSilenceSeconds == 0.5)
        #expect(QwenDecodeSettings.minSpeechSeconds == 0.25)
        #expect(QwenDecodeSettings.vadThreshold == 0.5)
        #expect(QwenDecodeSettings.vadWindowSize == 512)
        #expect(QwenDecodeSettings.threads == 4)
        #expect(QwenDecodeSettings.maxNewTokens == 256)
        #expect(QwenDecodeSettings.maxTotalLen == 512)
        #expect(QwenDecodeSettings.sampleRate == 16_000)
        #expect(QwenDecodeSettings.maxSegmentSamples == 320_000)
    }

    @Test func theEngineForwardsToTheSettings() {
        #expect(SherpaQwenEngine.maxSegmentSeconds == QwenDecodeSettings.maxSegmentSeconds)
        #expect(SherpaQwenEngine.vadWindowSize == QwenDecodeSettings.vadWindowSize)
        #expect(SherpaQwenEngine.threads == QwenDecodeSettings.threads)
        #expect(SherpaQwenEngine.maxNewTokens == QwenDecodeSettings.maxNewTokens)
    }
}
