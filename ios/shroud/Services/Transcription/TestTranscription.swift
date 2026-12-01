#if DEBUG
import Foundation
import UIKit

/// Debug-only: runs a second model (Qwen3-ASR, or a second Whisper instance) on a voice note so the
/// owner can compare it with the normal transcript. The results live in `states`, in memory only.
///
/// It is handed only what it needs: a session factory, the two engines, a PCM decoder and a few
/// readers. It has no message store, no way to share or send a transcript and no per-chat language
/// history, so a test result cannot reach any of them. It keeps no file and writes no log;
/// failures reach `states` only as one of a few fixed sentences chosen by `sentence(for:)`. An
/// engine error's own text is shown only for the cases whose text is fixed (`.unavailable`, and the
/// Qwen engine's own `.failed` sentence; `.modelLoadFailed` shows `couldNotLoad`); any other `.failed(_)`
/// text (WhisperKit and CoreML descriptions can carry model file paths) and every other error
/// becomes `genericFailure`.
///
/// The chosen model is kept in `defaults` under `modelKey`; a missing or unknown value is Off (nil).
/// Each engine family gets its own `.test` session in the model slot shared with normal
/// transcription, so the two paths never hold a model at once. The Qwen and Whisper engines are
/// each created at most once and reused; switching family frees the one no longer used.
// Human: Every state a running task writes goes through `write`, which writes only while that task
// is still its message's current run (compared by a per-run token). `cancel`, `clear` and `select`
// remove the run and its state together, so a run parked in a load or decode that ignores
// cancellation cannot bring a state back when it resumes. The class is `@MainActor`, so each check
// and write after an `await` is atomic.
// Agent: WRITES defaults[modelKey] and defaults[languageHintKey] only (sessions write their engine's ready marker); CALLS the
// injected decode, sessions and readers; CALLS slot.run(.test) for every unload outside the
// evictor, never from inside a slot block; holds transcript text in `states` only.
@MainActor
@Observable
final class TestTranscription {
    /// UserDefaults key of the chosen test model, apart from the one real notes use.
    static let modelKey = "transcription.test.model"
    /// UserDefaults key of Settings › Developer's "Tell the model the language" switch (a Bool).
    static let languageHintKey = "transcription.test.languageHint"
    /// The second WhisperKit instance's id, so its ready marker never marks the real model.
    static let whisperTestEngineID = "whisperkit-test"
    /// The test path's own Qwen3-ASR instance's id. Not the app's `sherpa-qwen3`: a test run (with the
    /// 1.7B, say) must never overwrite the ready marker voice notes rely on.
    nonisolated static let qwenTestEngineID = "sherpa-qwen3-test"
    static let noSpeech = "No speech found"
    static let notDownloaded = "This test model is not downloaded."
    static let genericFailure = "The test model could not transcribe this note."
    /// The sentence for `.modelLoadFailed` (installed files the engine could not load); the same
    /// text as Android. Voice notes show their own sentence for it.
    static let couldNotLoad = "The test model could not be loaded on this phone."
    /// How often a run samples the memory footprint for its peak.
    nonisolated static let peakSampleInterval: Duration = .milliseconds(100)

    /// The app's coordinator, wired to the real engines, the shared slot and the memory warning.
    static let shared: TestTranscription = makeShared()

    /// The test model, or nil for Off. Setting it is `select(_:)`.
    var selectedModel: TranscriptionModelID? {
        get { chosen }
        set { select(newValue) }
    }

    /// Settings › Developer's "Tell the model the language" switch, kept in `defaults` under
    /// `languageHintKey`; on when never set. The caller of `run` reads it and, when it is off,
    /// passes no hint at all, not even the pin: off means the model detects the language, full
    /// stop. Changing it keeps runs in progress and finished results; the next run reads it.
    var languageHintEnabled: Bool {
        get { tellsLanguage }
        set {
            tellsLanguage = newValue
            defaults.set(newValue, forKey: Self.languageHintKey)
        }
    }

    /// Per message id: where its test run stands. Memory only.
    private(set) var states: [String: TestTranscriptState] = [:]

    private var chosen: TranscriptionModelID?
    private var tellsLanguage: Bool

