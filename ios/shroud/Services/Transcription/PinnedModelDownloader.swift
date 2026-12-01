import CryptoKit
import Foundation

/// Why a pinned download was refused. Each case carries a sentence a person can read.
nonisolated enum PinnedDownloadError: Error, LocalizedError, Equatable {
    case sizeMismatch(file: String)
    case hashMismatch(file: String)
    case insufficientSpace(needed: Int64)
    case http(status: Int)
    case invalidPath(String)

    var errorDescription: String? {
        switch self {
        case let .sizeMismatch(file):
            "The downloaded file \(file) has the wrong size. Try again."
        case let .hashMismatch(file):
            "The downloaded file \(file) did not match its checksum and was discarded. Try again."
        case let .insufficientSpace(needed):
            "Not enough free storage for this model. It needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file))."
        case let .http(status):
            "The download server answered with an error (\(status)). Try again later."
        case .invalidPath:
            "The model list holds an invalid file path."
        }
    }
}

/// Downloads one file whose exact size and SHA-256 are known, and only puts it in place when both match.
///
/// Human: WhisperKit fetches its own files, so the Qwen3 test engine needs its own downloader. The
/// body arrives as `Data` chunks through a per-task `URLSessionDataDelegate` (a data task, not a
/// download task: `URLSession.download` writes its own copy under `tmp`, and iterating
/// `AsyncBytes` costs one async hop per byte, billions for a 2 GB file). Each chunk is hashed and
/// appended to a `.part` file beside the target, then dropped, so memory stays bounded. A wrong
/// status, size or hash deletes the `.part`, so a bad file is never usable. There is no resume; a
/// retry starts the file again.
/// Agent: HTTP GET url (follows redirects to the Hugging Face CDN); WRITES target.part then replaces target;
/// READS freeSpace(target dir); cancelling the Swift task cancels the URLSession task; never logs URLs
/// or contents; throws PinnedDownloadError.
nonisolated struct PinnedModelDownloader: Sendable {
    let session: URLSession
    /// Free bytes on the volume of the given directory. Injected so tests need no real disk pressure.
    let freeSpace: @Sendable (URL) -> Int64

    init(session: URLSession, freeSpace: @escaping @Sendable (URL) -> Int64 = PinnedModelDownloader.volumeFreeSpace) {
        self.session = session
        self.freeSpace = freeSpace
    }

    /// Available capacity for important usage on `url`'s volume; 0 when it cannot be read, so an
    /// unreadable volume fails closed.
    @Sendable static func volumeFreeSpace(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    func fetch(
        _ url: URL,
        to target: URL,
        file: PinnedFile,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        // A cancelled caller makes no request and leaves nothing behind.
        try Task.checkCancellation()
        let files = FileManager.default
        let folder = target.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // Checked before any request: a full disk is the likeliest failure of a 2 GB download.
        guard freeSpace(folder) >= file.sizeBytes else {
            throw PinnedDownloadError.insufficientSpace(needed: file.sizeBytes)
        }
        let part = target.appendingPathExtension("part")
        try? files.removeItem(at: part)
        guard files.createFile(atPath: part.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var finished = false
        defer { if !finished { try? files.removeItem(at: part) } }

        let sink = ChunkSink(handle: try FileHandle(forWritingTo: part), file: file, onBytes: onBytes)
        // Declared after the `.part` cleanup above, so it runs first: the handle is closed on every path.
        defer { sink.close() }
        let task = session.dataTask(with: URLRequest(url: url))
        task.delegate = sink
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sink.start(task: task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()

        let digest = sink.finish()
        guard sink.received == file.sizeBytes else { throw PinnedDownloadError.sizeMismatch(file: file.path) }
        guard digest == file.sha256 else { throw PinnedDownloadError.hashMismatch(file: file.path) }

        // Replace atomically so there is never a moment without a file when one existed before.
        if files.fileExists(atPath: target.path) {
            _ = try files.replaceItemAt(target, withItemAt: part)
        } else {
            try files.moveItem(at: part, to: target)
        }
        finished = true
    }
}

/// Receives one download's chunks: checks the response, hashes and writes each chunk, stops early
/// on a bad status or a body longer than the pinned size.
///
/// Human: URLSession calls the delegate methods one at a time on its delegate queue, so the chunk
/// state (hasher, byte count, failure) is only touched there, and is read by `fetch` only after the
/// continuation resumed. The hand-off between `fetch` (`start`) and the delegate queue
/// (`didCompleteWithError`) happens on two threads in either order, so `continuation` and
/// `completion` sit behind `lock`; whichever of the two arrives second resumes the continuation, and
/// exactly once. That is what makes `@unchecked Sendable` true.
/// Agent: WRITES the .part handle; CALLS onBytes per chunk; RETURNS the outcome via the continuation;
/// `lock` guards continuation + completion only.
private final class ChunkSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let handle: FileHandle
    private let file: PinnedFile
    private let onBytes: @Sendable (Int64) -> Void
    // Delegate-queue only.
    private var hasher = SHA256()
    private var failure: Error?
    private(set) var received: Int64 = 0
    private var closed = false

    // Guarded by `lock`.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var completion: Result<Void, Error>?

    init(handle: FileHandle, file: PinnedFile, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.handle = handle
        self.file = file
        self.onBytes = onBytes
    }

    /// Stores the continuation, or resumes it at once when the task already finished (a task
    /// cancelled before it ever ran completes before this is called).
    func start(task: URLSessionTask, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let completion {
            lock.unlock()
            continuation.resume(with: completion)
            return
        }
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    /// Closes the file (once) and returns the hex SHA-256 of everything received.
    func finish() -> String {
        close()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Closes the `.part` handle explicitly; safe to call repeatedly.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? handle.close()
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        // Fail closed: anything that is not a plain 200 HTTP answer is refused.
        guard let http = response as? HTTPURLResponse else {
            failure = PinnedDownloadError.http(status: 0)
            completionHandler(.cancel)
            return
        }
        if http.statusCode != 200 {
            failure = PinnedDownloadError.http(status: http.statusCode)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        // A server sending more than the pinned size is wrong; stop before writing it.
        if received + Int64(data.count) > file.sizeBytes {
            failure = PinnedDownloadError.sizeMismatch(file: file.path)
            dataTask.cancel()
            return
        }
        do {
            hasher.update(data: data)
            try handle.write(contentsOf: data)
        } catch {
            failure = error
            dataTask.cancel()
            return
        }
        received += Int64(data.count)
        onBytes(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: Result<Void, Error>
        if let failure {
            outcome = .failure(failure)
        } else if let error {
            outcome = .failure(error)
        } else {
            outcome = .success(())
        }
        lock.lock()
        let waiting = continuation
        continuation = nil
        // Kept when nobody waits yet, so `start` resumes at once.
        if waiting == nil { completion = outcome }
        lock.unlock()
        waiting?.resume(with: outcome)
    }
}
