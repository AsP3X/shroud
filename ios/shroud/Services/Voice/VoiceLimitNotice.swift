import Foundation

/// What the composer shows above the recording bar once a take runs past its first note
/// (`docs/voice-takes.md`, "Recording").
nonisolated struct VoiceLimitNotice: Equatable, Sendable {
    let text: String

    /// The note for a take that is recording its `note`-th voice message (from 1).
    ///
    /// Human: Nothing during the first note: most takes never leave it. From the second on, the
    /// take is not cut off but carries on as a further voice message, and the note says which,
    /// so the sender knows why several bubbles will go out. The web and Android use the same
    /// rule and the same words.
    static func at(note: Int) -> VoiceLimitNotice? {
        guard note >= 2 else { return nil }
        return VoiceLimitNotice(text: "Continues as voice message \(note)")
    }
}
