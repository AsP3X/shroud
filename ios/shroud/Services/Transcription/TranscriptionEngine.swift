import Foundation

/// The only contract chat, recording, and (later) live calls talk to.
///
/// Harmony called WhisperKit from a pile of static helpers, so swapping models or adding a
/// second backend meant rewriting every call site. A new engine is a new type that satisfies
/// this protocol; `TranscriptionSession` is the single owner.
/// `nonisolated`: engines are actors of their own, not main-actor types (the app's default).
nonisolated protocol TranscriptionEngine: Sendable {
    var id: String { get }

    func prepare(
        model: TranscriptionModelID,
        progress: (@Sendable (Double) -> Void)?
    ) async throws

    func transcribe(fileURL: URL, request: TranscriptionRequest) async throws -> TranscriptionOutput

    /// Mono PCM in [-1, 1] at `sampleRate`; the engine resamples to its own rate. Used by live-call
    /// chunking and by voice notes decoded in memory, so neither writes a temp file.
    func transcribe(samples: [Float], sampleRate: Double, request: TranscriptionRequest) async throws -> TranscriptionOutput

    /// Drops the loaded model from memory. The next `transcribe` loads it again. Engines that hold
    /// nothing between calls keep the empty default.
    func unload() async

    /// Puts `model`'s files on the phone, verified, without loading anything into memory. The
    /// prefetch at recording start uses it, so a recording never runs beside a model load. Engines
    /// that cannot fetch without loading keep the default, which prepares (and so loads).
    func download(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws

    /// The person asked for this run (a tap on Transcribe): an engine that stopped loading after a
    /// load ended the app tries again. Automatic runs never call it. Default: nothing to forget.
    func allowLoadRetry() async
}

extension TranscriptionEngine {
    func unload() async {}

    func download(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        try await prepare(model: model, progress: progress)
    }

    func allowLoadRetry() async {}
}