    // MARK: Collaborators

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let slot: TranscriptionModelSlot
    @ObservationIgnored private let makeSession: (any TranscriptionEngine) -> TranscriptionSession
    @ObservationIgnored private let qwenEngine: () -> (any TranscriptionEngine)?
    @ObservationIgnored private let whisperTestEngine: () -> any TranscriptionEngine
    @ObservationIgnored private let qwenInstalled: (TranscriptionModelID) async -> Bool
    @ObservationIgnored private let whisperInstalled: (TranscriptionModelID) -> Bool
    @ObservationIgnored private let decode: (Data) async throws -> (samples: [Float], sampleRate: Double)
    @ObservationIgnored private let clean: (String) -> String
    @ObservationIgnored private let pinnedLanguage: () -> String?
    @ObservationIgnored private let memoryFootprint: @Sendable () -> UInt64
    @ObservationIgnored private let clock: @Sendable () -> ContinuousClock.Instant

    // MARK: Bookkeeping

    /// A message's current run: the token its writes are checked against, and its task.
    private struct Run {
        let token: UUID
        let task: Task<Void, Never>
    }

    @ObservationIgnored private var runs: [String: Run] = [:]
    /// Every task this coordinator started that has not ended yet: runs (cancelled ones included,
    /// while they unwind) and unloads. `waitUntilIdle` waits on them.
    @ObservationIgnored private var pending: [UUID: Task<Void, Never>] = [:]
    /// One session per engine family, built on first use.
    @ObservationIgnored private var sessions: [TranscriptionModelFamily: TranscriptionSession] = [:]
    /// Families whose engine provider was already called, so a provider runs at most once.
    @ObservationIgnored private var providersCalled: Set<TranscriptionModelFamily> = []
    /// The model a test session holds in memory as far as this coordinator knows; picks the first
    /// state of a run. Conservative: nil whenever an unload may have freed it.
    @ObservationIgnored private var warmModel: TranscriptionModelID?
    /// How many runs are between the point where they may start loading and the end of their engine
    /// work. A clear of `mayHoldModel` never lands while it is above zero.
    @ObservationIgnored private var engineRuns = 0
    /// Conservative: a test engine MAY hold a model. Set before any call that can load (`prepare`,
    /// `transcribe`); cleared only when an unload completed with no run in flight and no load
    /// started since the unload began (`loadStamp` unchanged). Decides whether lock, a memory
    /// warning and Off free the model; `warmModel` only picks the first state shown.
    @ObservationIgnored private var mayHoldModel = false
    /// Bumped each time `mayHoldModel` is set, so an unload that overlapped a load cannot clear it.
    @ObservationIgnored private var loadStamp = 0
    /// Bumped by every unload, so a load that raced an unload does not mark its model warm.
    @ObservationIgnored private var unloadGeneration = 0
    /// The unload of the previous family after a family switch; a run waits for it before loading.
    @ObservationIgnored private var familyUnload: Task<Void, Never>?
    @ObservationIgnored private var evictorRegistration: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// - Parameters:
    ///   - defaults: Where the chosen test model is kept.
    ///   - slot: The model slot shared with normal transcription.
    ///   - makeSession: Builds the `.test` session for an engine (with `modelKey` and `slot`).
    ///   - qwenEngine: The Qwen3-ASR engine, or nil where it does not exist. Called at most once.
    ///   - whisperTestEngine: The second Whisper instance. Called at most once.
    ///   - qwenInstalled: True when the Qwen model's files are on disk.
    ///   - whisperInstalled: True when the Whisper model was downloaded; checked first so a run
    ///     never starts a download. That guarantee rests on the ready marker alone: the Whisper
    ///     test engine's `prepare` would download if the marker were stale (files gone, marker kept).
    ///   - decode: Mono PCM of the voice note's container, decoded in memory.
    ///   - clean: The cleaning the normal transcript gets.
    ///   - pinnedLanguage: The global language pin, or nil on Automatic. Read for a Whisper test
    ///     model only; a Qwen run gets its language from `run`.
    ///   - memoryFootprint: The process's current memory footprint in bytes.
    ///   - clock: Monotonic time, for the engine's transcribe time (`TimedEngine`).
    init(
        defaults: UserDefaults,
        slot: TranscriptionModelSlot,
        makeSession: @escaping (any TranscriptionEngine) -> TranscriptionSession,
        qwenEngine: @escaping () -> (any TranscriptionEngine)?,
        whisperTestEngine: @escaping () -> any TranscriptionEngine,
        qwenInstalled: @escaping (TranscriptionModelID) async -> Bool,
        whisperInstalled: @escaping (TranscriptionModelID) -> Bool,
        decode: @escaping (Data) async throws -> (samples: [Float], sampleRate: Double),
        clean: @escaping (String) -> String,
        pinnedLanguage: @escaping () -> String?,
        memoryFootprint: @escaping @Sendable () -> UInt64,
        clock: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.defaults = defaults
        self.slot = slot
        self.makeSession = makeSession
        self.qwenEngine = qwenEngine
        self.whisperTestEngine = whisperTestEngine
        self.qwenInstalled = qwenInstalled
        self.whisperInstalled = whisperInstalled
        self.decode = decode
        self.clean = clean
        self.pinnedLanguage = pinnedLanguage
        self.memoryFootprint = memoryFootprint
        self.clock = clock
        chosen = defaults.string(forKey: Self.modelKey).flatMap(TranscriptionModelID.init(rawValue:))
        tellsLanguage = defaults.object(forKey: Self.languageHintKey) as? Bool ?? true
    }

