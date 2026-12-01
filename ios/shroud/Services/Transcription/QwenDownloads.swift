#if DEBUG
import Foundation

/// Where Settings › Developer's Qwen download stands. At most one model downloads at a time.
///
/// - `downloading`: the model being fetched, or nil.
/// - `fraction`: 0…1 of that download.
/// - `failedModel`: the model whose last download failed or was cancelled, until the next start.
/// - `failure`: a one-line sentence for `failedModel`; never a path, URL or error description.
/// - `busyHintFor`: the model tapped while `downloading` was running; its row says so until that
///   download ends.
struct QwenDownloadState: Equatable {
    var downloading: TranscriptionModelID?
    var fraction: Double = 0
    var failedModel: TranscriptionModelID?
    var failure: String?
    var busyHintFor: TranscriptionModelID?
}

/// Debug-only: runs the Developer screen's Qwen3-ASR download in the app, so it keeps going when
/// the screen is left and cannot be started twice. The screen only reads `state` and calls
/// `start`, `cancel` and `deleteTestModels`.
///
/// It is handed the store's `install`, `isInstalled` and a delete of the test-only model's files
/// (`QwenModelStore.deleteModel(.qwen3_1_7b)`) and the test coordinator's
/// selection as closures, so it knows nothing of files. A finished download selects its model only
/// when the files are there and the selection is still the one it was when the download started. A
/// failed or cancelled download leaves its sentence in `state` until the next `start`.
// Human: Every write a download makes goes through `write`/`progress`, which check the run's token,
// so a late progress tick or a run that ended cannot overwrite a newer state. The class is
// `@MainActor`, so each check and write after an `await` is atomic. The delete never meets a
// running install: it cancels the download and waits for its task to end first, and `start` does
// nothing while a delete runs.
// A download is a plain URLSession data task that does not survive the phone locking, so while one
// runs the screen is kept awake (`ScreenAwake`, shared with the app's own model download); the hold
// ends however the download ends (success, failure, cancel or delete), from the download task
// itself. No background session: the owner keeps Shroud open, as the Developer screen asks.
// Agent: CALLS install/isInstalled/deleteTestFiles (the Qwen store only, never WhisperKit files, never
// the app's 0.6B or the VAD) and select (the test coordinator); WRITES `state` and `diskVersion`;
// CALLS screenAwake.begin/end once per download; no logging, no files of its own.
@MainActor
@Observable
final class QwenDownloads {
    static let cancelled = "Download cancelled."
    static let noSpace = "Not enough free space for this model."
    static let failed = "The download failed. Try again."
    static let damaged = "The downloaded file was damaged. Try again."
    static let interrupted = "The download was interrupted. Try again."

    /// The app's holder, wired to `QwenModelStore.shared` and `TestTranscription.shared`.
    static let shared = QwenDownloads(
        install: { model, progress in try await QwenModelStore.shared.install(model, progress: progress) },
        isInstalled: { await QwenModelStore.shared.isInstalled($0) },
        deleteTestFiles: { await QwenModelStore.shared.deleteModel(QwenDownloads.testOnlyModel) },
        selection: { TestTranscription.shared.selectedModel },
        select: { TestTranscription.shared.select($0) }
    )

    /// The download as it stands now.
    private(set) var state = QwenDownloadState()
    /// Bumped after a delete, so the screen reads the disk again even when `state` did not change.
    private(set) var diskVersion = 0

    @ObservationIgnored private let install: (TranscriptionModelID, @escaping @Sendable (Double) -> Void) async throws -> Void
    @ObservationIgnored private let isInstalled: (TranscriptionModelID) async -> Bool
    @ObservationIgnored private let deleteTestFiles: () async -> Void
    @ObservationIgnored private let selection: () -> TranscriptionModelID?
    @ObservationIgnored private let select: (TranscriptionModelID?) -> Void
    @ObservationIgnored private let screenAwake: ScreenAwake

    /// The running download and the token its writes are checked against.
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runToken: UUID?
    /// The running delete, if any; `start` waits it out by doing nothing.
    @ObservationIgnored private var deletion: Task<Void, Never>?

    /// - Parameters:
    ///   - install: Downloads and verifies the model; reports 0…1 from any thread.
    ///   - isInstalled: Whether the model's files are on disk right now.
    ///   - deleteTestFiles: Removes the test-only model's files (the 1.7B), nothing else.
    ///   - selection: The test model chosen right now, or nil for Off.
    ///   - select: Chooses the test model (nil is Off).
    ///   - screenAwake: Keeps the screen awake while a download runs; tests pass one over a fake.
    init(
        install: @escaping (TranscriptionModelID, @escaping @Sendable (Double) -> Void) async throws -> Void,
        isInstalled: @escaping (TranscriptionModelID) async -> Bool,
        deleteTestFiles: @escaping () async -> Void,
        selection: @escaping () -> TranscriptionModelID?,
        select: @escaping (TranscriptionModelID?) -> Void,
        screenAwake: ScreenAwake = .shared
    ) {
        self.install = install
        self.isInstalled = isInstalled
        self.deleteTestFiles = deleteTestFiles
        self.selection = selection
        self.select = select
        self.screenAwake = screenAwake
    }

