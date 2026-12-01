import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import shroud

/// The Qwen3-ASR engine's refusals, its download and its gate. Every case here runs without a model
/// and without a network: the engine must answer before it builds any sherpa-onnx object, whose Swift
/// wrapper would crash the process on a missing file. Downloads go to a stub store (`StubFiles`).
struct SherpaQwenEngineTests {
    /// A store over a fresh, empty folder. Its downloader is never called.
    private static func emptyStore() -> (QwenModelStore, URL) {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sherpa-qwen-engine-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let downloader = PinnedModelDownloader(session: URLSession(configuration: .ephemeral))
        return (QwenModelStore(directory: directory, downloader: downloader), directory)
    }

    @Test func refusesAWhisperModel() async {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SherpaQwenEngine(store: store)
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            try await engine.prepare(model: .small, progress: nil)
        }
    }

    @Test func refusesAQwenModelThatIsNotInstalled() async {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SherpaQwenEngine(store: store)
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            try await engine.prepare(model: .qwen3_0_6b, progress: nil)
        }
    }

    /// Nothing was ever prepared, so there is no model to load again.
    @Test func transcribeWithoutPrepareIsModelUnavailable() async {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SherpaQwenEngine(store: store)
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            _ = try await engine.transcribe(samples: [0, 0, 0], sampleRate: 16_000, request: .voiceNote())
        }
    }

    /// A prepare refused for missing files leaves nothing to load again after `unload`.
    @Test func transcribeAfterAFailedPrepareAndUnloadIsModelUnavailable() async {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SherpaQwenEngine(store: store)
        _ = try? await engine.prepare(model: .qwen3_0_6b, progress: nil)
        await engine.unload()
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            _ = try await engine.transcribe(samples: [0, 0, 0], sampleRate: 16_000, request: .voiceNote())
        }
    }

    /// Calls take turns through the engine's gate; a refused call must hand it on, or the rest hang.
    /// Eight refusals that never queue (the first returns before the next starts) prove only that
    /// refusing leaves the gate free; the queued hand-off is `threeQueuedCallsAllReturnInOrder`.
    @Test func concurrentRefusalsAllReturn() async {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SherpaQwenEngine(store: store)
        let refusals = await withTaskGroup(of: Bool.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    do {
                        _ = try await engine.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote())
                        return false
                    } catch {
                        return error as? TranscriptionEngineError == .modelUnavailable
                    }
                }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(refusals == 8)
    }

    /// An `unload` that arrives while a `prepare` is suspended inside its load must wait for it and
    /// free whatever it loaded; otherwise the model stays resident after the caller unloaded.
    @Test(.timeLimit(.minutes(1)))
    func unloadDuringALoadWaitsForTheLoad() async {
        let files = ParkingFiles()
        let engine = SherpaQwenEngine(store: files)
        let events = EventLog()
        let prepare = Task {
            _ = try? await engine.prepare(model: .qwen3_0_6b, progress: nil)
            await events.add("prepare")
        }
        await files.waitForParked(1)
        let unload = Task {
            await engine.unload()
            await events.add("unload")
        }
        // Long enough for an unload that bypasses the gate to return; the gated one is still waiting.
        try? await Task.sleep(for: .milliseconds(150))
        await events.add("load answers")
        await files.answerNext(installed: false)
        await prepare.value
        await unload.value
        let order = await events.all
        #expect(order.firstIndex(of: "load answers") ?? 99 < order.firstIndex(of: "unload") ?? -1, "\(order)")
        #expect(order.count == 3, "\(order)")
        #expect(await engine.isLoaded == false)
    }

    /// Prepare, unload, prepare queued behind one another: the first fails, and each next call runs
    /// only after the one before it released the gate, in arrival order.
    @Test(.timeLimit(.minutes(1)))
    func threeQueuedCallsAllReturnInOrder() async {
        let files = ParkingFiles()
        let engine = SherpaQwenEngine(store: files)
        let first = Task { try? await engine.prepare(model: .qwen3_0_6b, progress: nil) }
        await files.waitForParked(1)
        let unload = Task { await engine.unload() }
        await engine.waitForWaiters(1)
        let second = Task { try? await engine.prepare(model: .qwen3_0_6b, progress: nil) }
        await engine.waitForWaiters(2)
        #expect(await files.calls == 1)

        await files.answerNext(installed: false)
        // The unload ran first and released the gate, so the second prepare holds it and nothing waits.
        await files.waitForParked(1)
        #expect(await files.calls == 2)
        #expect(await engine.waiterCount == 0)
        await files.answerNext(installed: false)
        await first.value
        await unload.value
        await second.value
        #expect(await engine.isLoaded == false)
    }

    // MARK: - Files

    /// A file that cannot be read is a plain failure, with the engine's fixed sentence.
    @Test func anUnreadableFileFails() async {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SherpaQwenEngine(store: store)
        await #expect(throws: TranscriptionEngineError.failed(SherpaQwenEngine.failedMessage)) {
            _ = try await engine.transcribe(
                fileURL: URL(fileURLWithPath: "/nonexistent.m4a"),
                request: .voiceNote()
            )
        }
    }

    /// A readable file is decoded in memory and handed to the samples path, which (with nothing
    /// prepared) answers as it does for samples. It used to refuse every file with `.unavailable`.
    @Test func aFileIsDecodedAndTranscribedLikeSamples() async throws {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try Self.silentWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = SherpaQwenEngine(store: store)
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            _ = try await engine.transcribe(fileURL: url, request: .voiceNote())
        }
    }

    /// Half a second of silent 16 kHz mono PCM in a temp WAV (test input, not a voice note).
    private static func silentWAV() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qwen-file-\(UUID().uuidString).wav")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    // MARK: - Ids

    @Test func theAppInstanceIsSherpaQwen3AndTheTestInstanceHasItsOwnId() {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(SherpaQwenEngine(store: store).id == "sherpa-qwen3")
        #expect(SherpaQwenEngine(id: "sherpa-qwen3-test", store: store).id == "sherpa-qwen3-test")
        let app = TranscriptionSession.makeAppEngine()
        #expect(app.id == "sherpa-qwen3")
        #expect(app.downloadsMissingModel)
#if DEBUG
        let test = TestTranscription.makeQwenTestEngine()
        #expect(test.id == "sherpa-qwen3-test")
        #expect(!test.downloadsMissingModel)
        #expect(TimedEngine(engine: test, clock: { ContinuousClock.now }).id == "sherpa-qwen3-test")
#endif
    }

    // MARK: - Download (the app's instance)

    /// A missing model is installed through the store, the progress reaches the caller, the screen
    /// is kept awake meanwhile and restored after, and the engine goes on to load the files (here
    /// absent, so the load answers `.modelUnavailable` after asking for the model's folder).
    @Test(.timeLimit(.minutes(1)))
    func theAppInstanceDownloadsAMissingModelAndReportsProgress() async throws {
        let files = StubFiles()
        let screen = await FakeScreen.make()
        let engine = SherpaQwenEngine(store: files, downloadsMissingModel: true, screenAwake: await screen.awake)
        let seen = ProgressLog()
        await files.onInstall { progress in
            #expect(await screen.disabled, "the screen is kept awake during the download")
            progress?(0.25)
            progress?(0.5)
            progress?(1)
        }
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            try await engine.prepare(model: .qwen3_0_6b) { seen.add($0) }
        }
        #expect(await files.installs == [.qwen3_0_6b])
        #expect(seen.values == [0.25, 0.5, 1])
        #expect(await files.directoryCalls == 1, "after the download the engine went on to load")
        #expect(await screen.disabled == false)
        #expect(await screen.sets == [true, false])
    }

    /// The test instance never downloads: a missing model is "not downloaded", with no install.
    @Test(.timeLimit(.minutes(1)))
    func theTestInstanceNeverDownloads() async {
        let files = StubFiles()
        let screen = await FakeScreen.make()
        let engine = SherpaQwenEngine(id: "sherpa-qwen3-test", store: files, screenAwake: await screen.awake)
        let seen = ProgressLog()
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            try await engine.prepare(model: .qwen3_1_7b) { seen.add($0) }
        }
        #expect(await files.installs.isEmpty)
        #expect(await files.directoryCalls == 0)
        #expect(seen.values.isEmpty)
        #expect(await screen.sets.isEmpty)
    }

    /// A failed download is `.modelUnavailable` (its sentence asks to check the connection), as
    /// `WhisperKitEngine` answers; nothing is loaded and the screen is restored.
    @Test(.timeLimit(.minutes(1)))
    func aFailedDownloadIsModelUnavailable() async {
        let files = StubFiles()
        let screen = await FakeScreen.make()
        let engine = SherpaQwenEngine(store: files, downloadsMissingModel: true, screenAwake: await screen.awake)
        await files.onInstall { _ in throw PinnedDownloadError.http(status: 503) }
        await #expect(throws: TranscriptionEngineError.modelUnavailable) {
            try await engine.prepare(model: .qwen3_0_6b, progress: nil)
        }
        #expect(await files.installs == [.qwen3_0_6b])
        #expect(await files.directoryCalls == 0)
        #expect(await screen.sets == [true, false])
    }

    /// Running out of space is not a connection problem: the store's own refusal, Foundation's
    /// out-of-space write error and ENOSPC each give the space sentence, and nothing is loaded.
    @Test(.timeLimit(.minutes(1)))
    func aFullDiskSaysThereIsNotEnoughSpace() async {
        let failures: [any Error & Sendable] = [
            PinnedDownloadError.insufficientSpace(needed: 756_000_000),
            CocoaError(.fileWriteOutOfSpace),
            POSIXError(.ENOSPC),
        ]
        for failure in failures {
            let files = StubFiles()
            let screen = await FakeScreen.make()
            let engine = SherpaQwenEngine(store: files, downloadsMissingModel: true, screenAwake: await screen.awake)
            await files.onInstall { _ in throw failure }
            do {
                try await engine.download(model: .qwen3_0_6b, progress: nil)
                Issue.record("expected a failure for \(failure)")
            } catch {
                #expect(error as? TranscriptionEngineError == .insufficientSpace, "\(failure)")
                #expect(error.localizedDescription == "Not enough free space for the speech model. It needs about 1 GB.")
            }
            #expect(await files.directoryCalls == 0)
        }
    }

    /// A network failure and a checksum mismatch still ask to check the connection.
    @Test(.timeLimit(.minutes(1)))
    func networkAndChecksumFailuresStillBlameTheConnection() async {
        let failures: [any Error & Sendable] = [
            URLError(.notConnectedToInternet),
            PinnedDownloadError.hashMismatch(file: "encoder.int8.onnx"),
        ]
        for failure in failures {
            let files = StubFiles()
            let screen = await FakeScreen.make()
            let engine = SherpaQwenEngine(store: files, downloadsMissingModel: true, screenAwake: await screen.awake)
            await files.onInstall { _ in throw failure }
            do {
                try await engine.prepare(model: .qwen3_0_6b, progress: nil)
                Issue.record("expected a failure for \(failure)")
            } catch {
                #expect(error as? TranscriptionEngineError == .modelUnavailable, "\(failure)")
                #expect(error.localizedDescription == "Couldn't download the transcription model. Check your connection and try again.")
            }
        }
    }

    /// Every surface shows the same space sentence, the debug test panel included.
    @MainActor
    @Test func theSpaceSentenceIsTheSameEverywhere() {
        let sentence = "Not enough free space for the speech model. It needs about 1 GB."
        #expect(TranscriptionEngineError.insufficientSpace.errorDescription == sentence)
        #expect(VoiceTranscriber.TranscribeError.insufficientSpace.errorDescription == sentence)
#if DEBUG
        #expect(TestTranscription.sentence(for: .insufficientSpace) == sentence)
#endif
    }

    /// Cancelling the caller cancels the download and reaches the caller as `CancellationError`,
    /// even when the download itself reports URLSession's own `URLError(.cancelled)`.
    @Test(.timeLimit(.minutes(1)))
    func cancellingADownloadPropagates() async {
        let files = StubFiles()
        let screen = await FakeScreen.make()
        let engine = SherpaQwenEngine(store: files, downloadsMissingModel: true, screenAwake: await screen.awake)
        await files.onInstall { _ in
            while !Task.isCancelled { await Task.yield() }
            throw URLError(.cancelled)
        }
        let prepare = Task { try await engine.prepare(model: .qwen3_0_6b, progress: nil) }
        await files.waitForInstalls(1)
        prepare.cancel()
        await #expect(throws: CancellationError.self) { try await prepare.value }
        #expect(await files.directoryCalls == 0)
        #expect(await screen.disabled == false)
        #expect(await screen.sets == [true, false])
    }
}