    // MARK: Public entry points

    /// Chooses the test model; nil is Off. A change cancels every run and clears `states`. Off frees
    /// the engines; a switch to the other family frees the engine no longer used.
    func select(_ model: TranscriptionModelID?) {
        guard model != chosen else { return }
        let previous = chosen
        if let model {
            defaults.set(model.rawValue, forKey: Self.modelKey)
        } else {
            defaults.removeObject(forKey: Self.modelKey)
        }
        chosen = model
        clear()
        if model == nil {
            unloadInBackground(nil)
        } else if let previous, let model, previous.family != model.family {
            familyUnload = unloadInBackground([previous.family])
        }
    }

    /// Starts a test run of `audioData` for `messageID`. Ignored with no model selected or while that
    /// message already has a run in progress; a finished run (done or failed) starts again.
    ///
    /// `languageHint` is the ISO 639-1 code a Qwen3-ASR test model is told, or nil to let it detect
    /// the language. The caller works it out (`TestLanguageHint.forRun`, from the pin, the chat's
    /// usual language and the phone's languages), so this coordinator never sees a language
    /// history. A Whisper test model ignores it and gets the global pin only, as before: forcing a
    /// language on Whisper would compare something other than its normal detection.
    func run(messageID: String, audioData: Data, languageHint: String?) {
        guard let model = chosen, runs[messageID] == nil else { return }
        let token = UUID()
        states[messageID] = warmModel == model ? .transcribing : .loadingModel
        let task = track(token) { [weak self] in
            await self?.execute(messageID: messageID, token: token, model: model, audio: audioData, languageHint: languageHint)
        }
        runs[messageID] = Run(token: token, task: task)
    }

    /// Stops `messageID`'s run, if any, and removes its state.
    func cancel(messageID: String) {
        runs.removeValue(forKey: messageID)?.task.cancel()
        states[messageID] = nil
    }

    /// Cancels every run and empties `states`.
    func clear() {
        for run in runs.values { run.task.cancel() }
        runs = [:]
        states = [:]
    }

    /// The app locked: drops every run and result, so no transcript text stays in memory behind the
    /// lock, and frees the model after any decode in progress.
    func onAppLocked() {
        clear()
        unloadInBackground(nil)
    }

    /// Memory pressure: frees the model after any decode in progress; the results stay.
    func onMemoryWarning() {
        unloadInBackground(nil)
    }

    /// The slot's `.test` evictor: frees every test session's model. It already runs inside the
    /// slot, so it must not go through it again; every other unload uses `unloadInBackground`.
    func release() async {
        let stamp = loadStamp
        for session in sessions.values {
            await session.unload()
        }
        markCold(unloadStartedAt: stamp)
    }

