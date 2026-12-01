import Foundation

/// Where the harness keeps everything it reads and writes: the library, the models, the VAD, the
/// sets and the runs. `$SHROUD_EVAL_HOME`, else `~/Library/Application Support/shroud-transcription-eval`.
/// `Package.swift` resolves the same path for the linker, so the two must agree.
// Human: Nothing under the repository; the sets hold Niklas's voice notes.
// Agent: READS env SHROUD_EVAL_HOME; RETURNS URLs only, touches no file.
nonisolated struct EvalHome: Sendable {
    static let libraryFolderName = "sherpa-onnx-v2.0.3-osx-arm64-shared"

    let root: URL

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let custom = environment["SHROUD_EVAL_HOME"], !custom.isEmpty {
            root = URL(fileURLWithPath: custom, isDirectory: true)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/shroud-transcription-eval", isDirectory: true)
        }
    }

    /// The unpacked macOS release: `lib/*.dylib`, `include/`, `bin/`.
    var libraryDirectory: URL {
        root.appendingPathComponent("lib/\(Self.libraryFolderName)", isDirectory: true)
    }

    /// The model's files in the catalogue's layout (`conv_frontend.onnx`, …, `tokenizer/`).
    func modelDirectory(_ id: TranscriptionModelID) -> URL {
        root.appendingPathComponent("models/\(id.rawValue)", isDirectory: true)
    }

    var vadFile: URL {
        root.appendingPathComponent("vad/silero_vad.onnx")
    }

    var setsDirectory: URL { root.appendingPathComponent("sets", isDirectory: true) }
    var runsDirectory: URL { root.appendingPathComponent("runs", isDirectory: true) }
}
