import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import shroud

/// The guards around loading the 1.5–1.9 GB model: the record-start prefetch only downloads, a load
/// is refused when the process has too little memory left, and a load that ended the app is not
/// repeated automatically. Nothing here builds a sherpa-onnx object: every load is refused first.
struct QwenMemoryCheckTests {
    private static let mebibyte: UInt64 = 1_024 * 1_024

    @Test func theThresholdsAreTheFirstGuesses() {
        #expect(QwenMemoryCheck.required06B == 2_300 * Self.mebibyte)
        #expect(QwenMemoryCheck.required17B == 3_400 * Self.mebibyte)
        #expect(QwenMemoryCheck.required(for: .qwen3_0_6b) == QwenMemoryCheck.required06B)
        #expect(QwenMemoryCheck.required(for: .qwen3_1_7b) == QwenMemoryCheck.required17B)
    }

    @Test func belowTheThresholdTheLoadIsRefused() {
        #expect(!QwenMemoryCheck.allowsLoad(available: 2_299 * Self.mebibyte, model: .qwen3_0_6b))
        #expect(QwenMemoryCheck.allowsLoad(available: 2_300 * Self.mebibyte, model: .qwen3_0_6b))
        #expect(!QwenMemoryCheck.allowsLoad(available: 3_399 * Self.mebibyte, model: .qwen3_1_7b))
        #expect(QwenMemoryCheck.allowsLoad(available: 3_400 * Self.mebibyte, model: .qwen3_1_7b))
        #expect(!QwenMemoryCheck.allowsLoad(available: 1, model: .qwen3_0_6b))
    }

    /// The API answers 0 when it has no figure: unknown, so the load goes ahead.
    @Test func aReadingOfZeroIsUnknownAndAllowsTheLoad() {
        #expect(QwenMemoryCheck.allowsLoad(available: 0, model: .qwen3_0_6b))
        #expect(QwenMemoryCheck.allowsLoad(available: 0, model: .qwen3_1_7b))
    }
}

struct QwenLoadGuardTests {
    private static func suite() -> (UserDefaults, String) {
        let name = "shroud.tests.load-guard." + UUID().uuidString
        return (UserDefaults(suiteName: name) ?? .standard, name)
    }

    @Test func theAppKeyIsFixed() {
        #expect(QwenLoadGuard.appKey == "transcription.qwen.loadInFlight")
    }

    /// The flag is set while the native load runs and cleared when it returns.
    @Test func aNormalLoadSetsAndClearsTheFlag() throws {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let loadGuard = QwenLoadGuard(defaults: defaults)
        try loadGuard.refuseIfAnEarlierLoadEndedTheApp()
        let seen = try loadGuard.whileLoading { defaults.bool(forKey: QwenLoadGuard.appKey) }
        #expect(seen, "set while loading")
        #expect(defaults.object(forKey: QwenLoadGuard.appKey) == nil, "cleared afterwards")
    }

    @Test func aThrowingLoadClearsTheFlag() {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let loadGuard = QwenLoadGuard(defaults: defaults)
        #expect(throws: TranscriptionEngineError.modelLoadFailed) {
            try loadGuard.whileLoading { throw TranscriptionEngineError.modelLoadFailed }
        }
        #expect(defaults.object(forKey: QwenLoadGuard.appKey) == nil)
    }

    /// The flag left by a process that died in a load makes the next process refuse, and keep
    /// refusing, without clearing it; a retry the person asked for clears it.
    @Test func aFlagLeftByAnEarlierProcessRefusesUntilTheUserRetries() throws {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: QwenLoadGuard.appKey)
        let nextProcess = QwenLoadGuard(defaults: defaults)
        #expect(throws: TranscriptionEngineError.modelLoadFailed) { try nextProcess.refuseIfAnEarlierLoadEndedTheApp() }
        #expect(throws: TranscriptionEngineError.modelLoadFailed) { try nextProcess.refuseIfAnEarlierLoadEndedTheApp() }
        #expect(defaults.bool(forKey: QwenLoadGuard.appKey), "a refusal clears nothing")
        nextProcess.allowRetry()
        #expect(defaults.object(forKey: QwenLoadGuard.appKey) == nil)
        try nextProcess.refuseIfAnEarlierLoadEndedTheApp()
    }

    /// The decision is taken at the first load of a process: a flag set later by this process's own
    /// load (which it then clears) does not make it refuse.
    @Test func theDecisionIsTakenAtTheFirstLoad() throws {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let loadGuard = QwenLoadGuard(defaults: defaults)
        try loadGuard.refuseIfAnEarlierLoadEndedTheApp()
        defaults.set(true, forKey: QwenLoadGuard.appKey)
        try loadGuard.refuseIfAnEarlierLoadEndedTheApp()
    }
}

/// The engine and the session around the two load guards, and the download-only prefetch.
@Suite(.serialized)
struct TranscriptionLoadSafetyTests {
    private static func suite() -> (UserDefaults, String) {
        let name = "shroud.tests.load-safety." + UUID().uuidString
        return (UserDefaults(suiteName: name) ?? .standard, name)
    }

