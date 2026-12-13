import Foundation

/// What a live socket event means for Notes.
enum NotesRoute: Equatable {
    /// A note (re-keyed under the Notes key) to merge into the Notes thread by id.
    case note(MessagingController.ChatMessage)
    /// A note to drop outright, no tombstone. One this device does not hold changes nothing.
    case removed(UUID)
    /// Every note is gone ("Delete All Notes" on another device).
    case cleared
    /// Not about Notes: the existing handler runs.
    case notNotes
}

/// What decoding a Notes candidate (chat peer = me) found.
enum NotesCandidateDecode: Equatable {
    /// Opened (or read from a cache or held row) and naming me or nobody (legacy).
    case opened(MessagingController.ChatMessage)
    /// Names someone else: not a note. The decoder cached nothing.
    case refused
    /// No ciphertext, or the envelope did not open and nothing was cached or held: a stand-in
    /// bubble whose recipient is unknown.
    case unopened(MessagingController.ChatMessage)
}

/// Routes live `message.new`, `message.deleted` and `conversation.deleted` events into Notes.
///
/// Human: Notes are the server's self conversation, which the chat list never lists. A live
/// message of mine in the remembered self conversation, or in a conversation not listed yet, is
/// a candidate; it is a note only when its sealed recipient is me. My message to a brand-new
/// peer from another device is therefore refused by the decoder (which caches nothing it
/// refuses) and goes to the existing path (Review Focus 1). A note deleted here never comes
/// back through a live event, not even the echo of a send that was deleted while in flight.
/// Agent: Same rules as `web/src/notes/ingest.ts`. Pure routing: READS `NotesSync.isDeleted`,
/// WRITES only the tracker (`remember` once a note is confirmed). The caller applies the route.
@MainActor
final class NotesIngest {
    private let tracker: SelfConversationTracker
    private let sync: NotesSync

    init(tracker: SelfConversationTracker, sync: NotesSync) {
        self.tracker = tracker
        self.sync = sync
    }

    /// A `message.new`: `.note`, `.removed` (deleted here, never decoded) or `.notNotes`.
    ///
    /// `decode` decodes with chat peer = me and reports what it found. It is called only for a
    /// candidate that was not deleted here.
    ///
    /// Human: A candidate is a note only when its self box opened and the body names me (or
    /// nobody, legacy), as on the web (`sealedForNotes`). One that does not open is a note only
    /// in the already-remembered self conversation, shown as a failed bubble; anywhere else it
    /// may be my message to a brand-new peer, so it is not a note and teaches the tracker
    /// nothing.
    /// Agent: Annotations (shared transcripts) come back as `.note` too; the caller folds them
    /// into the Notes thread instead of adding a bubble.
    func routeNew(
        _ dto: MessageDTO,
        me: UUID,
        listed: Set<UUID>,
        decode: (MessageDTO) async -> NotesCandidateDecode
    ) async -> NotesRoute {
        guard tracker.maybeSelfConversation(
            conversationID: dto.conversationId,
            senderID: dto.senderUserId,
            me: me,
            listed: listed
        ) else { return .notNotes }
        // The client id is the optimistic id of a send from here: its echo is deleted with it.
        if deletedHere(dto) { return .removed(dto.id) }
        // Notes cannot be unsent for everyone; a tombstone is not a note (as on the web).
        guard !dto.deletedForEveryone else { return .notNotes }
        let message: MessagingController.ChatMessage
        switch await decode(dto) {
        case .refused:
            return .notNotes
        case let .unopened(standIn):
            // Certainly a note only in the self conversation already known; never learned here.
            guard let known = tracker.known, known == dto.conversationId else { return .notNotes }
            if deletedHere(dto) { return .removed(dto.id) }
            return .note(NoteCodec.fromServer(standIn))
        case let .opened(opened):
            message = opened
        }
        // Deleted while it was decoding: the caller purges what decoding cached.
        if deletedHere(dto) { return .removed(dto.id) }
        // Only a live session learns it: an event decoded across a lock or sign-out does not.
        if sync.isLive(me: me) { tracker.remember(dto.conversationId) }
        return .note(NoteCodec.fromServer(message))
    }

    /// A `message.deleted`: scope `me` is a note deleted on another device of mine and is
    /// `.removed` (an id this device never held is the caller's no-op, Review Focus 4). Once the
    /// self conversation is known the event must name it; one naming another conversation (or
    /// none) is not Notes. Any other scope is the existing unsend path.
    func routeDeleted(_ json: [String: Any]) -> NotesRoute {
        guard json["scope"] as? String == "me",
              let idString = json["message_id"] as? String,
              let id = UUID(uuidString: idString)
        else { return .notNotes }
        if let known = tracker.known {
            let named = (json["conversation_id"] as? String).flatMap(UUID.init(uuidString:))
            guard named == known else { return .notNotes }
        }
        return .removed(id)
    }

    /// A `conversation.deleted` of the self conversation (`user_id` and `peer_user_id` both me)
    /// clears Notes; any other chat is the existing path.
    func routeConversationDeleted(_ json: [String: Any], me: UUID) -> NotesRoute {
        guard let initiator = (json["user_id"] as? String).flatMap(UUID.init(uuidString:)),
              let other = (json["peer_user_id"] as? String).flatMap(UUID.init(uuidString:))
        else { return .notNotes }
        return initiator == me && other == me ? .cleared : .notNotes
    }

    /// Deleted on this device (or its server copy still owed a delete), by server or client id.
    private func deletedHere(_ dto: MessageDTO) -> Bool {
        sync.isDeleted(dto.id) || sync.isDeleted(dto.clientMessageId)
    }
}
