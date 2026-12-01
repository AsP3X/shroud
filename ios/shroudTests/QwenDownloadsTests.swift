#if DEBUG
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import shroud

/// The holder behind the Developer screen's downloads: one at a time, kept when the screen is left,
/// fixed failure sentences. Android's `QwenDownloadsTest` translated; the real-error cases run the
/// real `QwenModelStore` and `PinnedModelDownloader` against `StubProtocol` (no network).
@MainActor
struct QwenDownloadsTests {
    // MARK: Rig

    /// Fakes for the holder's collaborators, with an event log in call order.
    @MainActor
    final class Rig {
        var selection: TranscriptionModelID?
        var installedOnDisk = true
        var events: [String] = []
        /// While closed, a fake install waits (cancellably).
        var gateOpen = false
        var installs = 0
        /// The fake `UIApplication.isIdleTimerDisabled`, and every value the holder set on it.
        var idleTimerDisabled = false
        var idleTimerSets: [Bool] = []
        /// The holder's `ScreenAwake`, over the fake idle timer above.
        lazy var screenAwake = ScreenAwake(
            isDisabled: { [unowned self] in self.idleTimerDisabled },
            setDisabled: { [unowned self] disabled in
                self.idleTimerDisabled = disabled
                self.idleTimerSets.append(disabled)
            }
        )

        func downloads(
            install: ((TranscriptionModelID, @escaping @Sendable (Double) -> Void) async throws -> Void)? = nil
        ) -> QwenDownloads {
            QwenDownloads(
                install: install ?? { [unowned self] _, _ in
                    self.installs += 1
                    try await self.waitForGate()
                },
                isInstalled: { [unowned self] _ in self.installedOnDisk },
                deleteTestFiles: { [unowned self] in self.events.append("deleteTestFiles") },
                selection: { [unowned self] in self.selection },
                select: { [unowned self] model in
                    self.selection = model
                    self.events.append("select \(model?.rawValue ?? "off")")
                },
                screenAwake: screenAwake
            )
        }

