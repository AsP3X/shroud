import Foundation

/// App-wide owner of the active engine and the currently loaded model.
///
/// Swap the engine in tests (or later, in Settings) without ConversationView knowing.
///
/// Human: Actor methods are re-entrant across `await`, so without the bookkeeping below two
/// callers (the prefetch at record start and the transcription at send) would each start their
/// own download of the 1 GB model, and two notes could decode at once on one engine instance.
/// `prepare` is single-flight per model; transcriptions run one at a time, in order.
actor TranscriptionSession {
    /// The app's session: Qwen3-ASR (`SherpaQwenEngine`, id `sherpa-qwen3`) on the app's model
    /// store, downloading the model the first time a note is transcribed.
    static let shared = TranscriptionSession(engine: makeAppEngine(), modelKey: TranscriptionSession.appModelKey)

    /// The app session's engine: id `sherpa-qwen3`, downloading a missing model on first use, and
    /// refusing to load again on its own after a load ended the app (`QwenLoadGuard`).
    nonisolated static func makeAppEngine() -> SherpaQwenEngine {
        SherpaQwenEngine(store: QwenModelStore.shared, downloadsMissingModel: true, loadGuard: QwenLoadGuard())
    }

    /// The app session's model key. Nothing writes it yet; with no valid Qwen3 id stored the
    /// session uses `TranscriptionModelID.default`. A new key on purpose: installs from the Whisper
    /// era keep `base`/`small`/`medium` under `legacyWhisperModelKey`, which is no longer read (and
    /// not deleted).
    nonisolated static let appModelKey = "transcription.qwen.model"
    /// Where Whisper-era builds kept their model choice. Read by nothing; kept for the record.
    nonisolated static let legacyWhisperModelKey = "transcription.model"

    /// UserDefaults key the selected model is read from. The debug test engine passes its own, so
    /// choosing a model there never changes the one real notes use.
    private let modelDefaultsKey: String
    /// Where the selected model and the ready marker live. `.standard` for the app; the debug test
    /// coordinator's tests pass a suite of their own so they can see every key a run wrote.
    private let defaults: UserDefaults
    private var engine: any TranscriptionEngine
    private var loaded: TranscriptionModelID?
    /// The download/load in flight; later callers for the same model wait on it.
    private var preparing: (model: TranscriptionModelID, task: Task<Void, Error>)?
    /// The download-only fetch in flight (`download`); later callers for the same model wait on it.
    private var downloading: (model: TranscriptionModelID, task: Task<Void, Error>)?
    /// Completes when the most recently queued transcription has finished.
    private var queueTail: Task<Void, Never>?

#if DEBUG
    /// Which side of the model slot this session is, and the slot it takes turns in. The debug test
    /// engine's session is `.test`; everything else is `.normal`. Tests pass a slot of their own.
    private let slotOwner: SlotOwner
    private let slot: TranscriptionModelSlot

    init(
        engine: any TranscriptionEngine,
        modelKey: String = TranscriptionSession.appModelKey,
        defaults: UserDefaults = .standard,
        slotOwner: SlotOwner = .normal,
        slot: TranscriptionModelSlot = .shared
    ) {
        self.engine = engine
        self.modelDefaultsKey = modelKey
        self.defaults = defaults
        self.slotOwner = slotOwner
        self.slot = slot
    }
#else
    init(
        engine: any TranscriptionEngine,
        modelKey: String = TranscriptionSession.appModelKey,
        defaults: UserDefaults = .standard
    ) {
        self.engine = engine
        self.modelDefaultsKey = modelKey
        self.defaults = defaults
    }
#endif

    /// Replace the backend. The next `prepare` loads its model. Used by tests and, later, Settings.
    func use(_ engine: any TranscriptionEngine) {
        preparing?.task.cancel()
        preparing = nil
        self.engine = engine
        loaded = nil
    }

    /// With the app's key only a Qwen3 id counts: anything else stored there (a Whisper id, junk)
    /// or nothing falls back to `.default`, so voice notes can only run on a Qwen3-ASR model, the
    /// one engine the app session has. A custom key (the debug test sessions) returns any valid id,
    /// Whisper included, else `.default`.
    var selectedModel: TranscriptionModelID {
        if let raw = defaults.string(forKey: modelDefaultsKey),
           let model = TranscriptionModelID(rawValue: raw),
           modelDefaultsKey != Self.appModelKey || model.family == .qwen3
        {
            return model
        }
        return .default
    }

    /// Asks the engine to free its model and forgets that it was loaded, so the next transcription
    /// prepares (and loads) again. Cancels a prepare in flight; the slot's evictor and model
    /// switches use it. For memory relief use `releaseMemory`, which cancels nothing.
    func unload() async {
        preparing?.task.cancel()
        preparing = nil
        loaded = nil
        await engine.unload()
    }

    // Human: The app's answer to a memory warning, the app locking and the app going to the
    // background (`TranscriptionMemoryRelief`). The loaded model (1.5–1.9 GB for Qwen3-ASR 0.6B) is
    // freed, but never under a running transcription: the unload is queued behind every
    // transcription already queued (`oneAtATime`), and the engine's own gate orders it after a load
    // or decode in flight. Unlike `unload` it cancels no prepare, so a download or a note being
    // transcribed carries on; the model a prepare in flight loads is freed once it is done, and the
    // engine loads it again for the next note (`SherpaQwenEngine.transcribe` reloads after `unload`).
    // Agent: QUEUES engine.unload behind queueTail; SETS loaded = nil afterwards; touches no slot.
    func releaseMemory() async {
        let engine = self.engine
        _ = try? await oneAtATime { await engine.unload() }
        loaded = nil
    }

    func selectModel(_ model: TranscriptionModelID) {
        defaults.set(model.rawValue, forKey: modelDefaultsKey)
    }

    /// "This model was downloaded before" marker, per engine, so a test double (or the debug test
    /// engine, `sherpa-qwen3-test`) can never mark the app's model as installed (that made guarded
    /// tests download it mid-run).
    private var readyKey: String { Self.readyKey(engineID: engine.id) }

    /// The ready-marker key of the engine with `engineID`; its value is the model it last prepared.
    nonisolated static func readyKey(engineID: String) -> String { "transcription.\(engineID).ready" }

    var isPrepared: Bool {
        loaded != nil || defaults.string(forKey: readyKey) == selectedModel.rawValue
    }

    // Human: Puts the model's files on the phone without loading it: the record-start prefetch and
    // the first step of a voice-note transcription (which shows its progress). Single-flight per
    // model, like `prepare`, and outside the slot, since nothing is loaded. A completed download
    // writes the ready marker, so `isPrepared` (the gate of the automatic transcript on send) is
    // true once the files are installed; `loaded` stays as it was, so the next transcription still
    // prepares (loads). Nothing on lock or background cancels it: the files are public and
    // refetching 756 MB is costly.
    // Agent: CALLS engine.download in an unstructured task; WRITES readyKey on success; never
    // touches `loaded` or the slot.
    func download(
        model: TranscriptionModelID? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let target = model ?? selectedModel
        if let downloading, downloading.model == target {
            try await downloading.task.value
            return
        }
        let engine = self.engine
        let task = Task { try await engine.download(model: target, progress: progress) }
        downloading = (target, task)
        defer { if downloading?.model == target { downloading = nil } }
        try await task.value
        // `use(_:)` may have swapped the backend while we were downloading.
        guard self.engine.id == engine.id else { return }
        defaults.set(target.rawValue, forKey: readyKey)
    }

    func prepare(
        model: TranscriptionModelID? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await inSlot { session in try await session.prepareUnslotted(model: model, progress: progress) }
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
        defaults.set(target.rawValue, forKey: readyKey)
    }

    func transcribe(fileURL: URL, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        if request.userAsked { await engine.allowLoadRetry() }
        return try await inSlot { session in
            try await session.prepareUnslotted(model: nil, progress: nil)
            let engine = session.engine
            return try await session.oneAtATime {
                try await engine.transcribe(fileURL: fileURL, request: request)
            }
        }
    }

    func transcribe(
        samples: [Float],
        sampleRate: Double,
        request: TranscriptionRequest
    ) async throws -> TranscriptionOutput {
        if request.userAsked { await engine.allowLoadRetry() }
        return try await inSlot { session in
            try await session.prepareUnslotted(model: nil, progress: nil)
            let engine = session.engine
            return try await session.oneAtATime {
                try await engine.transcribe(samples: samples, sampleRate: sampleRate, request: request)
            }
        }
    }

    func detectLanguage(fileURL: URL) async -> String? {
        try? await transcribe(fileURL: fileURL, request: .detectLanguage()).language
    }

    /// Runs `body` as this session's turn in the model slot (debug builds), so this session never
    /// loads or decodes while the other owner holds a model. Release builds have no slot and just
    /// run `body`, which is exactly what the normal path did before.
    ///
    /// `body` takes the session as an `isolated` parameter, so it runs on this actor in both builds,
    /// as the code before the slot did, whatever the `NonisolatedNonsendingByDefault` setting. In
    /// Debug a task that is already cancelled when it reaches the slot throws `CancellationError`
    /// without running `body`: at once when the slot is free, otherwise when its turn comes
    /// (`TranscriptionModelSlot.run`). Release has no such check and runs `body` as before.
    ///
    /// Human: the app-wide session registers `unload()` as the `.normal` evictor the first time it
    /// takes a turn. The slot only calls an evictor between turns, while no `.normal` body runs, so
    /// it never cuts a normal decode short, and it cannot deadlock: this actor is idle then (the
    /// caller waits inside the slot, not in an actor method) and `unload()` touches no queue.
    /// Agent: CALLS slot.registerIfAbsent(.normal, unload) once (the slot is an actor, so
    /// first-come registration is race-free); CALLS slot.run(slotOwner, body). Not re-entrant.
    private func inSlot<T: Sendable>(
        _ body: @Sendable (isolated TranscriptionSession) async throws -> T
    ) async throws -> T {
#if DEBUG
        if self === Self.shared {
            await slot.registerIfAbsent(.normal) { await Self.shared.unload() }
        }
        return try await slot.run(slotOwner) { try await body(self) }
#else
        return try await body(self)
#endif
    }

    /// Runs `work` after every transcription queued before it. An engine keeps the whole model in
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
