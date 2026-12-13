import Foundation

/// Who "Notes to me" is, locally and on the server.
///
/// Human: Notes is the server's self conversation (peer = your own id). Locally it is stored under
/// one fixed sentinel key so it never collides with a real peer; this type maps between the two.
/// Agent: Pure functions; the sentinel is the same on every client
/// (`web/src/notes/identity.ts`, Android `NotesIdentity`).
nonisolated enum NotesIdentity {
    /// The local key Notes is stored under on every client.
    static let storeKey = UUID(uuidString: "00000000-0000-4000-8000-6E6F74657321")!

    /// True when `key` is the local Notes key.
    static func isNotes(_ key: UUID) -> Bool {
        key == storeKey
    }

    /// The peer id the server knows a local key by: Notes is the self conversation, so it is `me`.
    static func serverPeer(forStoreKey key: UUID, me: UUID) -> UUID {
        isNotes(key) ? me : key
    }

    /// The local key a server peer is stored under: your own id is Notes.
    static func storeKey(forServerPeer peer: UUID, me: UUID) -> UUID {
        peer == me ? storeKey : peer
    }
}

/// Remembers which server conversation is the self conversation, in memory only.
///
/// Human: A live message of mine in the remembered self conversation, or in a conversation not
/// listed yet, is only a candidate note; the sealed recipient still has to confirm it.
/// Agent: Memory only, per unlocked session; call `forget()` on lock, logout and account switch.
@MainActor
final class SelfConversationTracker {
    private var conversationID: UUID?

    /// Remembers `conversationID` as the self conversation once it has been seen.
    func remember(_ conversationID: UUID) {
        self.conversationID = conversationID
    }

    /// The remembered self conversation id, or nil before one has been seen.
    var known: UUID? { conversationID }

    /// Drops the remembered id so it never crosses accounts.
    func forget() {
        conversationID = nil
    }

    /// Candidate check: the sender is me and the conversation is the remembered self one or is not
    /// in the conversation list yet.
    func maybeSelfConversation(conversationID: UUID, senderID: UUID, me: UUID, listed: Set<UUID>) -> Bool {
        guard senderID == me else { return false }
        if conversationID == known { return true }
        return !listed.contains(conversationID)
    }
}
