import CryptoKit
import Foundation
import Testing
@testable import shroud

/// The pinned downloader and the Qwen3 model store, against a `URLProtocol` stub and tiny
/// fabricated files. Nothing here touches the network.
struct QwenModelStoreTests {
    // MARK: - Fixtures

    /// Small stand-ins for the model files, with their real sizes and hashes.
    private struct Fixture {
        let host = "stub-\(UUID().uuidString.lowercased()).test"
        let directory: URL
        let contents: [String: Data]
        let model: QwenModelSpec
        let vad: QwenModelSpec

        var baseURL: URL { URL(string: "https://\(host)")! }

        init() {
            directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("qwen-store-tests", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let a = Data((0 ..< 700_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
            let b = Data("{\"vocab\":1}".utf8)
            let v = Data((0 ..< 50_000).map { UInt8(truncatingIfNeeded: $0 &* 3) })
            contents = ["model/a.bin": a, "model/tokenizer/b.json": b, "vad/v.onnx": v]
            model = QwenModelSpec(
                id: .qwen3_0_6b, repo: "owner/model", revision: String(repeating: "a", count: 40),
                files: [Self.pin("a.bin", a), Self.pin("tokenizer/b.json", b)]
            )
            vad = QwenModelSpec(
                id: nil, repo: "owner/vad", revision: String(repeating: "b", count: 40),
                files: [Self.pin("v.onnx", v)]
            )
        }

        static func pin(_ path: String, _ data: Data) -> PinnedFile {
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return PinnedFile(path: path, sizeBytes: Int64(data.count), sha256: hash)
        }

        /// Serves each fabricated file at its `resolve` URL; `tweak` changes what is served.
        func serve(_ tweak: @escaping @Sendable (String, Data) -> StubResponse = { _, data in .ok(data) }) {
            let all = contents
            StubProtocol.register(host: host) { url in
                let prefix = "/owner/"
                let path = url.path
                guard path.hasPrefix(prefix) else { return .status(404) }
                let parts = path.dropFirst(prefix.count).split(separator: "/", maxSplits: 3).map(String.init)
                guard parts.count == 4, parts[1] == "resolve" else { return .status(404) }
                let key = (parts[0] == "vad" ? "vad/" : "model/") + parts[3]
                guard let data = all[key] else { return .status(404) }
                return tweak(key, data)
            }
        }

        func store(freeSpace: @escaping @Sendable (URL) -> Int64 = { _ in .max }) -> QwenModelStore {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubProtocol.self]
            let downloader = PinnedModelDownloader(session: URLSession(configuration: config), freeSpace: freeSpace)
            return QwenModelStore(
                directory: directory, downloader: downloader, baseURL: baseURL, models: [model], vad: vad
            )
        }

        func cleanup() {
            StubProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func leftovers(in directory: URL) -> [String] {
        let walker = FileManager.default.enumerator(atPath: directory.path)
        return (walker?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".part") }
    }

    // MARK: - Catalogue

    @Test func everyCatalogueFileIsPinned() {
        let hex = Set("0123456789abcdef")
        for spec in QwenModelCatalog.models + [QwenModelCatalog.vad] {
            #expect(spec.revision.count == 40 && spec.revision.allSatisfy(hex.contains))
            #expect(!spec.repo.isEmpty && !spec.files.isEmpty)
            for file in spec.files {
                #expect(file.sizeBytes > 0)
                #expect(file.sha256.count == 64 && file.sha256.allSatisfy(hex.contains), "\(file.path)")
                #expect(QwenModelStore.resolve(file.path, under: URL(fileURLWithPath: "/x")) != nil)
            }
        }
        #expect(QwenModelCatalog.spec(for: .qwen3_0_6b)?.totalBytes == 987_015_347)
        #expect(QwenModelCatalog.spec(for: .qwen3_1_7b)?.totalBytes == 2_404_222_421)
        #expect(QwenModelCatalog.vad.files.map(\.path) == ["silero_vad.onnx"])
        #expect(QwenModelCatalog.vad.totalBytes == 1_807_522)
        #expect(QwenModelCatalog.spec(for: .small) == nil)
    }

    @Test func pathsThatEscapeTheModelFolderAreRejected() {
        let base = URL(fileURLWithPath: "/base")
        #expect(QwenModelStore.resolve("tokenizer/vocab.json", under: base)?.path == "/base/tokenizer/vocab.json")
        for bad in ["/etc/passwd", "../x", "a/../../x", "a/./b", "", "a//b"] {
            #expect(QwenModelStore.resolve(bad, under: base) == nil, "\(bad)")
        }
    }

    // MARK: - Install

    @Test func installPutsEveryFileInPlaceAndReportsInstalled() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store()
        #expect(await !store.isInstalled(.qwen3_0_6b))

        let fractions = FractionLog()
        try await store.install(.qwen3_0_6b) { fractions.add($0) }

        #expect(await store.isInstalled(.qwen3_0_6b))
        let modelDir = await store.directory(for: .qwen3_0_6b)
        #expect(try Data(contentsOf: modelDir.appendingPathComponent("a.bin")) == fixture.contents["model/a.bin"])
        #expect(try Data(contentsOf: modelDir.appendingPathComponent("tokenizer/b.json")) == fixture.contents["model/tokenizer/b.json"])
        #expect(try Data(contentsOf: await store.vadFile()) == fixture.contents["vad/v.onnx"])
        #expect(leftovers(in: fixture.directory).isEmpty)
        let seen = fractions.values
        #expect(seen.last == 1)
        #expect(seen == seen.sorted())
    }

    @Test func aFileWithDifferentBytesFailsAndLeavesNothingInPlace() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        // Same length, different content: size passes, hash must not.
        fixture.serve { key, data in
            guard key == "model/a.bin" else { return .ok(data) }
            var changed = data
            changed[0] ^= 0xFF
            return .ok(changed)
        }
        let store = fixture.store()
        await #expect(throws: PinnedDownloadError.hashMismatch(file: "a.bin")) {
            try await store.install(.qwen3_0_6b)
        }
        #expect(await !store.isInstalled(.qwen3_0_6b))
        let target = await store.directory(for: .qwen3_0_6b).appendingPathComponent("a.bin")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(leftovers(in: fixture.directory).isEmpty)
    }

