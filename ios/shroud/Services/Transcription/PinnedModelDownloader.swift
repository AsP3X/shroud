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
/// bytes are streamed into a `.part` file beside the target (never under `tmp`: `URLSession.download`
/// would write its own temporary copy) and hashed as they arrive. A wrong size or hash deletes the
/// `.part`, so a bad file is never usable. There is no resume; a retry starts the file again.
/// Agent: HTTP GET url (follows redirects to the Hugging Face CDN); WRITES target.part then MOVES to target;
/// READS freeSpace(target dir); never logs URLs or contents; throws PinnedDownloadError.
nonisolated struct PinnedModelDownloader: Sendable {
    let session: URLSession
    /// Free bytes on the volume of the given directory. Injected so tests need no real disk pressure.
    let freeSpace: @Sendable (URL) -> Int64

    /// Bytes read from the stream before they are written and hashed.
    private static let chunkSize = 256 * 1024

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

        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw PinnedDownloadError.http(status: http.statusCode)
        }

        var hasher = SHA256()
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(Self.chunkSize)
        func flush() throws {
            guard !buffer.isEmpty else { return }
            hasher.update(data: buffer)
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
            onBytes(Int64(buffer.count))
            buffer.removeAll(keepingCapacity: true)
        }
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= Self.chunkSize {
                try flush()
                // A server sending more than the pinned size is wrong; stop early.
                if received > file.sizeBytes { throw PinnedDownloadError.sizeMismatch(file: file.path) }
            }
        }
        try flush()
        try handle.close()

        guard received == file.sizeBytes else { throw PinnedDownloadError.sizeMismatch(file: file.path) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == file.sha256 else { throw PinnedDownloadError.hashMismatch(file: file.path) }

        try? files.removeItem(at: target)
        try files.moveItem(at: part, to: target)
        finished = true
    }
}
