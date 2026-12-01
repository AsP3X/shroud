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

    /// The app session's model key. Nothing writes it yet, and `selectedModel` resolves it to
    /// Qwen3-ASR 0.6B whatever it holds. A new key on purpose: installs from the Whisper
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
    /// Bumped by `cancelTranscriptionsAndFreeModel` (lock, background). A transcription keeps the
    /// value it started under; work under an older value is cancelled before it loads or decodes.
    private(set) var generation = 0
    /// Every `oneAtATime` job not yet finished, by number, with whether lock cancels it (a
    /// transcription) or not (an unload).
    private var jobs: [Int: (cancellable: Bool, cancel: @Sendable () -> Void)] = [:]
    private var nextJobNumber = 0
    /// Transcriptions between entry and return. For tests that must know one has queued.
    private(set) var transcriptionsInFlight = 0
    /// `oneAtATime` jobs queued or running. For tests that must know an unload has queued.
    var pendingJobCount: Int { jobs.count }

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

    /// The app's key always resolves to Qwen3-ASR 0.6B, whatever is stored there (a Whisper id,
    /// the 1.7B, junk) or nothing: voice notes run on that one model, and a stored 1.7B must never
    /// make a Release build download 2.4 GB. The stored value is left alone. A custom key (the
    /// debug test sessions) returns any valid id, Whisper and the 1.7B included, else `.default`.
    var selectedModel: TranscriptionModelID {
        guard modelDefaultsKey != Self.appModelKey else { return .qwen3_0_6b }
        if let raw = defaults.string(forKey: modelDefaultsKey), let model = TranscriptionModelID(rawValue: raw) {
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

    // Human: The app's answer to a memory warning (`TranscriptionMemoryRelief`); lock and
    // background use `cancelTranscriptionsAndFreeModel`. The loaded model (1.5–1.9 GB for Qwen3-ASR
    // 0.6B) is freed, but never under a running transcription: the person asked for it, so it
    // completes. The unload is queued behind every transcription already queued (`oneAtATime`), and
    // the engine's own gate orders it after a load or decode in flight. It cancels nothing. A
    // transcription queued after the unload loads the model again: acceptable, as those notes were
    // asked for, and the next lock or background frees it again.
    // Agent: QUEUES engine.unload behind queueTail; SETS loaded = nil afterwards; touches no slot.
    func releaseMemory() async {
        let engine = self.engine
        _ = try? await oneAtATime(generation: nil) { await engine.unload() }
        loaded = nil
    }

    // Human: The app's answer to the chats locking and the app going to the background
    // (`TranscriptionMemoryRelief`): no decrypted audio or partial transcript should stay in memory
    // behind the lock, no model should load there, and a suspended app should not hold 1.5–1.9 GB.
    // It bumps `generation`, so every transcription that started before stops with
    // `CancellationError` before it loads or decodes; cancels the transcription jobs running or
    // queued and the prepare (load) in flight; then queues the unload behind them. Timing: a decode
    // in flight stops at its next cancellation check, about once per second of audio in the VAD
    // pass and between pieces of up to 20 s; the native call already running (one load, or one
    // piece's decode) cannot be interrupted and finishes first, its stream freed and the VAD reset
    // as always. A model download (`download`) is not cancelled and loads nothing when it ends.
    // Agent: BUMPS generation; CANCELS jobs with cancellable == true and preparing.task; QUEUES
    // engine.unload via oneAtATime(generation: nil); SETS loaded = nil; leaves `downloading` alone.
    func cancelTranscriptionsAndFreeModel() async {
        generation += 1
        for job in jobs.values where job.cancellable { job.cancel() }
        preparing?.task.cancel()
        preparing = nil
        let engine = self.engine
        _ = try? await oneAtATime(generation: nil) { await engine.unload() }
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
        let started = generation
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
        // `use(_:)` may have swapped the backend while we were downloading; a lock meanwhile has
        // queued an unload, so the model must not count as loaded.
        guard self.engine.id == engine.id else { return }
        defaults.set(target.rawValue, forKey: readyKey)
        guard started == generation else { return }
        loaded = target
    }

    func transcribe(
        fileURL: URL,
        request: TranscriptionRequest,
        generation: Int? = nil
    ) async throws -> TranscriptionOutput {
        try await guarded(request, generation: generation) { engine in
            try await engine.transcribe(fileURL: fileURL, request: request)
        }
    }

    func transcribe(
        samples: [Float],
        sampleRate: Double,
        request: TranscriptionRequest,
        generation: Int? = nil
    ) async throws -> TranscriptionOutput {
        try await guarded(request, generation: generation) { engine in
            try await engine.transcribe(samples: samples, sampleRate: sampleRate, request: request)
        }
    }

    // Human: One transcription: prepare (load) inside the slot, then decode in turn. `generation`
    // is the value the caller started under (VoiceTranscriber reads it before its download), else
    // the current one. It is checked on entry, before the load, before the decode starts and again
    // after it returns, so work that a lock or background overtook throws `CancellationError`
    // without loading or decoding, and a decode that was already running hands back no text. A run the person asked for first lets the engine retry a load that ended the app.
    // Agent: CALLS engine.allowLoadRetry when request.userAsked; prepareUnslotted; oneAtATime with
    // the ticket; COUNTS transcriptionsInFlight.
    private func guarded(
        _ request: TranscriptionRequest,
        generation started: Int?,
        _ decode: @escaping @Sendable (any TranscriptionEngine) async throws -> TranscriptionOutput
    ) async throws -> TranscriptionOutput {
        let ticket = started ?? generation
        transcriptionsInFlight += 1
        defer { transcriptionsInFlight -= 1 }
        try ensureCurrent(ticket)
        if request.userAsked { await engine.allowLoadRetry() }
        return try await inSlot { session in
            try session.ensureCurrent(ticket)
            try await session.prepareUnslotted(model: nil, progress: nil)
            try session.ensureCurrent(ticket)
            let engine = session.engine
            let output = try await session.oneAtATime(generation: ticket) { try await decode(engine) }
            // A lock or background that arrived during the decode: the text is dropped here, so
            // it is never stored, shown or shared behind the lock.
            try session.ensureCurrent(ticket)
            return output
        }
    }

    /// Throws `CancellationError` when a lock or background came after `ticket` was taken.
    private func ensureCurrent(_ ticket: Int) throws {
        if ticket != generation { throw CancellationError() }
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

    // Human: Runs `work` after every job queued before it. An engine keeps the whole model in
    // memory and one instance must not decode two notes at once. A transcription passes the
    // generation it started under: its job is kept (`jobs`) so a lock can cancel it, and when its
    // turn comes under a newer generation it throws `CancellationError` without running. An unload
    // passes nil and is never cancelled.
    // Agent: QUEUES behind queueTail; RECORDS the job in `jobs` until it ends; job runs on this actor
    // until `work`.
    private func oneAtATime<T: Sendable>(
        generation ticket: Int?,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let previous = queueTail
        let number = nextJobNumber
        nextJobNumber += 1
        let job = Task {
            await previous?.value
            try Task.checkCancellation()
            if let ticket { try self.ensureCurrent(ticket) }
            return try await work()
        }
        jobs[number] = (ticket != nil, { job.cancel() })
        queueTail = Task {
            _ = try? await job.value
            self.jobs[number] = nil
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }
}
