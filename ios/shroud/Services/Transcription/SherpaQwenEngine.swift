#if DEBUG
import Dispatch
import Foundation
import SherpaOnnxC

/// Where the engine finds the model's files: the three questions it asks `QwenModelStore`. A seam
/// so tests can make a load suspend at a point they control, without a model on disk.
nonisolated protocol QwenModelFiles: Sendable {
    func isInstalled(_ id: TranscriptionModelID) async -> Bool
    func directory(for id: TranscriptionModelID) async -> URL
    func vadFile() async -> URL
}

extension QwenModelStore: QwenModelFiles {}

/// Qwen3-ASR through sherpa-onnx behind `TranscriptionEngine`: the **debug-only** test engine the
/// owner compares with Whisper (design doc `2026-11-30-qwen3-asr-test-engine-design.md`, "Engine").
/// The whole file is `#if DEBUG`, so a Release build has neither this type nor a reference to the
/// library. Behaves like Android's `SherpaQwenEngine` so results compare across the two phones.
///
/// Qwen3-ASR takes a bounded input (`maxTotalLen` 512 tokens for prompt, audio and text), so a note
/// is cut by sherpa-onnx's Silero VAD into speech segments of at most `maxSegmentSeconds`, each is
/// decoded on its own stream and the texts are joined (`QwenTranscriptJoin`). A pinned language
/// Qwen3-ASR knows goes in as the per-stream `language` option (`QwenLanguage`); otherwise the model
/// detects per segment. sherpa-onnx does not report the detected language.
///
/// `prepare` never downloads: the files come from `QwenModelStore.install`. Audio and text stay in
/// memory and are never logged or written to disk.
// Human: The actor runs on its own serial queue (like Android's `shroud-qwen` thread), so seconds of
// synchronous model load and decode never sit on Swift's cooperative pool. sherpa-onnx's Swift
// wrapper calls `fatalError` when a recogniser, stream or VAD cannot be created, so every file is
// checked before any wrapper object is built.
// Agent: READS model files via QwenModelStore paths; CALLS SherpaOnnx wrapper only on `queue`;
// wrapper objects are non-Sendable and never leave the actor; THROWS modelUnavailable/unavailable/failed.
actor SherpaQwenEngine: TranscriptionEngine {
    static let engineID = "sherpa-qwen3"

    /// Longest speech segment decoded at once (Silero `maxSpeechDuration`). Measured on the Mac:
    /// complete text up to 26 s; 20 s leaves room. Same as Android's `MAX_SEGMENT_SECONDS`.
    nonisolated static let maxSegmentSeconds: Float = 20

    /// Silence that ends a speech segment. A first guess, to be tuned on a device: the library's
    /// 0.25 s splits speech too often. Same as Android's `MIN_SILENCE_SECONDS`.
    nonisolated static let minSilenceSeconds: Float = 0.5

    /// Shortest speech kept as a segment. Mirrors Android, which takes the Kotlin default 0.25 s;
    /// the Swift wrapper's default is 0.5 s, so it is set explicitly here.
    nonisolated static let minSpeechSeconds: Float = 0.25

    /// Silero's speech-probability threshold; the library default on both platforms, set explicitly.
    nonisolated static let vadThreshold: Float = 0.5

    /// Silero's window in samples; the library default on both platforms, set explicitly.
    nonisolated static let vadWindowSize = 512

    /// sherpa-onnx `numThreads` for the recogniser. Same as Android's `THREADS`; the load test can
    /// override it per instance.
    nonisolated static let threads = 4

    /// Qwen3-ASR's text budget per segment; the library's 128 cuts fast speech inside 20 s.
    /// Same as Android's `MAX_NEW_TOKENS`. `maxTotalLen` stays at the library's 512.
    nonisolated static let maxNewTokens = 256

    /// sherpa-onnx gives no confidence for Qwen3-ASR. `TranscriptionOutput.confidence` is not
    /// optional, so 0, as Android's `NO_CONFIDENCE`.
    nonisolated static let noConfidence = 0.0

    /// The generic sentence every unexpected failure becomes (no paths, no content); Android's
    /// `TranscriptionEngineError.FAILED`.
    nonisolated static let failedMessage = "This voice message couldn't be transcribed."

    nonisolated private static let sampleRate = TranscriptionPCM.sampleRate
    /// The VAD is fed a second at a time, as on Android.
    nonisolated private static let feedSamples = sampleRate
    nonisolated private static let maxSegmentSamples = Int(maxSegmentSeconds) * sampleRate
    nonisolated private static let languageOption = "language"
    /// Audio the VAD may hold while speech continues: three times the segment cap, so it never wraps.
    nonisolated private static let vadBufferSeconds: Float = 60

    nonisolated let id = SherpaQwenEngine.engineID
    /// The recogniser's thread count (default `threads`).
    nonisolated let threadCount: Int

    private let store: any QwenModelFiles
    /// Serial queue every actor job runs on; see the type's Human note.
    private nonisolated let queue = DispatchSerialQueue(label: "shroud-qwen", qos: .userInitiated)

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// The recogniser and VAD in memory.
    private var loaded: Loaded?

    /// The model the last `prepare` with installed files asked for; `transcribe` loads it again after `unload`.
    private var prepared: TranscriptionModelID?

    /// Whether a recogniser is in memory. Read-only, for tests that must see a model was freed.
    var isLoaded: Bool { loaded != nil }

    /// How many calls wait behind the one holding the engine. Read-only, for tests that must know a
    /// call has queued.
    var waiterCount: Int { waiters.count }

    /// True while a `prepare`, `transcribe` or `unload` holds the engine; see `acquire`.
    private var busy = false
    /// Calls waiting for the engine, resumed in arrival order.
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(store: any QwenModelFiles, threads: Int = SherpaQwenEngine.threads) {
        self.store = store
        threadCount = max(1, threads)
    }

    // MARK: - TranscriptionEngine

    /// Loads `model`, first freeing a different one that is loaded. `.modelUnavailable` for a
    /// Whisper model or when any of the model's files or the VAD is missing — checked before any
    /// sherpa object is built. `progress` gets 1.0 once the model is loaded.
    func prepare(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        guard model.family == .qwen3 else { throw TranscriptionEngineError.modelUnavailable }
        await acquire()
        defer { release() }
        // Inside the gate, so an `unload` or `transcribe` queued earlier has run before this call looks.
        guard await store.isInstalled(model) else { throw TranscriptionEngineError.modelUnavailable }
        do {
            // Recorded first: after a failed load, transcribe retries this model, not the one before.
            prepared = model
            if loaded?.model != model {
                freeLoaded()
                try Task.checkCancellation()
                loaded = try await load(model)
            }
        } catch let error as TranscriptionEngineError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            throw TranscriptionEngineError.failed(Self.failedMessage)
        }
        progress?(1)
    }

    /// The test path only passes samples.
    func transcribe(fileURL _: URL, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        throw TranscriptionEngineError.unavailable
    }

    /// Resamples to 16 kHz, segments with the VAD and decodes each segment. No speech at all gives
    /// an empty text, not an error. Loads the last prepared model again after `unload`;
    /// `.modelUnavailable` when nothing was ever prepared. A cancelled caller stops before the next
    /// segment; the VAD state is cleared either way.
    func transcribe(
        samples: [Float],
        sampleRate: Double,
        request: TranscriptionRequest
    ) async throws -> TranscriptionOutput {
        await acquire()
        defer { release() }
        do {
            try Task.checkCancellation()
            let live: Loaded
            if let loaded {
                live = loaded
            } else {
                guard let prepared else { throw TranscriptionEngineError.modelUnavailable }
                live = try await load(prepared)
                loaded = live
            }
            return try await decodeAll(live, samples, sampleRate, request)
        } catch let error as TranscriptionEngineError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            throw TranscriptionEngineError.failed(Self.failedMessage)
        }
    }

    /// Frees the recogniser and the VAD. The files stay; the next `transcribe` loads the last
    /// prepared model again. Takes its turn at the gate: it runs after any load or decode in flight,
    /// so a model that load finishes building is freed too (as Android's `release()` on its one thread).
    func unload() async {
        await acquire()
        defer { release() }
        freeLoaded()
    }

    // MARK: - Decoding

    private func decodeAll(
        _ live: Loaded,
        _ samples: [Float],
        _ sampleRate: Double,
        _ request: TranscriptionRequest
    ) async throws -> TranscriptionOutput {
        let pcm = try TranscriptionPCM.mono16k(samples, sampleRate: sampleRate)
        let language = QwenLanguage.name(for: request.language)
        let parts = try await segmentAndDecode(live, pcm: pcm, language: language)
        return TranscriptionOutput(
            text: QwenTranscriptJoin.join(parts),
            language: language == nil ? nil : request.language,
            confidence: Self.noConfidence,
            languageProbability: nil
        )
    }

    // Human: Feeds the VAD a second at a time and decodes each finished segment at once, yielding and
    // checking for cancellation between segments. The VAD is reset before and after, so nothing of
    // this note outlives the call.
    // Agent: CALLS vad.acceptWaveform/flush/front/pop/reset, recognizer per segment; RETURNS texts in order.
    private func segmentAndDecode(_ live: Loaded, pcm: [Float], language: String?) async throws -> [String] {
        var parts: [String] = []
        live.vad.reset()
        defer { live.vad.reset() }
        var offset = 0
        while offset < pcm.count {
            try Task.checkCancellation()
            let end = min(offset + Self.feedSamples, pcm.count)
            live.vad.acceptWaveform(samples: Array(pcm[offset ..< end]))
            offset = end
            try await drain(live, language: language, into: &parts)
        }
        live.vad.flush()
        try await drain(live, language: language, into: &parts)
        return parts
    }

    /// Decodes and pops every segment the VAD has finished.
    private func drain(_ live: Loaded, language: String?, into parts: inout [String]) async throws {
        while !live.vad.isEmpty() {
            try Task.checkCancellation()
            let segment = live.vad.front().samples
            live.vad.pop()
            // The VAD cuts long speech near maxSpeechDuration but does not promise it; equal pieces
            // keep every decode inside Qwen3-ASR's token budget and leave no tiny tail.
            for piece in QwenSegments.split(length: segment.count, maxSamples: Self.maxSegmentSamples) {
                try Task.checkCancellation()
                let samples = piece.count == segment.count ? segment : Array(segment[piece])
                parts.append(Self.decode(live.recognizer, samples: samples, language: language))
                await Task.yield()
            }
        }
    }

    /// One segment on its own stream; the stream is freed when this returns.
    nonisolated private static func decode(
        _ recognizer: SherpaOnnxOfflineRecognizer,
        samples: [Float],
        language: String?
    ) -> String {
        let stream = recognizer.createStream()
        if let language { stream.setOption(key: languageOption, value: language) }
        stream.acceptWaveform(samples: samples, sampleRate: sampleRate)
        recognizer.decode(stream: stream)
        return recognizer.getResult(stream: stream).text
    }

    // MARK: - Loading

    /// Checks the files again (they may have been deleted since `prepare`), then builds the
    /// recogniser and the VAD.
    private func load(_ model: TranscriptionModelID) async throws -> Loaded {
        guard await store.isInstalled(model) else { throw TranscriptionEngineError.modelUnavailable }
        let files = ModelFiles(folder: await store.directory(for: model), vad: await store.vadFile())
        guard files.allReadable else { throw TranscriptionEngineError.modelUnavailable }
        return Self.build(model, files: files, threads: threadCount)
    }

    // Human: Every config field Android relies on is set explicitly rather than trusting the Swift
    // wrapper's defaults (which differ for `minSpeechDuration` 0.5 vs 0.25 and `modelingUnit`
    // "cjkchar" vs ""). The wrapper stores C string pointers from Swift strings, so configs are built
    // and consumed in one synchronous scope with the path strings kept alive.
    // Agent: CALLS SherpaOnnxOfflineRecognizer(config:) and SherpaOnnxVoiceActivityDetectorWrapper(config:)
    // (both fatalError on nil — callers must have checked `ModelFiles.allReadable`).
    nonisolated private static func build(_ model: TranscriptionModelID, files: ModelFiles, threads: Int) -> Loaded {
        let paths = (
            conv: files.convFrontend.path, encoder: files.encoder.path, decoder: files.decoder.path,
            tokenizer: files.tokenizer.path, vad: files.vad.path
        )
        return withExtendedLifetime(paths) {
            autoreleasepool {
                let qwen = sherpaOnnxOfflineQwen3ASRModelConfig(
                    convFrontend: paths.conv,
                    encoder: paths.encoder,
                    decoder: paths.decoder,
                    tokenizer: paths.tokenizer,
                    maxTotalLen: 512,
                    maxNewTokens: maxNewTokens,
                    temperature: 1e-6,
                    topP: 0.8,
                    seed: 42,
                    hotwords: ""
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
                    featConfig: sherpaOnnxFeatureConfig(sampleRate: sampleRate, featureDim: 80),
                    modelConfig: modelConfig,
                    decodingMethod: "greedy_search",
                    maxActivePaths: 4
                )
                let recognizer = SherpaOnnxOfflineRecognizer(config: &recognizerConfig)

                let silero = sherpaOnnxSileroVadModelConfig(
                    model: paths.vad,
                    threshold: vadThreshold,
                    minSilenceDuration: minSilenceSeconds,
                    minSpeechDuration: minSpeechSeconds,
                    windowSize: vadWindowSize,
                    maxSpeechDuration: maxSegmentSeconds
                )
                var vadConfig = sherpaOnnxVadModelConfig(
                    sileroVad: silero,
                    sampleRate: Int32(sampleRate),
                    numThreads: 1,
                    provider: "cpu",
                    debug: 0
                )
                let vad = SherpaOnnxVoiceActivityDetectorWrapper(
                    config: &vadConfig,
                    buffer_size_in_seconds: vadBufferSeconds
                )
                return Loaded(model: model, recognizer: recognizer, vad: vad)
            }
        }
    }

    // Human: The actor is reentrant at every `await`, and a decode awaits between segments. Two decodes
    // on one VAD would mix their segments, and a prepare during a decode would hold two models in
    // memory, so prepare and transcribe take turns (Android gets the same from its one thread).
    // Agent: FIFO gate; `release` hands the engine straight to the next waiter.
    //
    // Cancellation: a cancelled caller still waits here for the load or decode in flight and only
    // throws afterwards (its `Task.checkCancellation` runs inside the gate). Acceptable: the work in
    // front of it is bounded (one load or a decode that itself stops at the next segment), and
    // leaving the queue early would need a way to remove a continuation without ever resuming it
    // twice or never, for no gain in a debug-only engine.
    private func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// Drops the actor's reference; the wrappers' `deinit` frees the native memory.
    private func freeLoaded() {
        loaded = nil
    }

    // MARK: - Types

    /// A loaded model: the recogniser and the VAD that segments its input. Both wrapper classes free
    /// their native memory in `deinit`, so dropping the last reference frees the model; a decode in
    /// progress keeps its own reference, so `unload` during it frees the model once it finishes.
    nonisolated private struct Loaded {
        let model: TranscriptionModelID
        let recognizer: SherpaOnnxOfflineRecognizer
        let vad: SherpaOnnxVoiceActivityDetectorWrapper
    }

    /// The paths sherpa-onnx is given, as `QwenModelStore` lays them out.
    nonisolated private struct ModelFiles {
        let convFrontend: URL
        let encoder: URL
        let decoder: URL
        let tokenizer: URL
        let tokenizerFiles: [URL]
        let vad: URL

        init(folder: URL, vad: URL) {
            convFrontend = folder.appendingPathComponent("conv_frontend.onnx")
            encoder = folder.appendingPathComponent("encoder.int8.onnx")
            decoder = folder.appendingPathComponent("decoder.int8.onnx")
            tokenizer = folder.appendingPathComponent("tokenizer", isDirectory: true)
            tokenizerFiles = ["merges.txt", "tokenizer_config.json", "vocab.json"]
                .map { folder.appendingPathComponent("tokenizer/\($0)") }
            self.vad = vad
        }

        /// Every file exists and is readable, and the tokenizer is a folder. A missing file must
        /// never reach the wrapper, which crashes instead of returning an error.
        var allReadable: Bool {
            let files = FileManager.default
            var isFolder: ObjCBool = false
            guard files.fileExists(atPath: tokenizer.path, isDirectory: &isFolder), isFolder.boolValue else {
                return false
            }
            return ([convFrontend, encoder, decoder, vad] + tokenizerFiles).allSatisfy {
                files.isReadableFile(atPath: $0.path)
            }
        }
    }
}
#endif
