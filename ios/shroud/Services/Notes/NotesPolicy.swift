import Foundation

/// What a conversation may do; Notes switches every peer feature off.
nonisolated struct ChatPolicy: Equatable, Sendable {
    let showsReceipts: Bool
    let sendsTyping: Bool
    let showsPresence: Bool
    let allowsCalls: Bool
    let allowsMute: Bool
    let allowsReactions: Bool
    let countsUnread: Bool
    let allowsDeleteForEveryone: Bool
    let prunedByRetention: Bool

    /// Every feature on: an ordinary chat with another person.
    static let peer = ChatPolicy(
        showsReceipts: true, sendsTyping: true, showsPresence: true, allowsCalls: true,
        allowsMute: true, allowsReactions: true, countsUnread: true,
        allowsDeleteForEveryone: true, prunedByRetention: true
    )

    /// Every feature off: Notes is only you.
    static let notes = ChatPolicy(
        showsReceipts: false, sendsTyping: false, showsPresence: false, allowsCalls: false,
        allowsMute: false, allowsReactions: false, countsUnread: false,
        allowsDeleteForEveryone: false, prunedByRetention: false
    )
}

/// Picks the policy for a local conversation key.
nonisolated enum NotesPolicy {
    /// `.notes` for the Notes key, `.peer` for everything else.
    static func policy(for key: UUID) -> ChatPolicy {
        NotesIdentity.isNotes(key) ? .notes : .peer
    }
}
