import Foundation

/// The fixed copy of the Notes conversation, identical on every client.
nonisolated enum NotesPresentation {
    /// Conversation title.
    static let title = "Notes to me"
    /// Header subtitle.
    static let subtitle = "Only you · end-to-end encrypted"
    /// Empty-state line (and the chat-list subtitle while there are no notes).
    static let emptyLine = "Personal notes, photos & files"
}