    @Test func aShortFileFailsVerification() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve { key, data in key == "model/a.bin" ? .ok(data.prefix(data.count - 10)) : .ok(data) }
        let store = fixture.store()
        await #expect(throws: PinnedDownloadError.sizeMismatch(file: "a.bin")) {
            try await store.install(.qwen3_0_6b)
        }
        #expect(await !store.isInstalled(.qwen3_0_6b))
        #expect(leftovers(in: fixture.directory).isEmpty)
    }

    @Test func anOversizeBodyFailsAndLeavesNothingInPlace() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve { key, data in key == "model/a.bin" ? .ok(data + Data(count: 5_000)) : .ok(data) }
        let store = fixture.store()
        await #expect(throws: PinnedDownloadError.sizeMismatch(file: "a.bin")) {
            try await store.install(.qwen3_0_6b)
        }
        #expect(await !store.isInstalled(.qwen3_0_6b))
        let target = await store.directory(for: .qwen3_0_6b).appendingPathComponent("a.bin")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(leftovers(in: fixture.directory).isEmpty)
    }

    @Test func cancellingTheTaskMidDownloadLeavesNoPartAndNoTarget() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve { key, data in key == "model/a.bin" ? .stall(data.prefix(200_000)) : .ok(data) }
        let store = fixture.store()
        let running = Task { try await store.install(.qwen3_0_6b) }
        // Wait until the stalled file has started arriving.
        for _ in 0 ..< 200 where StubProtocol.requestCount(host: fixture.host) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        running.cancel()
        await #expect(throws: (any Error).self) { try await running.value }
        #expect(await !store.isInstalled(.qwen3_0_6b))
        let target = await store.directory(for: .qwen3_0_6b).appendingPathComponent("a.bin")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(leftovers(in: fixture.directory).isEmpty)
    }

    /// An install that starts already cancelled must return, not hang on a continuation nobody resumes.
    @Test(.timeLimit(.minutes(1)))
    func anInstallStartedAlreadyCancelledReturnsWithoutARequest() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store()
        for _ in 0 ..< 250 {
            let run = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await store.install(.qwen3_0_6b)
            }
            await #expect(throws: (any Error).self) { try await run.value }
        }
        #expect(StubProtocol.requestCount(host: fixture.host) == 0)
        #expect(await !store.isInstalled(.qwen3_0_6b))
        let target = await store.directory(for: .qwen3_0_6b).appendingPathComponent("a.bin")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(leftovers(in: fixture.directory).isEmpty)
    }

    @Test func aServerErrorIsReportedWithItsStatus() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve { _, _ in .status(503) }
        await #expect(throws: PinnedDownloadError.http(status: 503)) {
            try await fixture.store().install(.qwen3_0_6b)
        }
    }

    @Test func tooLittleSpaceFailsBeforeAnyRequest() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store(freeSpace: { _ in 10 })
        await #expect(throws: PinnedDownloadError.self) {
            try await store.install(.qwen3_0_6b)
        }
        #expect(StubProtocol.requestCount(host: fixture.host) == 0)
        #expect(PinnedDownloadError.insufficientSpace(needed: 1_000_000).errorDescription?.isEmpty == false)
    }

    @Test func anInterruptedDownloadLeavesNothingInPlaceAndASecondInstallSucceeds() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve { key, data in key == "model/a.bin" ? .cutOff(data.prefix(300_000)) : .ok(data) }
        let store = fixture.store()
        await #expect(throws: (any Error).self) {
            try await store.install(.qwen3_0_6b)
        }
        #expect(await !store.isInstalled(.qwen3_0_6b))
        #expect(leftovers(in: fixture.directory).isEmpty)

        // Plant a stale .part as an earlier crash would, then retry against a healthy server.
        let modelDir = await store.directory(for: .qwen3_0_6b)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: modelDir.appendingPathComponent("a.bin.part"))
        fixture.serve()
        try await store.install(.qwen3_0_6b)
        #expect(await store.isInstalled(.qwen3_0_6b))
        #expect(leftovers(in: fixture.directory).isEmpty)
    }

    @Test func aSecondInstallSkipsFilesAlreadyInPlace() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store()
        try await store.install(.qwen3_0_6b)
        let first = StubProtocol.requestCount(host: fixture.host)
        try await store.install(.qwen3_0_6b)
        #expect(StubProtocol.requestCount(host: fixture.host) == first)
    }

    @Test func downloadURLsFollowTheResolveForm() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        try await fixture.store().install(.qwen3_0_6b)
        let paths = StubProtocol.requestedPaths(host: fixture.host).sorted()
        let rev = String(repeating: "a", count: 40)
        #expect(paths.contains("/owner/model/resolve/\(rev)/tokenizer/b.json"))
        #expect(paths.contains("/owner/vad/resolve/\(String(repeating: "b", count: 40))/v.onnx"))
    }

    @Test func aCataloguePathOutsideTheFolderFailsBeforeAnyRequest() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let evil = QwenModelSpec(
            id: .qwen3_0_6b, repo: "owner/model", revision: String(repeating: "a", count: 40),
            files: [PinnedFile(path: "../escape.bin", sizeBytes: 1, sha256: String(repeating: "0", count: 64))]
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let store = QwenModelStore(
            directory: fixture.directory,
            downloader: PinnedModelDownloader(session: URLSession(configuration: config), freeSpace: { _ in .max }),
            baseURL: fixture.baseURL, models: [evil], vad: fixture.vad
        )
        await #expect(throws: PinnedDownloadError.invalidPath("../escape.bin")) {
            try await store.install(.qwen3_0_6b)
        }
        #expect(StubProtocol.requestCount(host: fixture.host) == 0)
        #expect(await !store.isInstalled(.qwen3_0_6b))
    }

    // MARK: - Delete, backup, tmp

    @Test func deleteAllRemovesModelsAndVad() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store()
        try await store.install(.qwen3_0_6b)
        await store.deleteAll()
        #expect(await !store.isInstalled(.qwen3_0_6b))
        #expect(!FileManager.default.fileExists(atPath: await store.vadFile().path))
        let left = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(left.isEmpty)
    }

    /// The Developer screen's delete: one model's folder goes; the other model and the VAD stay.
    @Test func deleteModelRemovesOnlyThatModel() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        let files = FileManager.default
        let small = await store.directory(for: .qwen3_0_6b).appendingPathComponent("encoder.int8.onnx")
        let large = await store.directory(for: .qwen3_1_7b).appendingPathComponent("tokenizer/vocab.json")
        let vad = await store.vadFile()
        for url in [small, large, vad] {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: url)
        }
        await store.deleteModel(.qwen3_1_7b)
        #expect(!files.fileExists(atPath: await store.directory(for: .qwen3_1_7b).path))
        #expect(files.fileExists(atPath: small.path))
        #expect(files.fileExists(atPath: vad.path))
    }

    /// The app's engine and the Developer screen can install at once; the second waits for the
    /// first and then finds the files in place, so no file is fetched twice into the same `.part`.
    @Test(.timeLimit(.minutes(1)))
    func overlappingInstallsRunOneAfterTheOther() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store()
        async let first: Void = store.install(.qwen3_0_6b)
        async let second: Void = store.install(.qwen3_0_6b)
        _ = try await (first, second)
        #expect(await store.isInstalled(.qwen3_0_6b))
        #expect(StubProtocol.requestCount(host: fixture.host) == 3)
        #expect(leftovers(in: fixture.directory).isEmpty)
    }

    @Test func theModelDirectoryIsExcludedFromBackup() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store()
        try await store.install(.qwen3_0_6b)
        let values = try fixture.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    /// Same idea as `VoiceTranscriberTests.transcribingANoteWritesNothingUnderTmp`: the downloader
    /// streams into its own `.part`, so `URLSession`'s own temp file never exists.
    @Test func downloadsNeverWriteUnderTmp() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.serve()
        let store = fixture.store()
        let watched = Set(fixture.contents.keys.map { ($0 as NSString).lastPathComponent })
        let suspicious: @Sendable () -> Set<String> = {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
            return Set(names.filter { name in
                name.hasPrefix("CFNetworkDownload") || name.hasSuffix(".part") || watched.contains(name)
            })
        }
        let before = suspicious()
        let during = SuspiciousLog()
        try await store.install(.qwen3_0_6b) { _ in during.record(suspicious().subtracting(before)) }
        #expect(during.names.isEmpty, "a file appeared under tmp mid-download: \(during.names)")
        #expect(suspicious() == before)
    }
}

