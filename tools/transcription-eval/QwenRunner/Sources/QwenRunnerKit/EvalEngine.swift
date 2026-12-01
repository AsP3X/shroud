import Foundation
import SherpaOnnxC

nonisolated enum EvalEngineError: Error {
    case loadFailed
    case decodeFailed
}

/// The iOS engine's decode loop on the Mac: `SherpaQwenEngine.build`, `findSpeech` and
/// `segmentAndDecode` step for step, every constant from `QwenDecodeSettings`, the pack, split,
/// header stripping and joining the app's own symlinked code. Only the iOS shell (model store,
/// memory checks, gates) is left out.
// Human: Mirrored, not shared: the engine is an actor bound to the app. The README asks for a parity
// check against three phone transcripts whenever this file or the engine changes.
// Agent: OWNS the recogniser and VAD pointers, freed in deinit; CALLS the C API on the caller's
// thread; THROWS loadFailed when sherpa-onnx returns nil for a recogniser or VAD.
nonisolated final class EvalEngine {
    struct Result {
        let text: String
        let stretches: Int
        let pieces: Int
    }

    let model: TranscriptionModelID
    private let recognizer: OpaquePointer
    private let vad: OpaquePointer

    init(model: TranscriptionModelID, home: EvalHome, threads: Int) throws {
        self.model = model
        let folder = home.modelDirectory(model)
        let paths = (
            conv: folder.appendingPathComponent("conv_frontend.onnx").path,
            encoder: folder.appendingPathComponent("encoder.int8.onnx").path,
            decoder: folder.appendingPathComponent("decoder.int8.onnx").path,
            tokenizer: folder.appendingPathComponent("tokenizer", isDirectory: true).path,
            vad: home.vadFile.path
        )
        // Human: Same shape as SherpaQwenEngine.build: the wrapper keeps C pointers into these Swift
        // strings, so the configs are built and consumed inside one scope that keeps them alive.
        let (recognizer, vad): (OpaquePointer, OpaquePointer) = try withExtendedLifetime(paths) {
            try autoreleasepool {
                let qwen = sherpaOnnxOfflineQwen3ASRModelConfig(
                    convFrontend: paths.conv,
                    encoder: paths.encoder,
                    decoder: paths.decoder,
                    tokenizer: paths.tokenizer,
                    maxTotalLen: QwenDecodeSettings.maxTotalLen,
                    maxNewTokens: QwenDecodeSettings.maxNewTokens,
                    temperature: QwenDecodeSettings.temperature,
                    topP: QwenDecodeSettings.topP,
                    seed: QwenDecodeSettings.seed,
                    hotwords: QwenDecodeSettings.hotwords
                )
                let modelConfig = sherpaOnnxOfflineModelConfig(
                    tokens: "",
                    numThreads: threads,
                    provider: "cpu",
                    debug: 0,
                    modelType: "",
                    modelingUnit: "",
                    qwen3Asr: qwen
                )
                var recognizerConfig = sherpaOnnxOfflineRecognizerConfig(
                    featConfig: sherpaOnnxFeatureConfig(sampleRate: QwenDecodeSettings.sampleRate, featureDim: QwenDecodeSettings.featureDim),
                    modelConfig: modelConfig,
                    decodingMethod: QwenDecodeSettings.decodingMethod,
                    maxActivePaths: QwenDecodeSettings.maxActivePaths
                )
                guard let recognizer = SherpaOnnxCreateOfflineRecognizer(&recognizerConfig) else {
                    throw EvalEngineError.loadFailed
                }
                let silero = sherpaOnnxSileroVadModelConfig(
                    model: paths.vad,
                    threshold: QwenDecodeSettings.vadThreshold,
                    minSilenceDuration: QwenDecodeSettings.minSilenceSeconds,
                    minSpeechDuration: QwenDecodeSettings.minSpeechSeconds,
                    windowSize: QwenDecodeSettings.vadWindowSize,
                    maxSpeechDuration: QwenDecodeSettings.vadMaxSpeechSeconds
                )
                var vadConfig = sherpaOnnxVadModelConfig(
                    sileroVad: silero,
                    sampleRate: Int32(QwenDecodeSettings.sampleRate),
                    numThreads: 1,
                    provider: "cpu",
                    debug: 0
                )
                guard let vad = SherpaOnnxCreateVoiceActivityDetector(&vadConfig, QwenDecodeSettings.vadBufferSeconds) else {
                    SherpaOnnxDestroyOfflineRecognizer(recognizer)
                    throw EvalEngineError.loadFailed
                }
                return (recognizer, vad)
            }
        }
        self.recognizer = recognizer
        self.vad = vad
    }

    deinit {
        SherpaOnnxDestroyVoiceActivityDetector(vad)
        SherpaOnnxDestroyOfflineRecognizer(recognizer)
    }

    /// `pcm` is 16 kHz mono. No speech gives an empty text.
    // Agent: CALLS findSpeech, QwenSegments.pack/split, decode per piece, QwenOutput.text, QwenTranscriptJoin.join.
    func transcribe(_ pcm: [Float], language: String?) throws -> Result {
        var parts: [String] = []
        var pieces = 0
        let stretches = QwenSegments.pack(findSpeech(pcm), maxSamples: QwenDecodeSettings.maxSegmentSamples)
        for stretch in stretches {
            for piece in QwenSegments.split(length: stretch.count, maxSamples: QwenDecodeSettings.maxSegmentSamples) {
                let samples = Array(pcm[(stretch.lowerBound + piece.lowerBound) ..< (stretch.lowerBound + piece.upperBound)])
                parts.append(QwenOutput.text(from: try decode(samples, language: language)))
                pieces += 1
            }
        }
        return Result(text: QwenTranscriptJoin.join(parts), stretches: stretches.count, pieces: pieces)
    }

    // Human: SherpaQwenEngine.findSpeech: one Silero window per call, then flush; segments are
    // absolute sample ranges into `pcm`; the VAD is reset before and after.
    private func findSpeech(_ pcm: [Float]) -> [Range<Int>] {
        var speech: [Range<Int>] = []
        SherpaOnnxVoiceActivityDetectorReset(vad)
        defer { SherpaOnnxVoiceActivityDetectorReset(vad) }
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + QwenDecodeSettings.vadWindowSize, pcm.count)
            let window = Array(pcm[offset ..< end])
            SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, window, Int32(window.count))
            offset = end
            collect(count: pcm.count, into: &speech)
        }
        SherpaOnnxVoiceActivityDetectorFlush(vad)
        collect(count: pcm.count, into: &speech)
        return speech
    }

    private func collect(count: Int, into speech: inout [Range<Int>]) {
        while SherpaOnnxVoiceActivityDetectorEmpty(vad) != 1 {
            guard let pointer = SherpaOnnxVoiceActivityDetectorFront(vad) else { return }
            let segment = SherpaOnnxSpeechSegmentWrapper(p: pointer)
            SherpaOnnxVoiceActivityDetectorPop(vad)
            let start = min(max(segment.start, 0), count)
            let end = min(max(segment.start + segment.n, start), count)
            if end > start { speech.append(start ..< end) }
        }
    }

    // Human: SherpaQwenEngine.Native.decode: one stream per piece, the language option when told.
    private func decode(_ samples: [Float], language: String?) throws -> String {
        guard let pointer = SherpaOnnxCreateOfflineStream(recognizer) else { throw EvalEngineError.decodeFailed }
        let stream = SherpaOnnxOfflineStreamWrapper(stream: pointer)
        return try withExtendedLifetime(stream) {
            if let language { stream.setOption(key: QwenDecodeSettings.languageOption, value: language) }
            stream.acceptWaveform(samples: samples, sampleRate: QwenDecodeSettings.sampleRate)
            SherpaOnnxDecodeOfflineStream(recognizer, stream.stream)
            guard let result = SherpaOnnxGetOfflineStreamResult(stream.stream) else { throw EvalEngineError.decodeFailed }
            return SherpaOnnxOfflineRecognitionResult(result: result).text
        }
    }
}
