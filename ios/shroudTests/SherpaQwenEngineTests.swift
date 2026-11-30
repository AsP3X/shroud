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
#endif
