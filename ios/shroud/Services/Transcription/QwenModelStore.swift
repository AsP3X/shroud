import Foundation

/// Where the Qwen3-ASR models live on the phone, and how they get there: the app's voice-note model
/// (0.6B) and the debug Developer screen's test model (1.7B).
///
/// Human: One folder per model (`<dir>/<model raw value>/<catalogue path>`) plus the shared Silero VAD
/// (`<dir>/vad/silero_vad.onnx`). Every file is fetched by `PinnedModelDownloader`, so a file in place
/// has already matched its pinned hash. `isInstalled` only compares sizes (hashing 2 GB on every
/// check would be slow). The folder is excluded from backup, like WhisperKit's, and survives Log Out.
/// Installs run one at a time: the app's engine and the Developer screen can both ask for one, and
/// two fetches of the same file (the VAD is shared) would write the same `.part`.
/// Agent: READS/WRITES `directory`; HTTP via downloader to `baseURL/<repo>/resolve/<revision>/<path>`;
/// WRITES isExcludedFromBackup on the directory; deleteModel REMOVES one model's folder; deleteAll
/// REMOVES every child of `directory`.
actor QwenModelStore {
    static let defaultBaseURL = URL(string: "https://huggingface.co")!

    private let directory: URL
    private let downloader: PinnedModelDownloader
    private let baseURL: URL
    private let models: [QwenModelSpec]
    private let vad: QwenModelSpec
    /// True while an `install` runs; later ones wait in `installWaiters`, first come first served.
    private var installing = false
    private var installWaiters: [CheckedContinuation<Void, Never>] = []

    /// `Application Support/qwen3-asr`, the store's default home.
    nonisolated static func defaultDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("qwen3-asr", isDirectory: true)
    }

    /// `models` and `vad` are injectable so tests can use tiny fabricated files.
    init(
        directory: URL = QwenModelStore.defaultDirectory(),
        downloader: PinnedModelDownloader,
        baseURL: URL = QwenModelStore.defaultBaseURL,
        models: [QwenModelSpec] = QwenModelCatalog.models,
        vad: QwenModelSpec = QwenModelCatalog.vad
    ) {
        self.directory = directory
        self.downloader = downloader
        self.baseURL = baseURL
        self.models = models
        self.vad = vad
        Self.prepareDirectory(directory)
    }

    /// Where a model's files live.
    func directory(for id: TranscriptionModelID) -> URL {
        directory.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// The shared voice-activity model.
    func vadFile() -> URL {
        // The VAD spec has exactly one file; its path is the file's name under `vad/`.
        directory.appendingPathComponent("vad", isDirectory: true)
            .appendingPathComponent(vad.files.first?.path ?? "silero_vad.onnx")
    }

    /// True when every file of the model and the VAD exist with the pinned size.
    func isInstalled(_ id: TranscriptionModelID) -> Bool {
        guard let spec = models.first(where: { $0.id == id }) else { return false }
        guard let items = try? plan(for: spec) else { return false }
        return items.allSatisfy { Self.hasSize($0.target, $0.file.sizeBytes) }
    }

    /// Downloads whatever is missing, verified file by file. Safe to call again after a failure or
    /// cancellation: complete files are skipped, a leftover `.part` is deleted and fetched again.
    /// `progress` is the fraction of all bytes (model plus VAD), 0...1. Waits for an install already
    /// running (a caller cancelled while waiting throws once its turn comes, without fetching).
    func install(
        _ id: TranscriptionModelID,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let spec = models.first(where: { $0.id == id }) else {
            throw TranscriptionEngineError.modelUnavailable
        }
        await acquireInstall()
        defer { releaseInstall() }
        try Task.checkCancellation()
        Self.prepareDirectory(directory)
        let items = try plan(for: spec)
        let total = items.reduce(Int64(0)) { $0 + $1.file.sizeBytes }
        let counter = ByteCounter(total: total, report: progress)
        for item in items {
            if Self.hasSize(item.target, item.file.sizeBytes) {
                counter.add(item.file.sizeBytes)
                continue
            }
            try Task.checkCancellation()
            try await downloader.fetch(item.url, to: item.target, file: item.file) { counter.add($0) }
        }
        progress?(1)
    }

    /// Removes one model's folder. The VAD and the other model stay.
    func deleteModel(_ id: TranscriptionModelID) {
        try? FileManager.default.removeItem(at: directory(for: id))
    }

    /// Removes every downloaded file, models and VAD.
    func deleteAll() {
        let files = FileManager.default
        let children = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for child in children { try? files.removeItem(at: child) }
    }

    // MARK: - One install at a time

    private func acquireInstall() async {
        guard installing else {
            installing = true
            return
        }
        await withCheckedContinuation { installWaiters.append($0) }
    }

    /// Hands the turn straight to the next waiter, so no newcomer slips in between.
    private func releaseInstall() {
        if installWaiters.isEmpty {
            installing = false
        } else {
            installWaiters.removeFirst().resume()
        }
    }

    // MARK: - Paths

    private struct Item {
        let file: PinnedFile
        let target: URL
        let url: URL
    }

    /// A catalogue path under `base`, or nil when it is empty, absolute or climbs out with `..`.
    nonisolated static func resolve(_ path: String, under base: URL) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }) else { return nil }
        return base.appendingPathComponent(path)
    }

    /// Model files then VAD files, each with its target and download URL.
    /// Throws `invalidPath` before anything is fetched.
    private func plan(for spec: QwenModelSpec) throws -> [Item] {
        guard let id = spec.id else { return [] }
        var items = try makeItems(of: spec, base: directory(for: id))
        items += try makeItems(of: vad, base: directory.appendingPathComponent("vad", isDirectory: true))
        return items
    }

    private func makeItems(of spec: QwenModelSpec, base: URL) throws -> [Item] {
        try spec.files.map { file in
            guard let target = Self.resolve(file.path, under: base) else {
                throw PinnedDownloadError.invalidPath(file.path)
            }
            let url = baseURL
                .appendingPathComponent(spec.repo)
                .appendingPathComponent("resolve")
                .appendingPathComponent(spec.revision)
                .appendingPathComponent(file.path)
            return Item(file: file, target: target, url: url)
        }
    }

    private static func hasSize(_ url: URL, _ size: Int64) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value == size
    }

    /// Creates the folder and keeps it out of backups (`WhisperKitEngine.modelStorage` does the same).
    private static func prepareDirectory(_ url: URL) {
        var folder = url
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }
}

/// Adds up bytes from the downloader's callback and reports the overall fraction.
/// `nonisolated`: the store actor creates it and the downloader calls it from its own context; the
/// app's default main-actor isolation would make every call hop to (or wrongly assume) the main
/// actor. `@unchecked Sendable` holds because `done` is read and written only under `lock`.
nonisolated private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var done: Int64 = 0
    private let total: Int64
    private let report: (@Sendable (Double) -> Void)?

    init(total: Int64, report: (@Sendable (Double) -> Void)?) {
        self.total = total
        self.report = report
    }

    func add(_ bytes: Int64) {
        lock.lock()
        done += bytes
        let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 1
        lock.unlock()
        report?(fraction)
    }
}

extension QwenModelStore {
    /// The app's one store: the voice-note engine, and in debug builds the test coordinator's
    /// engine, the Developer screen and the load test, all see the same files through it. Tests
    /// build their own stores.
    static let shared = QwenModelStore(
        downloader: PinnedModelDownloader(session: URLSession(configuration: .default))
    )
}
