import Foundation
import Synchronization
import Testing
import UIKit
@testable import shroud

/// What making Qwen3-ASR the app's engine added around it: the screen kept awake during a model
/// download, the model freed under memory pressure, in the background and on lock (never under a
/// running decode), the test engine's own ready marker, and the load-failure sentence.
@MainActor
struct ScreenAwakeTests {
    final class Fake {
        var disabled: Bool
        var sets: [Bool] = []
        init(disabled: Bool = false) { self.disabled = disabled }
    }

    private func make(_ fake: Fake) -> ScreenAwake {
        ScreenAwake(isDisabled: { fake.disabled }, setDisabled: { fake.disabled = $0; fake.sets.append($0) })
    }

    @Test func aHoldRestoresThePreviousValueOnSuccess() async throws {
        for before in [false, true] {
            let fake = Fake(disabled: before)
            let awake = make(fake)
            let value = try await awake.whileRunning {
                #expect(fake.disabled)
                return 7
            }
            #expect(value == 7)
            #expect(fake.disabled == before)
            #expect(!awake.isHolding)
        }
    }

    @Test func aHoldRestoresThePreviousValueOnFailure() async {
        let fake = Fake()
        let awake = make(fake)
        await #expect(throws: URLError.self) {
            try await awake.whileRunning { throw URLError(.networkConnectionLost) }
        }
        #expect(fake.disabled == false)
        #expect(fake.sets == [true, false])
    }

    @Test(.timeLimit(.minutes(1)))
    func aHoldRestoresThePreviousValueOnCancellation() async {
        let fake = Fake()
        let awake = make(fake)
        let task = Task { @MainActor in
            try await awake.whileRunning {
                try await Task.sleep(for: .seconds(60))
            }
        }
        while fake.sets.isEmpty { await Task.yield() }
        #expect(fake.disabled)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fake.disabled == false)
        #expect(fake.sets == [true, false])
    }

    /// Two downloads overlap (the app's model and a Developer-screen test model): the screen stays
    /// awake until the last ends, then gets the value from before the first.
    @Test func overlappingHoldsRestoreOnceTheLastEnds() {
        let fake = Fake()
        let awake = make(fake)
        awake.begin()
        awake.begin()
        awake.end()
        #expect(fake.disabled)
        awake.end()
        #expect(fake.disabled == false)
        awake.end()
        #expect(fake.sets == [true, false])
    }
}

/// The three triggers that free the app's model, against a notification center of its own.
@MainActor
struct TranscriptionMemoryReliefTests {
    @Test(.timeLimit(.minutes(1)))
    func aMemoryWarningBackgroundAndLockEachFreeTheModel() async {
        let center = NotificationCenter()
        let releases = Counter()
        let relief = TranscriptionMemoryRelief(
            center: center,
            onMemoryWarning: { releases.add() },
            onLockOrBackground: { releases.add() }
        )
        relief.start()
        relief.start() // A second start registers nothing more.
        #expect(relief.observerCount == 2)

        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        while releases.value < 1 { await Task.yield() }
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        while releases.value < 2 { await Task.yield() }
        relief.appLocked()
        while releases.value < 3 { await Task.yield() }
        // Another notification name frees nothing.
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(releases.value == 3)
    }

    /// The session frees the model only after the transcription that is running: the engine's
    /// `unload` comes after the decode ends, though it was asked for in the middle of it.
    @Test(.timeLimit(.minutes(1)))
    func releasingMemoryDuringADecodeHappensAfterIt() async throws {
        let engine = GatedEngine()
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)")
        try await session.prepare(model: .qwen3_0_6b)
        let decode = Task { try await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote()) }
        await engine.waitUntilDecoding()
        let release = Task { await session.releaseMemory() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await engine.events == ["prepare", "decode start"], "the unload waits for the decode")
        await engine.finishDecode()
        _ = try await decode.value
        await release.value
        #expect(await engine.events == ["prepare", "decode start", "decode end", "unload"])
        // The next note prepares (loads) again.
        _ = try await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote())
        #expect(await engine.events.filter { $0 == "prepare" }.count == 2)
    }

    /// A memory warning during a prepare of the real engine: the unload waits at the engine's gate
    /// behind the prepare (which is mid-load, parked in the store) and does not cancel it.
    @Test(.timeLimit(.minutes(1)))
    func releasingMemoryWaitsForAPrepareInFlightAndCancelsNothing() async {
        let files = ParkedStore()
        let engine = SherpaQwenEngine(store: files)
        let session = TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)")
        let prepare = Task { try? await session.prepare(model: .qwen3_0_6b) }
        await files.waitUntilParked()
        let release = Task { await session.releaseMemory() }
        while await engine.waiterCount < 1 { await Task.yield() }
        #expect(await files.answered == false, "the unload waits behind the prepare")
        await files.answer(installed: false)
        await prepare.value
        await release.value
        #expect(await files.sawCancellation == false)
        #expect(await engine.isLoaded == false)
    }
}