/// A model-file source whose `isInstalled` suspends until the test answers it, in call order.
private actor ParkingFiles: QwenModelFiles {
    private var parked: [CheckedContinuation<Bool, Never>] = []
    private(set) var calls = 0

    func isInstalled(_: TranscriptionModelID) async -> Bool {
        calls += 1
        return await withCheckedContinuation { parked.append($0) }
    }

    func directory(for _: TranscriptionModelID) -> URL { URL(fileURLWithPath: "/nonexistent/qwen") }
    func vadFile() -> URL { URL(fileURLWithPath: "/nonexistent/qwen/vad.onnx") }
    func install(_: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        Issue.record("the engine without downloadsMissingModel must never install")
    }

    /// Answers the oldest parked `isInstalled` call.
    func answerNext(installed: Bool) {
        parked.removeFirst().resume(returning: installed)
    }

    /// Returns once `count` calls are parked (gives up after five seconds; the test then fails).
    func waitForParked(_ count: Int) async {
        for _ in 0 ..< 1000 where parked.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A store stand-in for the download path: nothing is installed until `install` succeeds, which
/// runs the test's `behaviour`; it records every install and every folder lookup (a load).
private actor StubFiles: QwenModelFiles {
    typealias Behaviour = @Sendable ((@Sendable (Double) -> Void)?) async throws -> Void

    private var installed: Set<TranscriptionModelID> = []
    private var behaviour: Behaviour = { _ in }
    private(set) var installs: [TranscriptionModelID] = []
    private(set) var directoryCalls = 0

    func onInstall(_ behaviour: @escaping Behaviour) {
        self.behaviour = behaviour
    }

    func isInstalled(_ id: TranscriptionModelID) -> Bool { installed.contains(id) }

    func directory(for _: TranscriptionModelID) -> URL {
        directoryCalls += 1
        return URL(fileURLWithPath: "/nonexistent/qwen")
    }

    func vadFile() -> URL { URL(fileURLWithPath: "/nonexistent/qwen/vad.onnx") }

    func install(_ id: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        installs.append(id)
        try await behaviour(progress)
        installed.insert(id)
    }

    /// Returns once `count` installs started (gives up after five seconds).
    func waitForInstalls(_ count: Int) async {
        for _ in 0 ..< 1000 where installs.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A fake idle timer and the `ScreenAwake` over it.
@MainActor
private final class FakeScreen {
    var disabled = false
    var sets: [Bool] = []
    private(set) var awake: ScreenAwake!

    static func make() -> FakeScreen {
        let screen = FakeScreen()
        screen.awake = ScreenAwake(
            isDisabled: { [unowned screen] in screen.disabled },
            setDisabled: { [unowned screen] value in
                screen.disabled = value
                screen.sets.append(value)
            }
        )
        return screen
    }
}

/// Progress values as the engine reported them, from any thread.
private final class ProgressLog: Sendable {
    private let stored = Mutex<[Double]>([])
    var values: [Double] { stored.withLock { $0 } }
    func add(_ value: Double) { stored.withLock { $0.append(value) } }
}

private extension SherpaQwenEngine {
    /// Returns once `count` calls queue behind the current one (gives up after five seconds).
    func waitForWaiters(_ count: Int) async {
        for _ in 0 ..< 1000 where waiterCount < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor EventLog {
    private(set) var all: [String] = []
    func add(_ event: String) { all.append(event) }
}