    /// Returns once every run (cancelled ones included) and unload this coordinator started has
    /// ended. For tests, which need a run to be over before they look at `states`.
    func waitUntilIdle() async {
        while let next = pending.values.first {
            await next.value
        }
    }

    // MARK: Running

    // Human: The decode time is the engine's own `transcribe`, measured inside the session by
    // `TimedEngine` and handed back through the task-local `DecodeSpan`, so neither the audio decode,
    // the model load (also a reload the session makes after an eviction), nor the wait for the model
    // slot or the session's queue counts. The peak footprint is sampled on a timer for the whole run.
    // Every write re-checks the run's token.
    // Agent: CALLS qwenInstalled/whisperInstalled, decode, session.prepare, session.transcribe;
    // WRITES states via write(); after an error from prepare or transcribe (never from decode)
    // CALLS unloadInBackground after the slot block.
    private func execute(
        messageID: String,
        token: UUID,
        model: TranscriptionModelID,
        audio: Data,
        languageHint: String?
    ) async {
        defer { finish(messageID: messageID, token: token) }
        await registerEvictor()
        let installed: Bool
        switch model.family {
        case .qwen3: installed = await qwenInstalled(model)
        case .whisper: installed = whisperInstalled(model)
        }
        guard installed, let session = session(for: model.family) else {
            write(messageID, token, .failed(Self.notDownloaded))
            return
        }
        let sampler = startPeakSampler()
        defer { sampler.cancel() }
        // True once the run may have loaded something; a decode failure leaves it false.
        var engineTouched = false
        // Ending a counted run also bumps `loadStamp`, so an unload that began before this run
        // ended cannot clear `mayHoldModel` (the run may have loaded after the unload freed it).
        defer {
            if engineTouched {
                engineRuns -= 1
                loadStamp &+= 1
            }
        }
        do {
            let pcm = try await decode(audio)
            try Task.checkCancellation()
            await familyUnload?.value
            // A cancel during the wait above must stop the run before it can load anything, and a
            // run that goes on is counted as in flight in the same step (no await in between).
            try Task.checkCancellation()
            if warmModel != model { write(messageID, token, .loadingModel) }
            let generation = unloadGeneration
            engineTouched = true
            engineRuns += 1
            noteMayLoad()
            try await session.prepare(model: model)
            if unloadGeneration == generation { warmModel = model }
            write(messageID, token, .transcribing)
            // An eviction between `prepare` and here makes `transcribe` reload the model.
            noteMayLoad()
            let span = DecodeSpan()
            // Qwen: the caller's hint. Whisper: the pin only, as the normal path would force it.
            let language = switch model.family {
            case .qwen3: languageHint
            case .whisper: pinnedLanguage()
            }
            let output = try await DecodeSpan.$current.withValue(span) {
                try await session.transcribe(
                    samples: pcm.samples,
                    sampleRate: pcm.sampleRate,
                    request: .voiceNote(language: language)
                )
            }
            sampler.cancel()
            // Every test engine is a `TimedEngine`, so a missing figure cannot happen; it would show
            // as a failure, never as a made-up time.
            guard let elapsed = span.elapsed else {
                write(messageID, token, .failed(Self.genericFailure))
                return
            }
            let decodeSeconds = Self.seconds(elapsed)
            let peak = max(await sampler.value, memoryFootprint())
            let text = clean(output.text)
            guard !text.isEmpty else {
                write(messageID, token, .failed(Self.noSpeech))
                return
            }
            write(messageID, token, .done(TestTranscriptResult(
                modelName: Self.modelName(model),
                text: text,
                language: output.language,
                audioSeconds: pcm.sampleRate > 0 ? Double(pcm.samples.count) / pcm.sampleRate : 0,
                decodeSeconds: decodeSeconds,
                peakMemoryBytes: peak
            )))
        } catch is CancellationError {
            // A cancelled run leaves no state; `cancel`, `clear` or `select` already removed it.
        } catch let error as TranscriptionEngineError {
            write(messageID, token, .failed(Self.sentence(for: error)))
        } catch {
            write(messageID, token, .failed(Self.genericFailure))
            // A load or transcribe that failed this way must not leave a half-loaded model behind.
            // This runs after the run's slot blocks have ended, and waits for any other decode. A
            // failed decode loaded nothing, so it frees nothing (and must not take the slot, which
            // would evict the normal model for no reason).
            if engineTouched { await unloadInBackground([model.family]).value }
        }
    }

