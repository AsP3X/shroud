#if DEBUG
import Foundation
import Synchronization

/// Debug-only: a test engine wrapped so the panel's decode time is the engine's own work. It times
/// only the wrapped engine's `transcribe` calls and hands the figure to the caller's
/// `DecodeSpan.current`; it forwards `id`, `prepare` and `unload` untouched, so ready markers and
/// model loads stay the wrapped engine's. It holds no audio and no text. Android's `TimedEngine`.
// Human: Waiting for the model slot and for the session's one-at-a-time queue happens outside this
// span, and so does a reload the session runs through `prepare` after an eviction. What remains
// inside is the engine's own `transcribe`: on iOS that includes resampling the note to 16 kHz
// (the Qwen engine resamples inside `transcribe(samples:sampleRate:)`; Android resamples before),
// and would include a lazy reload if the engine's model were freed without the session knowing
// (every test unload goes through the session, which then prepares again first).
// Agent: READS clock before and after engine.transcribe; WRITES DecodeSpan.current only.
nonisolated struct TimedEngine: TranscriptionEngine {
    let engine: any TranscriptionEngine
    /// Monotonic time; the coordinator's clock.
    let clock: @Sendable () -> ContinuousClock.Instant

    var id: String { engine.id }

    func prepare(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        try await engine.prepare(model: model, progress: progress)
    }

    func transcribe(fileURL: URL, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let started = clock()
        let output = try await engine.transcribe(fileURL: fileURL, request: request)
        DecodeSpan.current?.record(clock() - started)
        return output
    }

    func transcribe(samples: [Float], sampleRate: Double, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let started = clock()
        let output = try await engine.transcribe(samples: samples, sampleRate: sampleRate, request: request)
        DecodeSpan.current?.record(clock() - started)
        return output
    }

    func unload() async {
        await engine.unload()
    }
}

/// Debug-only: carries one test run's decode time from `TimedEngine` back to the coordinator. The
/// coordinator binds a fresh span as the task-local `current` around `session.transcribe`; the
/// session, the slot and the session's queue task (an unstructured `Task`, which inherits
/// task-locals) reach the engine from that task, so the engine records into this run's span and
/// no other. The value sits behind a `Mutex`, which is what makes the class `Sendable`.
nonisolated final class DecodeSpan: Sendable {
    @TaskLocal static var current: DecodeSpan?

    private let stored = Mutex<Duration?>(nil)

    /// How long the engine's `transcribe` took, or nil until it returned.
    var elapsed: Duration? { stored.withLock { $0 } }

    func record(_ duration: Duration) {
        stored.withLock { $0 = duration }
    }
}
#endif
