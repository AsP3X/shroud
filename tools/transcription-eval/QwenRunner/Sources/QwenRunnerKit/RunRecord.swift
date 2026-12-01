import Foundation

/// One decoded clip, as a line of the run's JSONL (`score.py` reads these fields by name).
nonisolated struct ClipRecord: Codable, Sendable {
    let id: String
    let lang: String
    let ref: String
    let hyp: String
    /// The language name the model was told, or `"detect"`.
    let hint: String
    let model: String
    /// Audio length, decode wall time (VAD included), and their ratio.
    let seconds: Double
    let decodeSeconds: Double
    let rtf: Double
    /// Speech stretches after packing, and pieces decoded (a stretch over the cap is split).
    let stretches: Int
    let pieces: Int
}

/// A clip the runner could not decode; the scorer counts every reference token as an error.
nonisolated struct FailedClip: Codable, Sendable {
    let id: String
    let lang: String
    let ref: String
    let error: String
}

/// The first line of a run: how it was made. `settings` is every numeric `QwenDecodeSettings` value.
nonisolated struct RunHeader: Codable, Sendable {
    let model: String
    let language: String
    let threads: Int
    let settings: [String: Double]

    /// `{"run": {…}}`, so a reader tells the header from a clip by its one key.
    struct Line: Encodable {
        let run: RunHeader
    }
}

/// JSON Lines encoding: one object per line, keys sorted so lines are stable and diffable.
// Agent: RETURNS a String without a newline; the writer appends "\n".
nonisolated enum JSONL {
    static func line<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