    /// Too little memory left: the installed model is "could not be loaded", and nothing is built.
    @Test(.timeLimit(.minutes(1)))
    func tooLittleMemoryIsALoadFailure() async throws {
        let files = try ReadyFiles()
        defer { files.remove() }
        let reads = CallCounter()
        let engine = SherpaQwenEngine(store: files, availableMemory: { reads.add(); return 1 })
        await #expect(throws: TranscriptionEngineError.modelLoadFailed) {
            try await engine.prepare(model: .qwen3_0_6b, progress: nil)
        }
        #expect(reads.value == 1)
        #expect(await engine.isLoaded == false)
    }

    /// The app engine finds the flag of a load that ended the last process: an automatic run is
    /// refused without loading (memory is never even read) and the flag stays.
    @Test(.timeLimit(.minutes(1)))
    func anAutomaticRunAfterAKilledLoadRefusesWithoutLoading() async throws {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: QwenLoadGuard.appKey)
        let files = try ReadyFiles()
        defer { files.remove() }
        let reads = CallCounter()
        let engine = SherpaQwenEngine(
            store: files,
            loadGuard: QwenLoadGuard(defaults: defaults),
            availableMemory: { reads.add(); return 1 }
        )
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)", defaults: defaults)
        await #expect(throws: TranscriptionEngineError.modelLoadFailed) {
            _ = try await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote())
        }
        #expect(reads.value == 0, "no load was attempted")
        #expect(defaults.bool(forKey: QwenLoadGuard.appKey))
    }

    /// A run the person asked for clears the flag and goes on to load, without reading the memory
    /// figure, even though it is far too low. The hook stops the test before the native build and
    /// sees the guard's flag set around it.
    @Test(.timeLimit(.minutes(1)))
    func aRunTheUserAskedForClearsTheFlagAndLoadsWithoutTheMemoryCheck() async throws {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: QwenLoadGuard.appKey)
        let files = try ReadyFiles()
        defer { files.remove() }
        let reads = CallCounter()
        let builds = CallCounter()
        let flagSeen = CallCounter()
        let engine = SherpaQwenEngine(
            store: files,
            loadGuard: QwenLoadGuard(defaults: defaults),
            availableMemory: { reads.add(); return 1 },
            beforeNativeBuild: {
                builds.add()
                if defaults.bool(forKey: QwenLoadGuard.appKey) { flagSeen.add() }
                throw TranscriptionEngineError.failed("stopped before the native build")
            }
        )
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)", defaults: defaults)
        await #expect(throws: TranscriptionEngineError.failed("stopped before the native build")) {
            _ = try await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote(userAsked: true))
        }
        #expect(builds.value == 1, "the load went ahead")
        #expect(reads.value == 0, "the memory check was skipped")
        #expect(flagSeen.value == 1, "the flag was set around the build")
        #expect(defaults.object(forKey: QwenLoadGuard.appKey) == nil)
    }

    /// The go-ahead covers the person's own run only: the automatic run after it is checked again.
    @Test(.timeLimit(.minutes(1)))
    func theUsersGoAheadCoversOneRunOnly() async throws {
        let files = try ReadyFiles()
        defer { files.remove() }
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let reads = CallCounter()
        let builds = CallCounter()
        let engine = SherpaQwenEngine(
            store: files,
            availableMemory: { reads.add(); return 1 },
            beforeNativeBuild: {
                builds.add()
                throw TranscriptionEngineError.failed("stopped before the native build")
            }
        )
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)", defaults: defaults)
        _ = try? await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote(userAsked: true))
        await #expect(throws: TranscriptionEngineError.modelLoadFailed) {
            _ = try await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote())
        }
        #expect(builds.value == 1, "only the run the person asked for reached the build")
        #expect(reads.value == 1, "the automatic run read the memory figure and was refused")
    }

    /// The app's engine carries the guard on the fixed key; the test instance has none.
    @Test func onlyTheAppEngineGuardsAgainstAKilledLoad() async throws {
        #expect(await TranscriptionSession.makeAppEngine().guardsAgainstAKilledLoad)
#if DEBUG
        #expect(await TestTranscription.makeQwenTestEngine().guardsAgainstAKilledLoad == false)
#endif
    }

    /// The engine's download-only call installs a missing model and loads nothing.
    @Test(.timeLimit(.minutes(1)))
    func theEngineDownloadLoadsNothing() async throws {
        let files = StubInstallFiles()
        let engine = SherpaQwenEngine(store: files, downloadsMissingModel: true, screenAwake: await ScreenAwake.inert())
        try await engine.download(model: .qwen3_0_6b, progress: nil)
        #expect(await files.installs == [.qwen3_0_6b])
        #expect(await files.directoryCalls == 0, "no load looked for the files")
        #expect(await engine.isLoaded == false)
        // Installed already: a second call fetches nothing.
        try await engine.download(model: .qwen3_0_6b, progress: nil)
        #expect(await files.installs == [.qwen3_0_6b])
    }

    /// The test instance never downloads, through this call either.
    @Test(.timeLimit(.minutes(1)))
    func theTestInstanceDownloadsNothing() async {
        let files = StubInstallFiles()
        let engine = SherpaQwenEngine(id: "sherpa-qwen3-test", store: files, screenAwake: await ScreenAwake.inert())
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            try await engine.download(model: .qwen3_1_7b, progress: nil)
        }
        #expect(await files.installs.isEmpty)
    }

    /// A completed download-only prepare counts as installed (the gate of the automatic transcript
    /// on send), without claiming the model is loaded: the next transcription still prepares.
    @Test(.timeLimit(.minutes(1)))
    func aSessionDownloadMarksTheModelInstalledWithoutLoadingIt() async throws {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let engine = RecordingEngine()
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)", defaults: defaults)
        #expect(await session.isPrepared == false)
        try await session.download()
        #expect(await engine.events == ["download"])
        #expect(await session.isPrepared)
        _ = try await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote())
        #expect(await engine.events == ["download", "prepare", "transcribe"])
    }

    /// The prefetch at recording start only downloads.
    @Test(.timeLimit(.minutes(1)))
    func thePrefetchAtRecordingStartOnlyDownloads() async {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let engine = RecordingEngine()
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)", defaults: defaults)
        #expect(await VoiceTranscriber.prepareModel(session: session))
        #expect(await engine.events == ["download"])
    }

    /// A tap on Transcribe tells the engine the person asked; an automatic run does not.
    @Test(.timeLimit(.minutes(1)))
    func onlyARunTheUserAskedForAllowsALoadRetry() async throws {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let engine = RecordingEngine()
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)", defaults: defaults)
        let audio = try TestAudio.silentWAVData()
        _ = try await VoiceTranscriber.transcribe(audioData: audio, session: session)
        #expect(await engine.events.contains("allowLoadRetry") == false)
        _ = try await VoiceTranscriber.transcribe(audioData: audio, userAsked: true, session: session)
        #expect(await engine.events.contains("allowLoadRetry"))
    }
}