    /// The one Qwen3-ASR model that exists only for testing. "Delete downloaded test models"
    /// removes its files; the 0.6B is the app's own voice-note model and stays.
    static let testOnlyModel: TranscriptionModelID = .qwen3_1_7b

    // MARK: Entry points

    /// Starts fetching `model` and selects it once it is complete and verified, unless the choice
    /// changed meanwhile, keeping the screen awake until it ends. While a download runs this starts
    /// nothing and marks `model` in `busyHintFor`; while a delete runs it does nothing.
    func start(_ model: TranscriptionModelID) {
        guard deletion == nil else { return }
        if task != nil {
            state.busyHintFor = model
            return
        }
        let chosenAtStart = selection()
        let token = UUID()
        runToken = token
        state = QwenDownloadState(downloading: model)
        let screenAwake = screenAwake
        screenAwake.begin()
        task = Task { [weak self] in
            await self?.run(model, chosenAtStart: chosenAtStart, token: token)
            // Every way the run ends comes here, with or without the holder (the body always runs,
            // even for a task cancelled before it started).
            screenAwake.end()
        }
    }

    /// Stops the running download. The store keeps the files that were complete; the next try
    /// fetches the rest.
    func cancel() {
        task?.cancel()
    }

    /// Selects Off, stops any download and waits for it to end, selects Off again (after any late
    /// selection), then deletes the test-only model's files (`testOnlyModel`); the app's 0.6B, the
    /// VAD and Whisper stay. Leaves `state` clean and bumps `diskVersion`. Runs on its own task, so
    /// leaving the screen does not cut it short; a second call while one runs returns the running one.
    @discardableResult
    func deleteTestModels() -> Task<Void, Never> {
        if let deletion { return deletion }
        // Off first, so no test run starts on files that are about to go.
        select(nil)
        let running = task
        running?.cancel()
        let deleting = Task { [self] in
            await running?.value
            select(nil)
            await deleteTestFiles()
            state = QwenDownloadState()
            diskVersion &+= 1
            deletion = nil
        }
        deletion = deleting
        return deleting
    }

    /// Returns once no download or delete is running. For tests.
    func waitUntilIdle() async {
        while let next = task ?? deletion {
            await next.value
        }
    }

    // MARK: Running

    // Human: Progress arrives on the downloader's thread for every chunk; `ProgressGate` lets
    // through only a change of a tenth of a percent, so the main actor sees about a thousand
    // updates per download rather than one per chunk.
    // Agent: CALLS install, isInstalled, selection, select; WRITES state via write()/progress().
    private func run(_ model: TranscriptionModelID, chosenAtStart: TranscriptionModelID?, token: UUID) async {
        defer { finish(token) }
        let gate = ProgressGate()
        do {
            try await install(model) { [weak self] fraction in
                guard let fraction = gate.pass(fraction) else { return }
                Task { @MainActor [weak self] in self?.progress(token, fraction) }
            }
            // A Cancel that landed as the last file finished still counts as a cancel.
            try Task.checkCancellation()
            let installed = await isInstalled(model)
            // Only while this is still the current run, the user has not picked something else
            // since, and the files are there.
            if runToken == token, selection() == chosenAtStart, installed {
                select(model)
            }
            write(token, QwenDownloadState())
        } catch {
            // URLSession reports a cancelled data task as `URLError(.cancelled)`, not as a
            // `CancellationError`, so the task's own flag decides.
            let sentence = Task.isCancelled ? Self.cancelled : Self.failureSentence(for: error)
            write(token, QwenDownloadState(failedModel: model, failure: sentence))
        }
    }

    private func write(_ token: UUID, _ newState: QwenDownloadState) {
        guard runToken == token else { return }
        state = newState
    }

    /// A progress tick: keeps a busy hint a second tap left on another row.
    private func progress(_ token: UUID, _ fraction: Double) {
        guard runToken == token, state.downloading != nil else { return }
        state.fraction = fraction
    }

    private func finish(_ token: UUID) {
        guard runToken == token else { return }
        runToken = nil
        task = nil
    }

    // MARK: Wording

    /// The one-line sentence Settings › Developer shows for a failed download. Chosen from the
    /// error's case, never from its text, so no URL, path or status can reach the screen. The
    /// switch over `PinnedDownloadError` is exhaustive with no `default`, so a new case does not
    /// compile until it has a sentence. A cancellation is not a failure and has `cancelled`.
    static func failureSentence(for error: any Error) -> String {
        if let pinned = error as? PinnedDownloadError {
            switch pinned {
            case .insufficientSpace:
                return noSpace
            case .sizeMismatch, .hashMismatch:
                return damaged
            case .http, .invalidPath:
                return failed
            }
        }
        if error is URLError { return interrupted }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return noSpace }
        if let posix = error as? POSIXError, posix.code == .ENOSPC { return noSpace }
        return failed
    }
}

#endif
