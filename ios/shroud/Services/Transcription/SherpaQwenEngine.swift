import Dispatch
import Foundation
import SherpaOnnxC

/// Where the engine finds the model's files, and how it fetches a missing model: the questions it
/// asks `QwenModelStore`. A seam so tests can make a load or a download suspend at a point they
/// control, or fail, without a model on disk or a network.
nonisolated protocol QwenModelFiles: Sendable {
    func isInstalled(_ id: TranscriptionModelID) async -> Bool
    func directory(for id: TranscriptionModelID) async -> URL
    func vadFile() async -> URL
    /// Downloads the model's missing files and the VAD, pinned and verified; `progress` is 0…1.
    func install(_ id: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws
}

extension QwenModelStore: QwenModelFiles {}

/// Qwen3-ASR through sherpa-onnx behind `TranscriptionEngine`: the engine voice notes are
/// transcribed with (`TranscriptionSession.shared`, model `TranscriptionModelID.default`), and in
/// debug builds also a second instance (`sherpa-qwen3-test`) for the Developer screen's test model.
/// Behaves like Android's `SherpaQwenEngine` so results compare across the two phones.
///
/// Qwen3-ASR takes a bounded input (`maxTotalLen` 512 tokens for prompt, audio and text). sherpa-onnx's
/// Silero VAD, fed one `vadWindowSize` window at a time, finds the speech in a note and cuts it at
/// pauses; neighbouring speech segments are packed into stretches of at most `maxSegmentSeconds`
/// (`QwenSegments.pack`), and each stretch is cut from the note's 16 kHz audio with the pauses in it
/// and decoded on its own stream, so the model hears whole passages cut at pauses. (The VAD was once
/// fed a second at a time; it then ORs the windows of each call and finds almost no pauses, so it gave
/// 25–35 s segments that were cut blindly every 20 s, often mid-word.) Each text is cleaned of a
/// prompt header the model can leak (`QwenOutput`) and the texts are joined (`QwenTranscriptJoin`). The
/// request's language, when Qwen3-ASR knows it, goes in as the per-stream `language` option
/// (`QwenLanguage`) and comes back as the output's language; otherwise the model detects per
/// stretch and the output names none. Voice notes pass the pinned language, if any; the debug test
/// coordinator passes its caller's hint (`TestLanguageHint`). sherpa-onnx does not report the
/// detected language, nor any probability.
///
/// With `downloadsMissingModel` (the app's instance) `prepare` fetches a missing model through the
/// store, keeping the screen awake meanwhile; without it (the test instance) a missing model is
/// `.modelUnavailable` and the files come from the Developer screen. Audio and text stay in memory
/// and are never logged or written to disk; a file handed to `transcribe(fileURL:)` is read, not copied.
// Human: The actor runs on its own serial queue (like Android's `shroud-qwen` thread), so seconds of
// synchronous model load and decode never sit on Swift's cooperative pool. sherpa-onnx's Swift
// wrapper calls `fatalError` when a recogniser, stream, VAD or segment comes back nil, so the
// engine makes those calls on the C API itself (`Native`) and turns a nil into an error: an
// installed model that cannot be loaded is `.modelLoadFailed`, not a crash. Every file is still
// checked first, so a missing one is `.modelUnavailable`.
// Agent: READS model files via QwenModelStore paths; CALLS store.install only when
// downloadsMissingModel; CALLS the sherpa-onnx C API (and the wrapper's config builders, stream and
// segment classes) only on `queue`; `Native` is non-Sendable and never leaves the actor; THROWS
// modelUnavailable/modelLoadFailed/insufficientSpace/failed/CancellationError.
actor SherpaQwenEngine: TranscriptionEngine {
    static let engineID = "sherpa-qwen3"

    /// Longest stretch of audio decoded at once: the cap `QwenSegments.pack` packs speech up to.
    /// Measured on the Mac: complete text up to 26 s; 20 s (260 audio tokens of the 512) leaves
    /// room. Same as Android's `MAX_SEGMENT_SECONDS`.
    nonisolated static let maxSegmentSeconds: Float = 20

    /// Silero's `maxSpeechDuration`. It is a soft limit: past it the detector only raises its
    /// threshold to encourage a cut, so a segment can run a few seconds longer. Kept below
    /// `maxSegmentSeconds` so that such a late cut still lands inside the cap, and unbroken speech
    /// is cut where the VAD finds a dip instead of blindly by `QwenSegments.split`. Same as
    /// Android's `VAD_MAX_SPEECH_SECONDS`.
    nonisolated static let vadMaxSpeechSeconds: Float = 15

    /// Silence that ends a VAD speech segment. The VAD only finds speech; it no longer decides what
    /// is decoded together, since neighbouring segments are packed into stretches of up to
    /// `maxSegmentSeconds` with their pauses. The library's 0.25 s splits speech too often. Same as
    /// Android's `MIN_SILENCE_SECONDS`.
    nonisolated static let minSilenceSeconds: Float = 0.5

    /// Shortest speech kept as a segment. Mirrors Android, which takes the Kotlin default 0.25 s;
    /// the Swift wrapper's default is 0.5 s, so it is set explicitly here.
    nonisolated static let minSpeechSeconds: Float = 0.25

    /// Silero's speech-probability threshold; the library default on both platforms, set explicitly.
    nonisolated static let vadThreshold: Float = 0.5

    /// Silero's window in samples; the library default on both platforms, set explicitly. The VAD is
    /// fed one window per call (Android's `VAD_WINDOW_SIZE`).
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
    /// Windows fed between cancellation checks: about one second of audio, as on Android.
    nonisolated private static let cancelCheckWindows = sampleRate / vadWindowSize
    nonisolated private static let maxSegmentSamples = Int(maxSegmentSeconds) * sampleRate
    nonisolated private static let languageOption = "language"
    /// Audio the VAD may hold while speech continues. Segment positions are absolute sample indices
    /// and the pieces are cut from the engine's own PCM, so this only sizes the VAD's working buffer.
    nonisolated private static let vadBufferSeconds: Float = 60

    /// `engineID` for the app's instance; the debug test instance has its own, so its runs never
    /// touch the app's ready marker (`TranscriptionSession.readyKey`).
    nonisolated let id: String
    /// The recogniser's thread count (default `threads`).
    nonisolated let threadCount: Int
    /// Whether `prepare` downloads a model that is not on the phone (the app's instance only).
    nonisolated let downloadsMissingModel: Bool

    private let store: any QwenModelFiles
    private let screenAwake: ScreenAwake
    /// Remembers a load that ended the process (the app's instance); nil for the test instance and
    /// the load test, which keep their own isolation.
    private let loadGuard: QwenLoadGuard?
    /// Bytes the process may still allocate (`QwenMemoryCheck.systemAvailable`); tests inject a figure.
    private let availableMemory: @Sendable () -> UInt64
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

    /// True from `allowLoadRetry` until the next load, or until the run the person asked for ends:
    /// that one load skips the memory check. An automatic run never sets it.
    private var userAskedForNextLoad = false

    /// Tests only; see `init`.
    private let beforeNativeBuild: (@Sendable () throws -> Void)?

    /// Whether this instance refuses to load after a load ended the app (the app's instance). For tests.
    var guardsAgainstAKilledLoad: Bool { loadGuard != nil }

    /// How many calls wait behind the one holding the engine. Read-only, for tests that must know a
    /// call has queued.
    var waiterCount: Int { waiters.count }

    /// True while a `prepare`, `transcribe` or `unload` holds the engine; see `acquire`.
    private var busy = false
    /// Calls waiting for the engine, resumed in arrival order.
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - id: The ready-marker id; `engineID` for the app, `sherpa-qwen3-test` for the test path.
    ///   - store: Where the model files are (the app passes `QwenModelStore.shared`).
    ///   - threads: The recogniser's thread count; the load test varies it.
    ///   - downloadsMissingModel: True for the app's instance: `prepare` installs a missing model.
    ///   - screenAwake: Kept awake while such a download runs; tests pass one over a fake.
    ///   - loadGuard: Refuses to load after a load ended the app (the app's instance only).
    ///   - availableMemory: Read before every load (`QwenMemoryCheck`); tests pass a fixed figure.
    ///   - beforeNativeBuild: Tests only: runs right before sherpa-onnx builds the model, inside the
    ///     load guard's flag, and may throw so no native object is built from a test's empty files.
    init(
        id: String = SherpaQwenEngine.engineID,
        store: any QwenModelFiles,
        threads: Int = SherpaQwenEngine.threads,
        downloadsMissingModel: Bool = false,
        screenAwake: ScreenAwake = .shared,
        loadGuard: QwenLoadGuard? = nil,
        availableMemory: @escaping @Sendable () -> UInt64 = QwenMemoryCheck.systemAvailable,
        beforeNativeBuild: (@Sendable () throws -> Void)? = nil
    ) {
        self.id = id
        self.store = store
        threadCount = max(1, threads)
        self.downloadsMissingModel = downloadsMissingModel
        self.screenAwake = screenAwake
        self.loadGuard = loadGuard
        self.availableMemory = availableMemory
        self.beforeNativeBuild = beforeNativeBuild
    }

    // MARK: - TranscriptionEngine

    /// Loads `model`, first freeing a different one that is loaded. `.modelUnavailable` for a
    /// Whisper model; for a missing model or VAD, the app's instance downloads it first (reporting
    /// 0…1 to `progress`, like `WhisperKitEngine`) and the test instance answers `.modelUnavailable`
    /// — checked before any sherpa object is built. A failed download is `.modelUnavailable`, a
    /// cancelled one `CancellationError`; files that are there but do not load are `.modelLoadFailed`.
    /// `progress` is called only while downloading.
    func prepare(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        guard model.family == .qwen3 else { throw TranscriptionEngineError.modelUnavailable }
        await acquire()
        defer { release() }
        // Inside the gate, so an `unload` or `transcribe` queued earlier has run before this call looks.
        if await !store.isInstalled(model) {
            guard downloadsMissingModel else { throw TranscriptionEngineError.modelUnavailable }
            try await fetchMissing(model, progress: progress)
        }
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
    }

    // Human: Mirrors `WhisperKitEngine.prepare`: the download's progress goes to the caller (here
    // thinned by `ProgressGate`, since the store reports every network chunk). A full disk (the
    // store's own free-space refusal, or a write that ran out of space) becomes `.insufficientSpace`,
    // whose sentence says the model needs about 1 GB; every other failure, a checksum mismatch
    // included, becomes `.modelUnavailable`, whose sentence asks to check the connection. A
    // cancelled caller gets `CancellationError`: URLSession reports its own cancel as
    // `URLError(.cancelled)`, so the task's flag decides. The screen stays awake for the whole
    // download (`ScreenAwake`), and the files are checked again afterwards. From `prepare` it runs
    // inside the gate; from `download` (the record-start prefetch and a tapped note) outside it.
    // Agent: CALLS screenAwake.whileRunning { store.install }; CALLS progress from the downloader's
    // thread; THROWS CancellationError, .insufficientSpace or .modelUnavailable.
    private func fetchMissing(_ model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        let gate = ProgressGate()
        let store = self.store
        do {
            try await screenAwake.whileRunning {
                try await store.install(model) { fraction in
                    if let shown = gate.pass(fraction) { progress?(shown) }
                }
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if Self.isOutOfSpace(error) { throw TranscriptionEngineError.insufficientSpace }
            throw TranscriptionEngineError.modelUnavailable
        }
        try Task.checkCancellation()
        guard await store.isInstalled(model) else { throw TranscriptionEngineError.modelUnavailable }
    }

    // Human: The record-start prefetch fetches the model without loading it: a load beside a running
    // recording could push the app over its memory limit, and iOS would kill it with the take. The
    // files are fetched outside the gate, so a lock or background `unload` never waits for (or
    // cancels) a 756 MB download, and nothing is loaded when it ends. The store runs one install at
    // a time, and a model only counts as installed once every file is in place, so a load meanwhile
    // never sees half a model.
    // Agent: READS store.isInstalled; CALLS fetchMissing only when downloadsMissingModel; never
    // takes the gate, never builds a sherpa object; THROWS like prepare's download.
    func download(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        guard model.family == .qwen3 else { throw TranscriptionEngineError.modelUnavailable }
        if await store.isInstalled(model) { return }
        guard downloadsMissingModel else { throw TranscriptionEngineError.modelUnavailable }
        try await fetchMissing(model, progress: progress)
    }

    /// The person tapped Transcribe: forget a load that ended an earlier process (`QwenLoadGuard`)
    /// and let the next load skip the memory check (`userAskedForNextLoad`). The check's numbers
    /// are estimates, and a tap must not be refused on a phone that could hold the model. If that
    /// load ends the app, the guard's flag stays and automatic runs are refused until the next tap.
    func allowLoadRetry() async {
        loadGuard?.allowRetry()
        userAskedForNextLoad = true
    }

    /// True for the ways a download reports a full disk: the downloader's own check before a file,
    /// Foundation's out-of-space write error, and ENOSPC from a write.
    nonisolated static func isOutOfSpace(_ error: any Error) -> Bool {
        if case PinnedDownloadError.insufficientSpace = error { return true }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return true }
        if let posix = error as? POSIXError, posix.code == .ENOSPC { return true }
        return false
    }

    /// A voice note in a file: its bytes are read and decoded in memory (`InMemoryAudioDecoder`,
    /// never a temporary copy), then transcribed like samples. An unreadable file is `.failed`.
    func transcribe(fileURL: URL, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let pcm: InMemoryAudioDecoder.PCM
        do {
            pcm = try InMemoryAudioDecoder.decode(Data(contentsOf: fileURL))
        } catch {
            throw TranscriptionEngineError.failed(Self.failedMessage)
        }
        return try await transcribe(samples: pcm.samples, sampleRate: pcm.sampleRate, request: request)
    }

    /// Resamples to 16 kHz, finds the speech with the VAD and decodes it in packed stretches. No
    /// speech at all gives an empty text, not an error. Loads the last prepared model again after
    /// `unload`; `.modelUnavailable` when nothing was ever prepared. A cancelled caller stops before
    /// the next piece; the VAD state is cleared either way.
    func transcribe(
        samples: [Float],
        sampleRate: Double,
        request: TranscriptionRequest
    ) async throws -> TranscriptionOutput {
        await acquire()
        defer { release() }
        // The person's go-ahead covers their own run only, whether or not it needed a load.
        defer { if request.userAsked { userAskedForNextLoad = false } }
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

    // Human: Finds the speech in `pcm`, packs neighbouring speech into stretches of at most
    // `maxSegmentSeconds` and decodes each stretch, cut from `pcm` with its pauses, as one piece, so the
    // model hears sentences in context. A stretch still over the cap (one long VAD segment) is cut into
    // equal pieces. Yields and checks for cancellation between pieces.
    // Agent: CALLS findSpeech, QwenSegments.pack/split, native.decode per piece, QwenOutput.text on
    // each result; `pcm` is the resampled 16 kHz buffer the VAD saw, so its ranges index it; RETURNS
    // texts in order.
    private func segmentAndDecode(_ live: Loaded, pcm: [Float], language: String?) async throws -> [String] {
        let native = live.native
        var parts: [String] = []
        for stretch in QwenSegments.pack(try findSpeech(native, pcm: pcm), maxSamples: Self.maxSegmentSamples) {
            for piece in QwenSegments.split(length: stretch.count, maxSamples: Self.maxSegmentSamples) {
                try Task.checkCancellation()
                let samples = Array(pcm[(stretch.lowerBound + piece.lowerBound) ..< (stretch.lowerBound + piece.upperBound)])
                let raw = try native.decode(samples, sampleRate: Self.sampleRate, language: language)
                parts.append(QwenOutput.text(from: raw))
                await Task.yield()
            }
        }
        // The last piece may have finished after a cancel; its text must not be returned.
        try Task.checkCancellation()
        return parts
    }

    // Human: Feeds the VAD one `vadWindowSize` window at a time, as sherpa-onnx's own examples do, and
    // collects every speech segment it finds as a range of sample indices into `pcm`. A larger chunk is
    // judged as speech if any of its windows is, so pauses inside it are missed. A last partial window
    // is fed as it is: `flush` emits the samples still waiting for a full window (sherpa-onnx 2.0.2
    // "Fix VAD Flush dropping samples that wait for a full window"; checked on 2.0.3, the last segment
    // ends at the last sample). The VAD only finds speech; what is decoded together is
    // `QwenSegments.pack`'s choice. The VAD is reset before and after, so nothing of this note
    // outlives the call.
    // Agent: CALLS native.acceptWaveform per window, flush/frontSegment/pop/reset; RETURNS ordered
    // ranges clamped to 0..<pcm.count; THROWS CancellationError, checked every `cancelCheckWindows`
    // windows (about a second of audio), not every window.
    private func findSpeech(_ native: Native, pcm: [Float]) throws -> [Range<Int>] {
        var speech: [Range<Int>] = []
        native.resetVad()
        defer { native.resetVad() }
        var offset = 0
        var windows = 0
        while offset < pcm.count {
            if windows % Self.cancelCheckWindows == 0 { try Task.checkCancellation() }
            windows += 1
            let end = min(offset + Self.vadWindowSize, pcm.count)
            native.acceptWaveform(Array(pcm[offset ..< end]))
            offset = end
            try collect(native, count: pcm.count, into: &speech)
        }
        native.flushVad()
        try collect(native, count: pcm.count, into: &speech)
        return speech
    }

    // Human: A segment's `start` is its first sample counted from the first sample fed since the last
    // reset (checked against sherpa-onnx 2.0.3: the segment's samples equal the fed audio at that
    // index). Clamped to the buffer anyway; an empty range is dropped.
    // Agent: CALLS native.frontSegment/popSegment until the VAD is empty; APPENDS start ..< start + n.
    private func collect(_ native: Native, count: Int, into speech: inout [Range<Int>]) throws {
        while !native.vadIsEmpty() {
            let segment = try native.frontSegment()
            native.popSegment()
            let start = min(max(segment.start, 0), count)
            let end = min(max(segment.start + segment.count, start), count)
            if end > start { speech.append(start ..< end) }
        }
    }

    // MARK: - Loading

    // Human: Checks the files again (they may have been deleted since `prepare`), then the two
    // guards against being killed by iOS, then builds the recogniser and the VAD. A load that iOS
    // would kill for memory ends the process with no callback, so the engine answers
    // `.modelLoadFailed` instead when an earlier process died in a load nobody retried
    // (`QwenLoadGuard`, the app's instance only) or when less memory is left than the model needs
    // (`QwenMemoryCheck`; a reading of 0 is unknown and allowed). A run the person asked for skips
    // the memory check once (`userAskedForNextLoad`). The guard's flag is set only around the
    // native build.
    // Agent: READS store paths, availableMemory(); CALLS loadGuard refuse/whileLoading; THROWS
    // modelUnavailable/modelLoadFailed; logs nothing.
    private func load(_ model: TranscriptionModelID) async throws -> Loaded {
        guard await store.isInstalled(model) else { throw TranscriptionEngineError.modelUnavailable }
        let files = ModelFiles(folder: await store.directory(for: model), vad: await store.vadFile())
        guard files.allReadable else { throw TranscriptionEngineError.modelUnavailable }
        try loadGuard?.refuseIfAnEarlierLoadEndedTheApp()
        let userAsked = userAskedForNextLoad
        userAskedForNextLoad = false
        guard userAsked || QwenMemoryCheck.allowsLoad(available: availableMemory(), model: model) else {
            throw TranscriptionEngineError.modelLoadFailed
        }
        let threads = threadCount
        let hook = beforeNativeBuild
        let build: () throws -> Loaded = {
            try hook?()
            return try Self.build(model, files: files, threads: threads)
        }
        guard let loadGuard else { return try build() }
        return try loadGuard.whileLoading(build)
    }

    // Human: Every config field Android relies on is set explicitly rather than trusting the Swift
    // wrapper's defaults (which differ for `minSpeechDuration` 0.5 vs 0.25 and `modelingUnit`
    // "cjkchar" vs ""). The wrapper stores C string pointers from Swift strings, so configs are built
    // and consumed in one synchronous scope with the path strings kept alive.
    // Agent: CALLS SherpaOnnxCreateOfflineRecognizer and SherpaOnnxCreateVoiceActivityDetector directly
    // (the wrapper's initialisers fatalError on nil); a nil THROWS .modelLoadFailed and frees
    // whatever was already created.
    nonisolated private static func build(_ model: TranscriptionModelID, files: ModelFiles, threads: Int) throws -> Loaded {
        let paths = (
            conv: files.convFrontend.path, encoder: files.encoder.path, decoder: files.decoder.path,
            tokenizer: files.tokenizer.path, vad: files.vad.path
        )
        return try withExtendedLifetime(paths) {
            try autoreleasepool {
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
                guard let recognizer = SherpaOnnxCreateOfflineRecognizer(&recognizerConfig) else {
                    throw TranscriptionEngineError.modelLoadFailed
                }

                let silero = sherpaOnnxSileroVadModelConfig(
                    model: paths.vad,
                    threshold: vadThreshold,
                    minSilenceDuration: minSilenceSeconds,
                    minSpeechDuration: minSpeechSeconds,
                    windowSize: vadWindowSize,
                    maxSpeechDuration: vadMaxSpeechSeconds
                )
                var vadConfig = sherpaOnnxVadModelConfig(
                    sileroVad: silero,
                    sampleRate: Int32(sampleRate),
                    numThreads: 1,
                    provider: "cpu",
                    debug: 0
                )
                guard let vad = SherpaOnnxCreateVoiceActivityDetector(&vadConfig, vadBufferSeconds) else {
                    SherpaOnnxDestroyOfflineRecognizer(recognizer)
                    throw TranscriptionEngineError.modelLoadFailed
                }
                return Loaded(model: model, native: Native(recognizer: recognizer, vad: vad))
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
    // twice or never. The one long holder is the app instance's first `prepare`, which downloads
    // inside the gate; a call queued behind it needs that model anyway.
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

    /// Drops the actor's reference; `Native`'s `deinit` frees the native memory.
    private func freeLoaded() {
        loaded = nil
    }

    // MARK: - Types

    /// A loaded model: the recogniser and the VAD that segments its input. `Native` frees both in
    /// `deinit`, so dropping the last reference frees the model; a decode in progress keeps its own
    /// reference, so `unload` during it frees the model once it finishes.
    nonisolated private struct Loaded {
        let model: TranscriptionModelID
        let native: Native
    }

    // Human: The recogniser and the VAD as the raw pointers sherpa-onnx's C API returned. The Swift
    // wrapper's classes cannot adopt an existing pointer, so the few calls the engine makes on them go
    // straight to the C API here, each the same call the wrapper's method makes; a nil result throws
    // where the wrapper would `fatalError`. Streams and speech segments still use the wrapper's
    // classes, which do adopt a pointer and free it in `deinit`. Every method runs on the engine's
    // queue; being methods, they keep `self` (and so both pointers) alive for the whole call.
    // Agent: OWNS both pointers; deinit CALLS SherpaOnnxDestroyVoiceActivityDetector then
    // SherpaOnnxDestroyOfflineRecognizer; not Sendable, never leaves the actor.
    nonisolated private final class Native {
        private let recognizer: OpaquePointer
        private let vad: OpaquePointer

        init(recognizer: OpaquePointer, vad: OpaquePointer) {
            self.recognizer = recognizer
            self.vad = vad
        }

        deinit {
            SherpaOnnxDestroyVoiceActivityDetector(vad)
            SherpaOnnxDestroyOfflineRecognizer(recognizer)
        }

        func acceptWaveform(_ samples: [Float]) {
            SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, samples, Int32(samples.count))
        }

        func vadIsEmpty() -> Bool {
            SherpaOnnxVoiceActivityDetectorEmpty(vad) == 1
        }

        /// Where the oldest finished speech segment lies in the fed samples: its `start` index and its
        /// sample count `n`. Its samples are not copied; the segment is freed before this returns.
        func frontSegment() throws -> (start: Int, count: Int) {
            guard let pointer = SherpaOnnxVoiceActivityDetectorFront(vad) else {
                throw TranscriptionEngineError.failed(SherpaQwenEngine.failedMessage)
            }
            let segment = SherpaOnnxSpeechSegmentWrapper(p: pointer)
            return (segment.start, segment.n)
        }

        func popSegment() {
            SherpaOnnxVoiceActivityDetectorPop(vad)
        }

        func resetVad() {
            SherpaOnnxVoiceActivityDetectorReset(vad)
        }

        func flushVad() {
            SherpaOnnxVoiceActivityDetectorFlush(vad)
        }

        /// One piece of audio on its own stream; the stream is freed when this returns.
        func decode(_ samples: [Float], sampleRate: Int, language: String?) throws -> String {
            guard let pointer = SherpaOnnxCreateOfflineStream(recognizer) else {
                throw TranscriptionEngineError.failed(SherpaQwenEngine.failedMessage)
            }
            let stream = SherpaOnnxOfflineStreamWrapper(stream: pointer)
            return try withExtendedLifetime(stream) {
                if let language { stream.setOption(key: SherpaQwenEngine.languageOption, value: language) }
                stream.acceptWaveform(samples: samples, sampleRate: sampleRate)
                SherpaOnnxDecodeOfflineStream(recognizer, stream.stream)
                guard let result = SherpaOnnxGetOfflineStreamResult(stream.stream) else {
                    throw TranscriptionEngineError.failed(SherpaQwenEngine.failedMessage)
                }
                return SherpaOnnxOfflineRecognitionResult(result: result).text
            }
        }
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

        /// Every file exists and is readable, and the tokenizer is a folder. Checked before anything
        /// is built, so a missing file is reported as not downloaded rather than as a failed load.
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
