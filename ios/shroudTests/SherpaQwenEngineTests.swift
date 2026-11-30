#if DEBUG
import Foundation
import Testing
@testable import shroud

/// The debug-only Qwen3-ASR engine's refusals. Every case here runs with an empty model folder and
/// no network: the engine must answer with an error before it builds any sherpa-onnx object, whose
/// Swift wrapper would crash the process on a missing file.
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
    @Test func unloadDuringALoadWaitsForTheLoad() async {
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
    @Test func threeQueuedCallsAllReturnInOrder() async {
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

    /// The test path passes samples only.
    @Test func transcribingAFileIsUnavailable() async {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SherpaQwenEngine(store: store)
        await #expect(throws: TranscriptionEngineError.unavailable) {
            _ = try await engine.transcribe(
                fileURL: URL(fileURLWithPath: "/nonexistent.m4a"),
                request: .voiceNote()
            )
        }
    }

    @Test func idIsSherpaQwen3() {
        let (store, directory) = Self.emptyStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(SherpaQwenEngine(store: store).id == "sherpa-qwen3")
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
#endif
