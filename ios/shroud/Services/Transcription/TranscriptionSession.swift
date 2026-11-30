import Foundation

/// App-wide owner of the active engine and the currently loaded model.
///
/// Swap the engine in tests (or later, in Settings) without ConversationView knowing.
///
/// Human: Actor methods are re-entrant across `await`, so without the bookkeeping below two
/// callers (the prefetch at record start and the transcription at send) would each start their
/// own multi-hundred-megabyte download, and two notes could decode at once on one Whisper
/// instance. `prepare` is single-flight per model; transcriptions run one at a time, in order.
actor TranscriptionSession {
    static let shared = TranscriptionSession()

    /// UserDefaults key the selected model is read from. The debug test engine passes its own, so
    /// choosing a model there never changes the one real notes use.
    private let modelDefaultsKey: String
    private var engine: any TranscriptionEngine
    private var loaded: TranscriptionModelID?
    /// The download/load in flight; later callers for the same model wait on it.
    private var preparing: (model: TranscriptionModelID, task: Task<Void, Error>)?
    /// Completes when the most recently queued transcription has finished.
    private var queueTail: Task<Void, Never>?

#if DEBUG
    /// Which side of the model slot this session is, and the slot it takes turns in. The debug test
    /// engine's session is `.test`; everything else is `.normal`. Tests pass a slot of their own.
    private let slotOwner: SlotOwner
    private let slot: TranscriptionModelSlot

    init(
        engine: any TranscriptionEngine = WhisperKitEngine(),
        modelKey: String = "transcription.model",
        slotOwner: SlotOwner = .normal,
        slot: TranscriptionModelSlot = .shared
    ) {
        self.engine = engine
        self.modelDefaultsKey = modelKey
        self.slotOwner = slotOwner
        self.slot = slot
    }
#else
    init(engine: any TranscriptionEngine = WhisperKitEngine(), modelKey: String = "transcription.model") {
        self.engine = engine
        self.modelDefaultsKey = modelKey
    }
#endif

    /// Replace the backend. The next `prepare` loads its model. Used by tests and, later, Settings.
    func use(_ engine: any TranscriptionEngine) {
        preparing?.task.cancel()
        preparing = nil
        self.engine = engine
        loaded = nil
    }

    /// With the standard key only a Whisper model counts: a stored Qwen3 id (or junk) falls back to
    /// `.default`, so real notes never run on the test engine's model. A custom key returns any
    /// valid id.
    var selectedModel: TranscriptionModelID {
        if let raw = UserDefaults.standard.string(forKey: modelDefaultsKey),
           let model = TranscriptionModelID(rawValue: raw),
           modelDefaultsKey != Self.standardModelKey || model.family == .whisper
        {
            return model
        }
        return .default
    }

    private static let standardModelKey = "transcription.model"

    /// Asks the engine to free its model and forgets that it was loaded, so the next transcription
    /// prepares (and loads) again.
    func unload() async {
        preparing?.task.cancel()
        preparing = nil
        loaded = nil
        await engine.unload()
    }

    func selectModel(_ model: TranscriptionModelID) {
        UserDefaults.standard.set(model.rawValue, forKey: modelDefaultsKey)
    }

    /// "This model was downloaded before" marker, per engine, so a test double can never mark
    /// the real Whisper model as installed (that made guarded tests download it mid-run).
    private var readyKey: String { "transcription.\(engine.id).ready" }

    var isPrepared: Bool {
        loaded != nil || UserDefaults.standard.string(forKey: readyKey) == selectedModel.rawValue
    }

    func prepare(
        model: TranscriptionModelID? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await inSlot { try await self.prepareUnslotted(model: model, progress: progress) }
    }

    /// `prepare` without the slot. `transcribe` calls this from inside its own slot turn: the slot
    /// is not re-entrant, so going through the public `prepare` there would wait on itself.
    private func prepareUnslotted(
        model: TranscriptionModelID?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let target = model ?? selectedModel
        if loaded == target { return }
        if let preparing, preparing.model == target {
            try await preparing.task.value
            return
        }
        let engine = self.engine
        let task = Task { try await engine.prepare(model: target, progress: progress) }
        preparing = (target, task)
        do {
            try await task.value
        } catch {
            if preparing?.model == target { preparing = nil }
            throw error
        }
        if preparing?.model == target { preparing = nil }
        // `use(_:)` may have swapped the backend while we were downloading.
        guard self.engine.id == engine.id else { return }
        loaded = target
        UserDefaults.standard.set(target.rawValue, forKey: readyKey)
    }

    func transcribe(fileURL: URL, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        try await inSlot {
            try await self.prepareUnslotted(model: nil, progress: nil)
            let engine = await self.currentEngine()
            return try await self.oneAtATime {
                try await engine.transcribe(fileURL: fileURL, request: request)
            }
        }
    }

    func transcribe(
        samples: [Float],
        sampleRate: Double,
        request: TranscriptionRequest
    ) async throws -> TranscriptionOutput {
        try await inSlot {
            try await self.prepareUnslotted(model: nil, progress: nil)
            let engine = await self.currentEngine()
            return try await self.oneAtATime {
                try await engine.transcribe(samples: samples, sampleRate: sampleRate, request: request)
            }
        }
    }

    func detectLanguage(fileURL: URL) async -> String? {
        try? await transcribe(fileURL: fileURL, request: .detectLanguage()).language
    }

    /// The engine as of now. The slot bodies are not actor-isolated closures, so they read it here.
    private func currentEngine() -> any TranscriptionEngine { engine }

    /// Runs `body` as this session's turn in the model slot (debug builds), so this session never
    /// loads or decodes while the other owner holds a model. Release builds have no slot and just
    /// run `body`, which is exactly what the normal path did before.
    ///
    /// Human: the app-wide session registers `unload()` as the `.normal` evictor the first time it
    /// takes a turn. The slot only calls an evictor between turns, while no `.normal` body runs, so
    /// it never cuts a normal decode short, and it cannot deadlock: this actor is idle then (the
    /// caller waits inside the slot, not in an actor method) and `unload()` touches no queue.
    /// Agent: CALLS slot.registerIfAbsent(.normal, unload) once (the slot is an actor, so
    /// first-come registration is race-free); CALLS slot.run(slotOwner, body). Not re-entrant.
    private func inSlot<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
#if DEBUG
        if self === Self.shared {
            await slot.registerIfAbsent(.normal) { await Self.shared.unload() }
        }
        return try await slot.run(slotOwner, body)
#else
        return try await body()
#endif
    }

    /// Runs `work` after every transcription queued before it. Whisper keeps the whole model in
    /// memory and one instance must not decode two notes at once.
    private func oneAtATime<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let previous = queueTail
        let job = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await work()
        }
        queueTail = Task { _ = try? await job.value }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }
}