/// The test path's Qwen engine has its own ready marker, so a test run (say with the 1.7B) leaves
/// the app's `transcription.sherpa-qwen3.ready` alone.
struct QwenReadyMarkerTests {
    @Test func aTestRunNeverChangesTheAppReadyMarker() async throws {
        let name = "shroud.tests.ready." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let appKey = TranscriptionSession.readyKey(engineID: SherpaQwenEngine.engineID)
        #expect(appKey == "transcription.sherpa-qwen3.ready")
        defaults.set("qwen3-0.6b", forKey: appKey)

        let testSession = TranscriptionSession(
            engine: IdentifiedEngine(id: "sherpa-qwen3-test"),
            modelKey: "transcription.test.model",
            defaults: defaults
        )
        try await testSession.prepare(model: .qwen3_1_7b)
        #expect(defaults.string(forKey: appKey) == "qwen3-0.6b")
        #expect(defaults.string(forKey: "transcription.sherpa-qwen3-test.ready") == "qwen3-1.7b")
#if DEBUG
        #expect(TestTranscription.qwenTestEngineID == "sherpa-qwen3-test")
#endif
    }
}

/// The sentence a model that will not load shows on a voice note, and on the debug test panel.
@MainActor
struct ModelLoadFailureSentenceTests {
    @Test func aModelThatCannotLoadSaysSoOnAVoiceNote() {
        #expect(TranscriptionEngineError.modelLoadFailed.errorDescription == "The speech model could not be loaded on this phone.")
        #expect(VoiceTranscriber.TranscribeError.modelLoadFailed.errorDescription == "The speech model could not be loaded on this phone.")
#if DEBUG
        #expect(TestTranscription.sentence(for: .modelLoadFailed) == "The test model could not be loaded on this phone.")
#endif
    }

    /// The normal path maps the engine's case to its own, through the real `transcribe`.
    @Test func theNormalPathShowsTheLoadFailure() async {
        let session = TranscriptionSession(engine: FailingEngine(), modelKey: "transcription.test-\(UUID().uuidString)")
        do {
            _ = try await VoiceTranscriber.transcribe(audioData: Data(), session: session)
            Issue.record("expected a failure")
        } catch {
            #expect(error.localizedDescription == "The speech model could not be loaded on this phone.")
        }
    }
}

/// A store whose first `isInstalled` (the prepare's) suspends until the test answers it, and
/// records whether the asking task was cancelled meanwhile.
private actor ParkedStore: QwenModelFiles {
    private var parked: CheckedContinuation<Bool, Never>?
    private(set) var answered = false
    private(set) var sawCancellation = false

    func isInstalled(_: TranscriptionModelID) async -> Bool {
        guard !answered else { return false }
        let installed = await withCheckedContinuation { parked = $0 }
        sawCancellation = Task.isCancelled
        return installed
    }

    func directory(for _: TranscriptionModelID) -> URL { URL(fileURLWithPath: "/nonexistent/qwen") }
    func vadFile() -> URL { URL(fileURLWithPath: "/nonexistent/qwen/vad.onnx") }
    func install(_: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {}

    func waitUntilParked() async {
        while parked == nil { await Task.yield() }
    }

    func answer(installed: Bool) {
        answered = true
        parked?.resume(returning: installed)
        parked = nil
    }
}

/// Prepares at once, and decodes until the test lets it finish.
private actor GatedEngine: TranscriptionEngine {
    nonisolated let id = "gated-\(UUID().uuidString)"
    private(set) var events: [String] = []
    private var decodeGate: CheckedContinuation<Void, Never>?

    func prepare(model _: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        events.append("prepare")
    }

    func transcribe(fileURL _: URL, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(text: "", language: nil, confidence: 0)
    }

    func transcribe(samples _: [Float], sampleRate _: Double, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        events.append("decode start")
        if !events.contains("decode end") {
            await withCheckedContinuation { decodeGate = $0 }
        }
        events.append("decode end")
        return TranscriptionOutput(text: "ok", language: nil, confidence: 0)
    }

    func unload() async {
        events.append("unload")
    }

    func waitUntilDecoding() async {
        while decodeGate == nil { await Task.yield() }
    }

    func finishDecode() {
        decodeGate?.resume()
        decodeGate = nil
    }
}

/// Counts calls from any thread.
private final class Counter: Sendable {
    private let stored = Mutex(0)
    var value: Int { stored.withLock { $0 } }
    func add() { stored.withLock { $0 += 1 } }
}

/// Every prepare finds files it cannot load.
private struct FailingEngine: TranscriptionEngine {
    let id = "failing-\(UUID().uuidString)"
    func prepare(model _: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        throw TranscriptionEngineError.modelLoadFailed
    }
    func transcribe(fileURL _: URL, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        throw TranscriptionEngineError.modelLoadFailed
    }
    func transcribe(samples _: [Float], sampleRate _: Double, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        throw TranscriptionEngineError.modelLoadFailed
    }
}
