import Foundation
import Testing
import UIKit
@testable import shroud

/// Lock and background cancel transcription work and free the model; a memory warning cancels
/// nothing; a model download carries on and loads nothing; the bubble shows no error for a run
/// that was cancelled. Fake engines with gates, no sleeps for correctness.
@Suite(.serialized)
struct TranscriptionLockTests {
    private static func session(_ engine: LockTestEngine) -> TranscriptionSession {
        TranscriptionSession(engine: engine, modelKey: "transcription.test-\(UUID().uuidString)")
    }

    private static func note(_ session: TranscriptionSession, generation: Int? = nil) async throws -> TranscriptionOutput {
        try await session.transcribe(samples: [0], sampleRate: 16_000, request: .voiceNote(), generation: generation)
    }

    /// A decode in flight when the lock arrives ends with `CancellationError`, and the engine is
    /// unloaded after it stopped.
    @Test(.timeLimit(.minutes(1)))
    func aDecodeInFlightIsCancelledByTheLockAndTheModelFreed() async throws {
        let engine = LockTestEngine(gateFirstDecode: true)
        let session = Self.session(engine)
        let running = Task { try await Self.note(session) }
        await engine.waitUntilDecoding()
        await session.cancelTranscriptionsAndFreeModel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        #expect(await engine.events == ["prepare", "decode start", "decode cancelled", "unload"])
    }

    /// A decode that finishes after the lock and still returns text (a native call cannot be
    /// interrupted) hands nothing back: the session drops the output.
    @Test(.timeLimit(.minutes(1)))
    func aDecodeThatFinishesAfterTheLockReturnsNoText() async throws {
        let engine = LockTestEngine(gateFirstDecode: true, ignoresCancellation: true)
        let session = Self.session(engine)
        let running = Task { try await Self.note(session) }
        await engine.waitUntilDecoding()
        await session.cancelTranscriptionsAndFreeModel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        #expect(await engine.events == ["prepare", "decode start", "decode end", "unload"])
    }

    /// A transcription queued behind the running one never reaches the engine's prepare or
    /// transcribe once the lock arrived.
    @Test(.timeLimit(.minutes(1)))
    func aQueuedTranscriptionNeverReachesTheEngine() async throws {
        let engine = LockTestEngine(gateFirstDecode: true)
        let session = Self.session(engine)
        let running = Task { try await Self.note(session) }
        await engine.waitUntilDecoding()
        let queued = Task { try await Self.note(session) }
        while await session.transcriptionsInFlight < 2 { await Task.yield() }
        await session.cancelTranscriptionsAndFreeModel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        await #expect(throws: CancellationError.self) { _ = try await queued.value }
        let events = await engine.events
        #expect(events.filter { $0 == "prepare" }.count == 1, "\(events)")
        #expect(events.filter { $0 == "decode start" }.count == 1, "\(events)")
    }

    /// Work that started before the lock but reaches the session after it (a note whose download
    /// finished behind the lock) is stale and loads nothing.
    @Test(.timeLimit(.minutes(1)))
    func workFromBeforeTheLockIsStale() async throws {
        let engine = LockTestEngine(gateFirstDecode: false)
        let session = Self.session(engine)
        let before = await session.generation
        await session.cancelTranscriptionsAndFreeModel()
        await #expect(throws: CancellationError.self) { _ = try await Self.note(session, generation: before) }
        #expect(await engine.events == ["unload"])
    }

    /// A transcription started after unlock (after the generation bump) works and loads again.
    @Test(.timeLimit(.minutes(1)))
    func aTranscriptionAfterUnlockWorks() async throws {
        let engine = LockTestEngine(gateFirstDecode: true)
        let session = Self.session(engine)
        let running = Task { try await Self.note(session) }
        await engine.waitUntilDecoding()
        await session.cancelTranscriptionsAndFreeModel()
        _ = try? await running.value
        let output = try await Self.note(session)
        #expect(output.text == "ok")
        #expect(await engine.events.suffix(3) == ["prepare", "decode start", "decode end"])
    }

    /// A memory warning cancels nothing: the decode completes, then the model is freed.
    @Test(.timeLimit(.minutes(1)))
    func aMemoryWarningCancelsNothing() async throws {
        let engine = LockTestEngine(gateFirstDecode: true)
        let session = Self.session(engine)
        let running = Task { try await Self.note(session) }
        await engine.waitUntilDecoding()
        let release = Task { await session.releaseMemory() }
        while await session.pendingJobCount < 2 { await Task.yield() }
        await engine.finishDecode()
        #expect(try await running.value.text == "ok")
        await release.value
        #expect(await engine.events == ["prepare", "decode start", "decode end", "unload"])
    }

