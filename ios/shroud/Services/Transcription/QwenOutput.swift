import Foundation

/// Cleans the text sherpa-onnx returns for one piece of audio decoded by the Qwen3-ASR engine
/// (`SherpaQwenEngine`), which transcribes voice notes. The model's raw output is
/// `language <Name><asr_text><transcript>`; sherpa-onnx strips that header most of the time, but
/// with the 1.7B model it leaves it in for some pieces, and the app would show it. Pure string work, so it is testable without the engine. Same rules as Android's
/// `QwenOutput`.
nonisolated enum QwenOutput {
    private static let asrText = "<asr_text>"
    private static let headerPrefix = "language "

    /// Special tokens removed wherever they appear; nothing else in angle brackets is touched.
    private static let specialTokens = ["<|im_start|>", "<|im_end|>", "<|endoftext|>", asrText]

    /// The transcript in `raw`: everything up to and including the last `<asr_text>` dropped (the
    /// header always comes first; a second one means the model started over), the special tokens
    /// removed, whitespace trimmed. A text without the marker keeps its start, even one beginning
    /// with "language" — a header is never guessed at.
    static func text(from raw: String) -> String {
        // Human: Only the last marker counts, so a header the model repeated mid-output goes too.
        // Agent: RETURNS the suffix after the last "<asr_text>" (or all of raw), tokens removed, trimmed.
        var text = raw
        if let marker = raw.range(of: asrText, options: .backwards) {
            text = String(raw[marker.upperBound...])
        }
        for token in specialTokens {
            text = text.replacingOccurrences(of: token, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The language name of a leading `language <Name><asr_text>` header in `raw` (`German`), or nil
    /// when `raw` does not start with one. Not used by the engine yet.
    static func languageName(from raw: String) -> String? {
        let text = raw.drop { $0.isWhitespace }
        guard text.hasPrefix(headerPrefix), let marker = text.range(of: asrText) else { return nil }
        let name = text[text.index(text.startIndex, offsetBy: headerPrefix.count) ..< marker.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.contains("<") ? nil : name
    }
}
