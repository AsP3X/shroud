import Foundation

/// The runner's stand-in for the app's `TranscriptionModelID` (in `TranscriptionTypes.swift`, which
/// carries app-wide types the runner does not need): only the two Qwen3-ASR cases, with the app's
/// raw values, so the symlinked `QwenModelCatalog.swift` compiles unchanged.
// Human: `CatalogueTests` pins the raw values to the app's; change both together.
// Agent: Equatable so the catalogue's `first { $0.id == id }` works; `argument` parses the CLI flag.
nonisolated enum TranscriptionModelID: String, Sendable, Equatable, CaseIterable {
    case qwen3_0_6b = "qwen3-0.6b"
    case qwen3_1_7b = "qwen3-1.7b"

    var family: TranscriptionModelFamily { .qwen3 }

    /// `--model 0.6b` or `--model 1.7b`; nil for anything else.
    init?(argument: String) {
        switch argument.lowercased() {
        case "0.6b", "qwen3-0.6b": self = .qwen3_0_6b
        case "1.7b", "qwen3-1.7b": self = .qwen3_1_7b
        default: return nil
        }
    }
}

nonisolated enum TranscriptionModelFamily: Sendable {
    case whisper
    case qwen3
}