// MARK: - Test doubles

private final class FractionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    var values: [Double] { lock.withLock { stored } }
    func add(_ value: Double) { lock.withLock { stored.append(value) } }
}

private final class SuspiciousLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Set<String> = []
    var names: Set<String> { lock.withLock { stored } }
    func record(_ more: Set<String>) { lock.withLock { stored.formUnion(more) } }
}

enum StubResponse: Sendable {
    case ok(Data)
    case status(Int)
    /// Sends the bytes, then fails the connection.
    case cutOff(Data)
    /// Sends the bytes, then never finishes (until the request is cancelled).
    case stall(Data)
}

/// Answers `https://stub-*.test/...` from a per-host handler, so tests running in parallel never
/// share state. Counts requests per host.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URL) -> StubResponse] = [:]
    nonisolated(unsafe) private static var requests: [String: [String]] = [:]

    static func register(host: String, handler: @escaping @Sendable (URL) -> StubResponse) {
        lock.withLock { handlers[host] = handler; requests[host] = [] }
    }
    static func unregister(host: String) {
        lock.withLock { handlers[host] = nil; requests[host] = nil }
    }
    static func requestCount(host: String) -> Int { lock.withLock { requests[host]?.count ?? 0 } }
    static func requestedPaths(host: String) -> [String] { lock.withLock { requests[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasPrefix("stub-") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let handler = Self.lock.withLock { () -> (@Sendable (URL) -> StubResponse)? in
            Self.requests[host, default: []].append(url.path)
            return Self.handlers[host]
        }
        let outcome = handler?(url) ?? .status(404)
        func respond(_ status: Int, _ length: Int) {
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(length)]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        switch outcome {
        case let .ok(data):
            respond(200, data.count)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case let .status(code):
            respond(code, 0)
            client?.urlProtocolDidFinishLoading(self)
        case let .cutOff(data):
            respond(200, data.count + 1000)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case let .stall(data):
            respond(200, data.count + 1_000_000)
            client?.urlProtocol(self, didLoad: data)
        }
    }
    override func stopLoading() {}
}
