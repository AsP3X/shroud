import Foundation

/// One file of a pinned model download: where it sits under the repository, and the exact size and
/// SHA-256 it must have. Nothing is used before both match.
nonisolated struct PinnedFile: Sendable, Equatable {
    let path: String
    let sizeBytes: Int64
    let sha256: String
}

/// A Hugging Face repository at one commit, and the files taken from it.
///
/// `id` is nil for the Silero VAD, which belongs to no model of its own: every Qwen3 model uses it.
nonisolated struct QwenModelSpec: Sendable {
    let id: TranscriptionModelID?
    let repo: String
    /// A 40-hex commit, never a branch, so the bytes cannot change under a pinned hash.
    let revision: String
    let files: [PinnedFile]

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.sizeBytes } }
}

// Human: The only list of what the debug Qwen3-ASR test engine may download. Values come from the
// spike (design spec, "Spike findings" -> "Catalogue") and match the Android catalogue.
// Agent: RETURNS repo+revision+path+size+sha256 constants; no network access here; Android twin is QwenModelCatalog.kt.
nonisolated enum QwenModelCatalog {
    static let vad = QwenModelSpec(
        id: nil,
        repo: "csukuangfj/vad",
        revision: "fba88cd2e921609e7675c3aaf51e0b9b295da4bc",
        files: [
            PinnedFile(
                path: "silero_vad.onnx",
                sizeBytes: 1807522,
                sha256: "a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28"
            )
        ]
    )

    static let models: [QwenModelSpec] = [
        QwenModelSpec(
            id: .qwen3_0_6b,
            repo: "csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25",
            revision: "68818b2313fe77bd06f6a7c5068ff3ef59d02b8a",
            files: [
                PinnedFile(
                    path: "conv_frontend.onnx",
                    sizeBytes: 44148281,
                    sha256: "d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e"
                ),
                PinnedFile(
                    path: "encoder.int8.onnx",
                    sizeBytes: 182491662,
                    sha256: "60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9"
                ),
                PinnedFile(
                    path: "decoder.int8.onnx",
                    sizeBytes: 755914231,
                    sha256: "4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771"
                ),
                PinnedFile(
                    path: "tokenizer/merges.txt",
                    sizeBytes: 1671853,
                    sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"
                ),
                PinnedFile(
                    path: "tokenizer/tokenizer_config.json",
                    sizeBytes: 12487,
                    sha256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"
                ),
                PinnedFile(
                    path: "tokenizer/vocab.json",
                    sizeBytes: 2776833,
                    sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"
                )
            ]
        ),
        QwenModelSpec(
            id: .qwen3_1_7b,
            repo: "thieunv-asilla/sherpa-onnx-qwen3-asr-1.7B-int8",
            revision: "69eb686fd94a4a865bb5340a3d6ac0d7f1fec0d5",
            files: [
                PinnedFile(
                    path: "conv_frontend.onnx",
                    sizeBytes: 48080441,
                    sha256: "3cb27a9fe94d95c938e476f2012b21aba2ec0bfceef33b0e58acd208946bafdd"
                ),
                PinnedFile(
                    path: "encoder.int8.onnx",
                    sizeBytes: 314222162,
                    sha256: "a5deedae034ece715de8ed204378d8c77f889af3a60c2566581135e84cced7cd"
                ),
                PinnedFile(
                    path: "decoder.int8.onnx",
                    sizeBytes: 2037458645,
                    sha256: "c43c853fa6e97d08365cb8a5502b360b595cd43c00dc60e4d8ca7cc18cad460b"
                ),
                PinnedFile(
                    path: "tokenizer/merges.txt",
                    sizeBytes: 1671853,
                    sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"
                ),
                PinnedFile(
                    path: "tokenizer/tokenizer_config.json",
                    sizeBytes: 12487,
                    sha256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"
                ),
                PinnedFile(
                    path: "tokenizer/vocab.json",
                    sizeBytes: 2776833,
                    sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"
                )
            ]
        ),
    ]

    static func spec(for id: TranscriptionModelID) -> QwenModelSpec? {
        models.first { $0.id == id }
    }
}