        /// Waits until the test opens the gate; throws `CancellationError` when cancelled.
        func waitForGate() async throws {
            while !gateOpen {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    /// Polls `condition` until it holds; the suite's time limit ends a test that never gets there.
    private func until(_ condition: () -> Bool) async {
        while !condition() {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    // MARK: Success

    @Test(.timeLimit(.minutes(1)))
    func aSuccessfulInstallReportsProgressThenSelectsTheModel() async {
        let rig = Rig()
        let d = rig.downloads(install: { _, progress in
            progress(0.5)
            try await rig.waitForGate()
        })

        d.start(.qwen3_0_6b)
        #expect(d.state.downloading == .qwen3_0_6b)
        await until { d.state.fraction == 0.5 }
        #expect(d.state.downloading == .qwen3_0_6b)
        rig.gateOpen = true
        await d.waitUntilIdle()

        #expect(d.state == QwenDownloadState())
        #expect(rig.selection == .qwen3_0_6b)
        #expect(rig.events == ["select qwen3-0.6b"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aFinishedDownloadDoesNotOverrideAChoiceMadeMeanwhile() async {
        let rig = Rig()
        let d = rig.downloads()

        d.start(.qwen3_0_6b)
        await until { rig.installs == 1 }
        rig.selection = .base // the user picked another model while it ran
        rig.gateOpen = true
        await d.waitUntilIdle()

        #expect(rig.selection == .base, "the newer choice stands")
        #expect(rig.events.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFinishedDownloadStillSelectsWhenNothingChanged() async {
        let rig = Rig()
        rig.selection = .base
        let d = rig.downloads()

        d.start(.qwen3_0_6b)
        rig.gateOpen = true
        await d.waitUntilIdle()

        #expect(rig.selection == .qwen3_0_6b)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDownloadWhoseFilesAreGoneIsNotSelected() async {
        let rig = Rig()
        let d = rig.downloads()

        d.start(.qwen3_0_6b)
        await until { rig.installs == 1 }
        rig.installedOnDisk = false // a delete landed as the install returned
        rig.gateOpen = true
        await d.waitUntilIdle()

        #expect(rig.selection == nil)
        #expect(rig.events.isEmpty)
    }

    // MARK: One at a time

    @Test(.timeLimit(.minutes(1)))
    func aSecondStartWhileOneRunsDoesNothing() async {
        let rig = Rig()
        let d = rig.downloads()

        d.start(.qwen3_0_6b)
        await until { rig.installs == 1 }
        d.start(.qwen3_1_7b)
        rig.gateOpen = true
        await d.waitUntilIdle()

        #expect(rig.installs == 1)
        #expect(rig.selection == .qwen3_0_6b)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondStartWhileOneRunsLeavesAHintForThatModelUntilTheRunEnds() async {
        let rig = Rig()
        let d = rig.downloads(install: { _, progress in
            progress(0.25)
            try await rig.waitForGate()
        })

        d.start(.qwen3_0_6b)
        await until { d.state.fraction == 0.25 }
        d.start(.qwen3_1_7b)
        #expect(d.state.busyHintFor == .qwen3_1_7b)
        #expect(d.state.downloading == .qwen3_0_6b)
        #expect(d.state.fraction == 0.25, "the hint keeps the progress")

        rig.gateOpen = true
        await d.waitUntilIdle()
        #expect(d.state.busyHintFor == nil)
        #expect(d.state.downloading == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aProgressTickKeepsTheBusyHint() async {
        let rig = Rig()
        let tick = TickBox()
        let d = rig.downloads(install: { _, progress in
            tick.set(progress)
            try await rig.waitForGate()
        })

        d.start(.qwen3_0_6b)
        await until { tick.get() != nil }
        d.start(.qwen3_1_7b)
        tick.get()?(0.75)
        await until { d.state.fraction == 0.75 }
        #expect(d.state.busyHintFor == .qwen3_1_7b)
        rig.gateOpen = true
        await d.waitUntilIdle()
    }

    // MARK: Cancel and failure

    @Test(.timeLimit(.minutes(1)))
    func cancelStopsTheDownloadAndSaysSo() async {
        let rig = Rig()
        let d = rig.downloads()

        d.start(.qwen3_0_6b)
        await until { rig.installs == 1 }
        d.cancel()
        await d.waitUntilIdle()

        #expect(d.state.downloading == nil)
        #expect(d.state.failedModel == .qwen3_0_6b)
        #expect(d.state.failure == "Download cancelled.")
        #expect(rig.selection == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailureShowsItsSentenceAndFreesTheRow() async {
        let rig = Rig()
        let d = rig.downloads(install: { _, _ in throw PinnedDownloadError.insufficientSpace(needed: 2_404_222_421) })

        d.start(.qwen3_1_7b)
        await d.waitUntilIdle()

        #expect(d.state.downloading == nil)
        #expect(d.state.failedModel == .qwen3_1_7b)
        #expect(d.state.failure == "Not enough free space for this model.")
        #expect(rig.selection == nil, "a failed download selects nothing")
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondTapAfterAFailureRetries() async {
        let rig = Rig()
        var attempt = 0
        let d = rig.downloads(install: { _, _ in
            attempt += 1
            if attempt == 1 { throw URLError(.notConnectedToInternet) }
        })

        d.start(.qwen3_0_6b)
        await d.waitUntilIdle()
        #expect(d.state.failure == "The download was interrupted. Try again.")
        d.start(.qwen3_0_6b)
        await d.waitUntilIdle()

        #expect(attempt == 2)
        #expect(d.state == QwenDownloadState())
        #expect(rig.selection == .qwen3_0_6b)
    }

    @Test func eachDownloaderErrorCaseHasItsFixedSentence() {
        let path = "/var/mobile/Containers/Data/x/qwen3-asr/qwen3-0.6b/decoder.int8.onnx"
        #expect(QwenDownloads.failureSentence(for: PinnedDownloadError.insufficientSpace(needed: 1)) == "Not enough free space for this model.")
        #expect(QwenDownloads.failureSentence(for: PinnedDownloadError.sizeMismatch(file: path)) == "The downloaded file was damaged. Try again.")
        #expect(QwenDownloads.failureSentence(for: PinnedDownloadError.hashMismatch(file: path)) == "The downloaded file was damaged. Try again.")
        #expect(QwenDownloads.failureSentence(for: PinnedDownloadError.http(status: 404)) == "The download failed. Try again.")
        #expect(QwenDownloads.failureSentence(for: PinnedDownloadError.invalidPath(path)) == "The download failed. Try again.")
        #expect(QwenDownloads.failureSentence(for: URLError(.networkConnectionLost)) == "The download was interrupted. Try again.")
        #expect(QwenDownloads.failureSentence(for: CocoaError(.fileWriteOutOfSpace)) == "Not enough free space for this model.")
        #expect(QwenDownloads.failureSentence(for: POSIXError(.ENOSPC)) == "Not enough free space for this model.")
        #expect(QwenDownloads.failureSentence(for: TranscriptionEngineError.modelUnavailable) == "The download failed. Try again.")
        let other = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "https://secret.example\(path)"])
        #expect(QwenDownloads.failureSentence(for: other) == "The download failed. Try again.")
    }

    // MARK: Real downloader errors

    /// A one-file model and VAD served by `StubProtocol`, installed through the real store.
    private struct StubbedStore {
        let host = "stub-\(UUID().uuidString.lowercased()).test"
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("qwen-downloads-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let body = Data((0 ..< 40_000).map { UInt8(truncatingIfNeeded: $0 &* 5) })

        private func pin(_ path: String) -> PinnedFile {
            let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            return PinnedFile(path: path, sizeBytes: Int64(body.count), sha256: hash)
        }

        func store(freeSpace: @escaping @Sendable (URL) -> Int64 = { _ in .max }, serve: @escaping @Sendable (Data) -> StubResponse) -> QwenModelStore {
            let body = body
            StubProtocol.register(host: host) { _ in serve(body) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubProtocol.self]
            return QwenModelStore(
                directory: directory,
                downloader: PinnedModelDownloader(session: URLSession(configuration: config), freeSpace: freeSpace),
                baseURL: URL(string: "https://\(host)")!,
                models: [QwenModelSpec(id: .qwen3_0_6b, repo: "o/m", revision: String(repeating: "a", count: 40), files: [pin("m.bin")])],
                vad: QwenModelSpec(id: nil, repo: "o/v", revision: String(repeating: "b", count: 40), files: [pin("v.onnx")])
            )
        }

        func cleanup() {
            StubProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Runs a download of the stubbed store through a holder and returns the failure it shows.
    private func failure(_ store: QwenModelStore) async -> String? {
        let rig = Rig()
        let d = rig.downloads(install: { id, progress in try await store.install(id, progress: progress) })
        d.start(.qwen3_0_6b)
        await d.waitUntilIdle()
        #expect(rig.selection == nil)
        return d.state.failure
    }

    @Test(.timeLimit(.minutes(1)))
    func theRealDownloaderOnAFullDiskShowsTheNoSpaceSentence() async {
        let stub = StubbedStore()
        defer { stub.cleanup() }
        let store = stub.store(freeSpace: { _ in 10 }, serve: { .ok($0) })
        #expect(await failure(store) == "Not enough free space for this model.")
        #expect(StubProtocol.requestCount(host: stub.host) == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func theRealDownloaderAnswered404ShowsTheFixedSentenceNotTheStatus() async {
        let stub = StubbedStore()
        defer { stub.cleanup() }
        #expect(await failure(stub.store(serve: { _ in .status(404) })) == "The download failed. Try again.")
    }

    @Test(.timeLimit(.minutes(1)))
    func theRealDownloaderWithWrongBytesShowsTheDamagedSentence() async {
        let stub = StubbedStore()
        defer { stub.cleanup() }
        let wrong = { @Sendable (data: Data) -> StubResponse in .ok(Data(repeating: 1, count: data.count)) }
        #expect(await failure(stub.store(serve: wrong)) == "The downloaded file was damaged. Try again.")
    }

    @Test(.timeLimit(.minutes(1)))
    func theRealDownloaderCutOffShowsTheInterruptedSentence() async {
        let stub = StubbedStore()
        defer { stub.cleanup() }
        #expect(await failure(stub.store(serve: { .cutOff($0.prefix(1000)) })) == "The download was interrupted. Try again.")
    }

    /// A cancel in the same main-actor turn as the start lands before the download task's body has
    /// run. Swift still runs that body, and an install that ignores cancellation is caught by the
    /// check after it, so the row ends as cancelled, never stuck on Downloading.
    @Test(.timeLimit(.minutes(1)))
    func aCancelBeforeTheDownloadFirstRunsStillSaysSo() async {
        let rig = Rig()
        let d = rig.downloads(install: { _, _ in rig.installs += 1 })

        d.start(.qwen3_0_6b)
        d.cancel()
        await d.waitUntilIdle()

        #expect(d.state.downloading == nil)
        #expect(d.state.failedModel == .qwen3_0_6b)
        #expect(d.state.failure == "Download cancelled.")
        #expect(rig.selection == nil)
    }

    // MARK: Screen kept awake

    @Test(.timeLimit(.minutes(1)))
    func aDownloadKeepsTheScreenAwakeAndRestoresItOnSuccess() async {
        let rig = Rig()
        let d = rig.downloads()
        d.start(.qwen3_0_6b)
        #expect(rig.idleTimerDisabled)
        rig.gateOpen = true
        await d.waitUntilIdle()
        #expect(!rig.idleTimerDisabled)
        #expect(rig.idleTimerSets == [true, false])
    }

    @Test(.timeLimit(.minutes(1)))
    func theScreenIsRestoredAfterAFailureACancelAndADelete() async {
        let rig = Rig()
        let failing = rig.downloads(install: { _, _ in throw URLError(.networkConnectionLost) })
        failing.start(.qwen3_0_6b)
        await failing.waitUntilIdle()
        #expect(!rig.idleTimerDisabled)

        let cancelled = rig.downloads()
        cancelled.start(.qwen3_0_6b)
        await until { rig.installs == 1 }
        #expect(rig.idleTimerDisabled)
        cancelled.cancel()
        await cancelled.waitUntilIdle()
        #expect(!rig.idleTimerDisabled)

        let deleted = rig.downloads()
        deleted.start(.qwen3_0_6b)
        await until { rig.installs == 2 }
        #expect(rig.idleTimerDisabled)
        await deleted.deleteTestModels().value
        #expect(!rig.idleTimerDisabled)
        #expect(rig.idleTimerSets == [true, false, true, false, true, false])
    }

    /// Something else had already kept the screen on: the download leaves it on.
    @Test(.timeLimit(.minutes(1)))
    func theScreenIsRestoredToWhatItWasBefore() async {
        let rig = Rig()
        rig.idleTimerDisabled = true
        let d = rig.downloads(install: { _, _ in })
        d.start(.qwen3_0_6b)
        await d.waitUntilIdle()
        #expect(rig.idleTimerDisabled)
    }

    // MARK: Delete

    @Test(.timeLimit(.minutes(1)))
    func theBackgroundDeleteStopsTheDownloadThenTurnsTheModelOffThenDeletes() async {
        let rig = Rig()
        rig.selection = .base
        let d = rig.downloads(install: { _, _ in
            defer { rig.events.append("install ended") }
            try await rig.waitForGate()
        })
        d.start(.qwen3_0_6b)
        await until { d.state.downloading != nil }
        let diskBefore = d.diskVersion

        // Not awaited by any view: the holder owns the task.
        let deletion = d.deleteTestModels()
        await deletion.value

        #expect(rig.events == ["select off", "install ended", "select off", "deleteTestFiles"])
        #expect(d.state == QwenDownloadState())
        #expect(rig.selection == nil)
        #expect(d.diskVersion == diskBefore + 1)
    }

    /// The delete is wired to the 1.7B alone: the 0.6B is the app's own voice-note model.
    @Test func theTestOnlyModelIsThe1_7B() {
        #expect(QwenDownloads.testOnlyModel == .qwen3_1_7b)
        #expect(QwenDownloads.testOnlyModel != TranscriptionModelID.default)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStartDuringTheDeleteDoesNothing() async {
        let rig = Rig()
        let d = rig.downloads(install: { _, _ in
            rig.installs += 1
            try await rig.waitForGate()
        })
        d.start(.qwen3_0_6b)
        await until { rig.installs == 1 }

        let deletion = d.deleteTestModels()
        d.start(.qwen3_1_7b)
        await deletion.value
        await d.waitUntilIdle()

        #expect(rig.installs == 1)
        #expect(d.state == QwenDownloadState())
    }
}

/// Holds the progress callback a fake install was handed, so the test can tick it later.
private final class TickBox: Sendable {
    private let stored = Mutex<(@Sendable (Double) -> Void)?>(nil)
    func set(_ value: @escaping @Sendable (Double) -> Void) { stored.withLock { $0 = value } }
    func get() -> (@Sendable (Double) -> Void)? { stored.withLock { $0 } }
}
#endif