    /// A download in flight is not cancelled by the lock, and loads nothing when it ends behind it.
    @Test(.timeLimit(.minutes(1)))
    func aDownloadCarriesOnThroughTheLockAndLoadsNothing() async throws {
        let engine = LockTestEngine(gateFirstDecode: false, gateDownload: true)
        let session = Self.session(engine)
        let download = Task { try await session.download() }
        await engine.waitUntilDownloading()
        await session.cancelTranscriptionsAndFreeModel()
        await engine.finishDownload()
        try await download.value
        #expect(await engine.downloadWasCancelled == false)
        #expect(await engine.events == ["download start", "unload", "download end"])
        #expect(await session.isPrepared, "the files count as installed")
    }

    /// A tapped note whose download finishes behind the lock ends silently: CancellationError, no
    /// load, no decode, the bubble's progress reset, and no sentence for the toast.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func aCancelledVoiceNoteShowsNoErrorAndResetsTheBubble() async throws {
        let engine = LockTestEngine(gateFirstDecode: false, gateDownload: true)
        let session = Self.session(engine)
        let audio = try TestAudio.silentWAVData()
        let id = UUID()
        let tap = Task { try await VoiceTranscriber.transcribe(audioData: audio, tracking: id, userAsked: true, session: session) }
        await engine.waitUntilDownloading()
        #expect(TranscriptionModelInstall.shared.isActive(for: id))
        await session.cancelTranscriptionsAndFreeModel()
        await engine.finishDownload()
        var caught: (any Error)?
        do { _ = try await tap.value } catch { caught = error }
        #expect(caught is CancellationError, "\(String(describing: caught))")
        #expect(VoiceTranscriber.userMessage(for: try #require(caught)) == nil)
        let events = await engine.events
        #expect(!events.contains("prepare") && !events.contains("decode start"), "\(events)")
        while TranscriptionModelInstall.shared.isActive(for: id) { await Task.yield() }
    }

    /// A real failure still has its sentence for the toast.
    @Test func aRealFailureStillHasASentence() {
        #expect(VoiceTranscriber.userMessage(for: VoiceTranscriber.TranscribeError.modelLoadFailed)
            == "The speech model could not be loaded on this phone.")
    }
}

/// Which trigger does what: a memory warning only frees the model; background and lock cancel.
@MainActor
struct TranscriptionMemoryReliefRoutingTests {
    @Test(.timeLimit(.minutes(1)))
    func backgroundAndLockCancelAndAMemoryWarningOnlyFrees() async {
        let center = NotificationCenter()
        let frees = CallCounter()
        let cancels = CallCounter()
        let relief = TranscriptionMemoryRelief(
            center: center,
            onMemoryWarning: { frees.add() },
            onLockOrBackground: { cancels.add() }
        )
        relief.start()
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        while frees.value < 1 { await Task.yield() }
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        while cancels.value < 1 { await Task.yield() }
        relief.appLocked()
        while cancels.value < 2 { await Task.yield() }
        #expect(frees.value == 1)
        #expect(cancels.value == 2)
    }
}

/// Prepares at once; decodes until the test lets it finish or the task is cancelled; downloads
/// until the test lets it finish (cancellation does not end a download early, but is recorded).
actor LockTestEngine: TranscriptionEngine {
    nonisolated let id = "lock-\(UUID().uuidString)"
    private(set) var events: [String] = []
    private(set) var downloadWasCancelled = false
    private var gateDecode: Bool
    private let gateDownload: Bool
    private var decodeGate: CheckedContinuation<Void, Never>?
    private var decodeCancelRequested = false
    private var downloadGate: CheckedContinuation<Void, Never>?

    /// True for an engine that, like a native decode call, finishes and returns its text even
    /// when the task was cancelled meanwhile.
    private let ignoresCancellation: Bool

    init(gateFirstDecode: Bool, gateDownload: Bool = false, ignoresCancellation: Bool = false) {
        gateDecode = gateFirstDecode
        self.gateDownload = gateDownload
        self.ignoresCancellation = ignoresCancellation
    }

    func download(model _: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        events.append("download start")
        if gateDownload { await withCheckedContinuation { downloadGate = $0 } }
        downloadWasCancelled = Task.isCancelled
        events.append("download end")
    }

    func prepare(model _: TranscriptionModelID, progress _: (@Sendable (Double) -> Void)?) async throws {
        events.append("prepare")
    }

    func transcribe(fileURL _: URL, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(text: "", language: nil, confidence: 0)
    }

    func transcribe(samples _: [Float], sampleRate _: Double, request _: TranscriptionRequest) async throws -> TranscriptionOutput {
        events.append("decode start")
        if gateDecode {
            gateDecode = false
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if decodeCancelRequested { continuation.resume() } else { decodeGate = continuation }
                }
            } onCancel: {
                Task { await self.cancelDecode() }
            }
        }
        if Task.isCancelled, !ignoresCancellation {
            events.append("decode cancelled")
            throw CancellationError()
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

    func waitUntilDownloading() async {
        while downloadGate == nil { await Task.yield() }
    }

    func finishDecode() {
        decodeGate?.resume()
        decodeGate = nil
    }

    func finishDownload() {
        downloadGate?.resume()
        downloadGate = nil
    }

    private func cancelDecode() {
        decodeCancelRequested = true
        finishDecode()
    }
}
