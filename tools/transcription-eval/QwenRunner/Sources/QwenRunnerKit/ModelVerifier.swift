import CryptoKit
import Foundation

nonisolated enum ModelVerifierError: Error, Equatable {
    /// The catalogue file is not there (path relative to the model folder; `silero_vad.onnx` for the VAD).
    case missing(path: String)
    /// The file is there but its size or SHA-256 differs from the catalogue's.
    case mismatch(path: String)
}

/// The app's rule, applied on the Mac: nothing is loaded before every file of `QwenModelCatalog`
/// matches its pinned size and SHA-256. The files were not downloaded by the harness, so this is
/// the only thing that ties a run to the bytes the phones use.
// Human: Size first (cheap), then the hash of the whole file in 8 MB chunks; the 1.7B decoder is 2 GB.
// Agent: READS every catalogue file and the VAD; THROWS ModelVerifierError; WRITES nothing.
nonisolated enum ModelVerifier {
    static func verify(_ id: TranscriptionModelID, in home: EvalHome) throws {
        guard let spec = QwenModelCatalog.spec(for: id) else { throw ModelVerifierError.missing(path: id.rawValue) }
        let folder = home.modelDirectory(id)
        for file in spec.files {
            try check(file, at: folder.appendingPathComponent(file.path))
        }
        for file in QwenModelCatalog.vad.files {
            try check(file, at: home.vadFile)
        }
    }

    private static func check(_ pinned: PinnedFile, at url: URL) throws {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int64
        else { throw ModelVerifierError.missing(path: pinned.path) }
        guard size == pinned.sizeBytes, try sha256(of: url) == pinned.sha256 else {
            throw ModelVerifierError.mismatch(path: pinned.path)
        }
    }

    /// Lower-case hex SHA-256 of the file, streamed.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