// MARK: - Helpers

/// Half a second of silent 16 kHz mono PCM as WAV bytes (test input, not a voice note).
enum TestAudio {
    static func silentWAVData() throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("load-safety-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }
}

extension ScreenAwake {
    /// A `ScreenAwake` over nothing, for tests that do not look at the screen.
    @MainActor static func inert() -> ScreenAwake {
        ScreenAwake(isDisabled: { false }, setDisabled: { _ in })
    }
}

/// Every file the engine checks, present and readable (empty) in a folder of its own, so a load
/// gets past the file checks to the guards. No test lets it reach the native build.
final class ReadyFiles: QwenModelFiles, Sendable {
    let folder: URL

    init() throws {
        folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ready-files-\(UUID().uuidString)", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: folder.appendingPathComponent("tokenizer"), withIntermediateDirectories: true)
        for name in [
            "conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx", "vad.onnx",
            "tokenizer/merges.txt", "tokenizer/tokenizer_config.json", "tokenizer/vocab.json",
        ] {
            files.createFile(atPath: folder.appendingPathComponent(name).path, contents: Data())
        }
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func isInstalled(_: TranscriptionModelID) async -> Bool { true }
    func directory(for _: TranscriptionModelID) async -> URL { folder }
    func vadFile() async -> URL { folder.appendingPathComponent("vad.onnx") }
    func install(_: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {}
}

/// Nothing is installed until `install` runs; records installs and folder lookups (loads).
actor StubInstallFiles: QwenModelFiles {
    private var installed: Set<TranscriptionModelID> = []
    private(set) var installs: [TranscriptionModelID] = []
    private(set) var directoryCalls = 0

    func isInstalled(_ id: TranscriptionModelID) -> Bool { installed.contains(id) }
    func directory(for _: TranscriptionModelID) -> URL {
        directoryCalls += 1
        return URL(fileURLWithPath: "/nonexistent/qwen")
    }
    func vadFile() -> URL { URL(fileURLWithPath: "/nonexistent/qwen/vad.onnx") }
    func install(_ id: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        installs.append(id)
        installed.insert(id)
    }
}

/// Records which engine calls the session made, in order.
actor RecordingEngine: TranscriptionEngine {
    nonisolated let id = "recording-\(UUID().uuidString)"
    private(set) var events: [String] = []

    func download(model _: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        events.append("download")
    }
    func prepare(model _: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        events.append("prepare")
    }
    func allowLoadRetry() async {
        events.append("allowLoadRetry")
    }
    func transcribe(fileURL _: URL, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        events.append("transcribe")
        return TranscriptionOutput(text: "", language: nil, confidence: 0)
    }
    func transcribe(samples _: [Float], sampleRate _: Double, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        events.append("transcribe")
        return TranscriptionOutput(text: "ok", language: nil, confidence: 0)
    }
}

/// Counts calls from any thread.
final class CallCounter: Sendable {
    private let stored = Mutex(0)
    var value: Int { stored.withLock { $0 } }
    func add() { stored.withLock { $0 += 1 } }
}
