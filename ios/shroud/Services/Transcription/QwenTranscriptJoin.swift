import Foundation

/// Joins the texts the Qwen3-ASR engine (`SherpaQwenEngine`) decodes per speech segment into one
/// transcript: each part trimmed, empty parts dropped, the rest separated by one space.
/// Same rule as Android's `QwenTranscriptJoin`.
nonisolated enum QwenTranscriptJoin {
    /// `parts` in order, trimmed, blanks dropped, joined with a single space; "" when nothing is left.
    static func join(_ parts: [String]) -> String {
        parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