    /// Writes `state` for `messageID` only while `token` is still that message's run.
    private func write(_ messageID: String, _ token: UUID, _ state: TestTranscriptState) {
        guard runs[messageID]?.token == token else { return }
        states[messageID] = state
    }

    /// Forgets the run when it ends, unless a newer run for the message has replaced it.
    private func finish(messageID: String, token: UUID) {
        if runs[messageID]?.token == token { runs[messageID] = nil }
    }

    /// The test session for `family`, built around its engine on first use; nil when that engine
    /// does not exist. Each engine provider is called at most once.
    private func session(for family: TranscriptionModelFamily) -> TranscriptionSession? {
        if let existing = sessions[family] { return existing }
        guard providersCalled.insert(family).inserted else { return nil }
        let engine: (any TranscriptionEngine)? = switch family {
        case .qwen3: qwenEngine()
        case .whisper: whisperTestEngine()
        }
        guard let engine else { return nil }
        // Timed at the engine boundary: see `TimedEngine`.
        let session = makeSession(TimedEngine(engine: engine, clock: clock))
        sessions[family] = session
        return session
    }

    /// Registers `release` as the slot's `.test` evictor, once; later runs wait for it to land.
    private func registerEvictor() async {
        if evictorRegistration == nil {
            let slot = slot
            evictorRegistration = Task { [weak self] in
                await slot.register(.test) { [weak self] in await self?.release() }
            }
        }
        await evictorRegistration?.value
    }

    // MARK: Unloading

    /// Frees the test sessions of `families` (nil: all) inside the slot, after any decode in
    /// progress. Runs as its own task, so a cancelled run's unload still happens. Never call it from
    /// inside a slot block: the slot is not re-entrant.
    @discardableResult
    private func unloadInBackground(_ families: [TranscriptionModelFamily]?) -> Task<Void, Never> {
        let targets = families.map { $0.compactMap { sessions[$0] } } ?? Array(sessions.values)
        let slot = slot
        // Human: Taking the slot as `.test` evicts the normal model, so do it only when a test model
        // may be loaded (`mayHoldModel`): it is set before every call that can load and cleared only
        // by an unload that finished with no run in flight and no load or run end since it began
        // (`loadStamp`). When the normal path evicted the test model through `release`, the flag is
        // already clear and nothing is left to free.
        // Agent: READS mayHoldModel; skips the slot-routed unload when it is false.
        let mayHold = mayHoldModel
        let stamp = loadStamp
        return track(UUID()) { [weak self] in
            guard !targets.isEmpty, mayHold else { return }
            _ = try? await slot.run(.test) {
                for session in targets {
                    await session.unload()
                }
            }
            self?.markCold(unloadStartedAt: stamp)
        }
    }

    /// An unload completed. `warmModel` is always forgotten; `mayHoldModel` is cleared only when no
    /// run is in flight and no load started since the unload did, so a clear cannot stick over a
    /// reload.
    private func markCold(unloadStartedAt stamp: Int) {
        warmModel = nil
        unloadGeneration &+= 1
        if engineRuns == 0, loadStamp == stamp { mayHoldModel = false }
    }

    private func noteMayLoad() {
        mayHoldModel = true
        loadStamp &+= 1
    }

    /// Starts `work` as a task that `waitUntilIdle` can wait on.
    private func track(_ id: UUID, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let task = Task { [weak self] in
            await work()
            self?.pending[id] = nil
        }
        pending[id] = task
        return task
    }

    // MARK: Measuring

