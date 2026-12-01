import Foundation

/// The language hint of the Qwen3-ASR engine (`SherpaQwenEngine`), which transcribes voice notes.
/// sherpa-onnx puts the per-stream `language` option into the decoder prompt as
/// `"language " + value`, so the value is the English name Qwen3-ASR was trained with (`German`,
/// `English`), not an ISO code.
///
/// Only the 25 languages both the app's transcription settings and Qwen3-ASR know are mapped. The
/// app's other five (Ukrainian, Hebrew, Norwegian Bokmål, Catalan, Croatian) are not Qwen3-ASR
/// languages; for them, as for no pin at all, the model detects the language per segment.
/// Same table as Android's `QwenLanguage`.
nonisolated enum QwenLanguage {
    private static let names: [String: String] = [
        "en": "English",
        "de": "German",
        "es": "Spanish",
        "fr": "French",
        "it": "Italian",
        "pt": "Portuguese",
        "nl": "Dutch",
        "pl": "Polish",
        "ru": "Russian",
        "tr": "Turkish",
        "ar": "Arabic",
        "hi": "Hindi",
        "ja": "Japanese",
        "ko": "Korean",
        "zh": "Chinese",
        "sv": "Swedish",
        "da": "Danish",
        "fi": "Finnish",
        "cs": "Czech",
        "el": "Greek",
        "id": "Indonesian",
        "th": "Thai",
        "vi": "Vietnamese",
        "ro": "Romanian",
        "hu": "Hungarian",
    ]

    /// The Qwen3-ASR name of the ISO 639-1 `code` (a region suffix such as `de-DE` or `pt_BR` is
    /// ignored), or nil when `code` is nil, blank or a language Qwen3-ASR lacks: nil means "let the
    /// model detect".
    static func name(for code: String?) -> String? {
        guard let code else { return nil }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let language = base.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return names[language.lowercased()]
    }
}
