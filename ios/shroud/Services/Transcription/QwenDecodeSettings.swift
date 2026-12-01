import Foundation

/// The tuning of the Qwen3-ASR voice-note engine (`SherpaQwenEngine`), in one place. The engine
/// reads every value from here, and the Mac evaluation harness (`tools/transcription-eval`, see its
/// README) compiles this very file by symlink, so a change is measured there before it reaches a
/// phone. Android's twins are the constants in `SherpaQwenEngine.kt`; keep them equal.
// Human: Pure constants, no logic, Foundation only, so the harness can build it outside the app.
// Agent: READ by SherpaQwenEngine.build/findSpeech/segmentAndDecode and by the harness's EvalEngine.
nonisolated enum QwenDecodeSettings {
    // MARK: Segmenting

    /// Longest stretch of audio decoded at once: the cap `QwenSegments.pack` packs speech up to.
    /// Measured on the Mac: complete text up to 26 s; 20 s (260 audio tokens of the 512) leaves
    /// room. Same as Android's `MAX_SEGMENT_SECONDS`.
    static let maxSegmentSeconds: Float = 20

    /// Silero's `maxSpeechDuration`. It is a soft limit: past it the detector only raises its
    /// threshold to encourage a cut, so a segment can run a few seconds longer. Kept below
    /// `maxSegmentSeconds` so that such a late cut still lands inside the cap, and unbroken speech
    /// is cut where the VAD finds a dip instead of blindly by `QwenSegments.split`. Same as
    /// Android's `VAD_MAX_SPEECH_SECONDS`.
    static let vadMaxSpeechSeconds: Float = 15

    /// Silence that ends a VAD speech segment. The VAD only finds speech; it no longer decides what
    /// is decoded together, since neighbouring segments are packed into stretches of up to
    /// `maxSegmentSeconds` with their pauses. The library's 0.25 s splits speech too often. Same as
    /// Android's `MIN_SILENCE_SECONDS`.
    static let minSilenceSeconds: Float = 0.5

    /// Shortest speech kept as a segment. Mirrors Android, which takes the Kotlin default 0.25 s;
    /// the Swift wrapper's default is 0.5 s, so it is set explicitly.
    static let minSpeechSeconds: Float = 0.25

    /// Silero's speech-probability threshold; the library default on both platforms, set explicitly.
    static let vadThreshold: Float = 0.5

    /// Silero's window in samples; the library default on both platforms, set explicitly. The VAD is
    /// fed one window per call (Android's `VAD_WINDOW_SIZE`).
    static let vadWindowSize = 512

    /// Audio the VAD may hold while speech continues. Segment positions are absolute sample indices
    /// and the pieces are cut from the engine's own PCM, so this only sizes the VAD's working buffer.
    static let vadBufferSeconds: Float = 60

    // MARK: Model

    /// sherpa-onnx `numThreads` for the recogniser. Same as Android's `THREADS`.
    static let threads = 4

    /// Qwen3-ASR's text budget per segment; the library's 128 cuts fast speech inside 20 s.
    /// Same as Android's `MAX_NEW_TOKENS`.
    static let maxNewTokens = 256

    /// The model's whole token budget: prompt, audio (13 tokens a second) and text. The export's
    /// value; never raised.
    static let maxTotalLen = 512

    /// Greedy decoding: the library's near-zero temperature, top-p and seed, and no hotwords.
    static let temperature: Float = 1e-6
    static let topP: Float = 0.8
    static let seed = 42
    static let hotwords = ""
    static let decodingMethod = "greedy_search"
    static let maxActivePaths = 4

    /// The features the exported model expects: 16 kHz audio, 80 mel bins.
    static let sampleRate = 16_000
    static let featureDim = 80

    /// The per-stream option the language hint goes in as (`"language " + name` in the prompt).
    static let languageOption = "language"

    /// `maxSegmentSeconds` in samples at `sampleRate`.
    static var maxSegmentSamples: Int { Int(maxSegmentSeconds) * sampleRate }
}