    /// Samples the footprint every `peakSampleInterval` until cancelled, then returns the highest
    /// value. A per-run peak: unlike Android's process high-water mark it starts afresh each run.
    private func startPeakSampler() -> Task<UInt64, Never> {
        let probe = memoryFootprint
        let interval = Self.peakSampleInterval
        return Task.detached(priority: .utility) {
            var peak = probe()
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                peak = max(peak, probe())
            }
            return peak
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    // MARK: Wording

    /// How a test model is named beside a result: "Qwen3-ASR 0.6B", "Whisper Base".
    static func modelName(_ model: TranscriptionModelID) -> String {
        model.family == .whisper ? "Whisper \(model.displayName)" : model.displayName
    }

    /// The fixed sentence a test run shows for an engine error. The switch is exhaustive on purpose,
    /// with no `default`: a new `TranscriptionEngineError` case does not compile until someone
    /// decides its sentence, so no future raw text can slip into `states`.
    static func sentence(for error: TranscriptionEngineError) -> String {
        switch error {
        case .unavailable:
            // Fixed text in `TranscriptionEngineError`.
            error.errorDescription ?? genericFailure
        case .modelUnavailable:
            // The normal sentence says to check the connection; a test model never downloads on demand.
            notDownloaded
        case .modelLoadFailed:
            // The normal sentence names "the speech model"; the panel says it is the test model.
            couldNotLoad
        case .insufficientSpace:
            // The test engine never downloads, but the sentence is the same if it ever arrives.
            error.errorDescription ?? genericFailure
        case let .failed(text):
            // Only the Qwen engine's own constant is safe; any other text may carry a path or content.
            text == SherpaQwenEngine.failedMessage ? text : genericFailure
        }
    }

    // MARK: App wiring

    /// True when a Whisper model was downloaded: the normal engine (or the test one) last prepared
    /// exactly this model. The coordinator checks it before a run; the Developer screen shows it.
    static func whisperModelIsDownloaded(_ model: TranscriptionModelID) -> Bool {
        [WhisperKitEngine.defaultID, whisperTestEngineID].contains { id in
            UserDefaults.standard.string(forKey: TranscriptionSession.readyKey(engineID: id)) == model.rawValue
        }
    }

    /// The test path's Qwen3-ASR engine: its own instance and id (`qwenTestEngineID`) on the app's
    /// model store, which never downloads inside a run (a missing model is "not downloaded").
    nonisolated static func makeQwenTestEngine() -> SherpaQwenEngine {
        SherpaQwenEngine(id: qwenTestEngineID, store: QwenModelStore.shared, downloadsMissingModel: false)
    }

    // Human: The real collaborators. None of them can reach a message store, sharing or the language
    // history: the closures capture only the model store, the decoder and the language pin. App lock
    // is signalled by `RootView` (the app posts no notification for it); memory warnings arrive here.
    // Agent: CREATES SherpaQwenEngine("sherpa-qwen3-test", QwenModelStore.shared, never downloading)
    // and WhisperKitEngine("whisperkit-test") lazily; READS UserDefaults.standard ready markers;
    // OBSERVES didReceiveMemoryWarningNotification.
    private static func makeShared() -> TestTranscription {
        let slot = TranscriptionModelSlot.shared
        let coordinator = TestTranscription(
            defaults: .standard,
            slot: slot,
            makeSession: { engine in
                TranscriptionSession(engine: engine, modelKey: modelKey, slotOwner: .test, slot: slot)
            },
            qwenEngine: { makeQwenTestEngine() },
            whisperTestEngine: { WhisperKitEngine(id: whisperTestEngineID) },
            qwenInstalled: { await QwenModelStore.shared.isInstalled($0) },
            whisperInstalled: { whisperModelIsDownloaded($0) },
            decode: { data in
                // Decoding a long note takes a moment; keep it off the main actor, as the normal path does.
                try await Task.detached(priority: .userInitiated) {
                    let pcm = try InMemoryAudioDecoder.decode(data)
                    return (samples: pcm.samples, sampleRate: pcm.sampleRate)
                }.value
            },
            clean: { VoiceTranscript.cleaned($0) },
            pinnedLanguage: { TranscriptionLanguage.pinnedLanguage },
            memoryFootprint: { ProcessMemory.footprint() },
            clock: { ContinuousClock.now }
        )
        let warning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak coordinator] _ in
            MainActor.assumeIsolated { coordinator?.onMemoryWarning() }
        }
        coordinator.observers.append(warning)
        return coordinator
    }
}
#endif
