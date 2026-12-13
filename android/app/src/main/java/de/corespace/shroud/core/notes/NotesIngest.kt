package de.corespace.shroud.core.notes

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.net.MessageDto
import de.corespace.shroud.core.realtime.RealtimeEvent
import java.util.UUID

/** What a live socket event means for Notes (iOS `NotesRoute`). */
sealed interface NotesRoute {
    /** A note (re-keyed under the Notes key) to merge into the Notes thread by id. */
    data class Note(val message: ChatMessage) : NotesRoute

    /** A note to drop outright, no tombstone. One this device does not hold changes nothing. */
    data class Removed(val messageId: UUID) : NotesRoute

    /** Every note is gone ("Delete All Notes" on another device). */
    data object Cleared : NotesRoute

    /** Not about Notes: the existing handler runs. */
    data object NotNotes : NotesRoute
}

/** What decoding a Notes candidate (chat peer = me) found (iOS `NotesCandidateDecode`). */
sealed interface NotesCandidateDecode {
    /** Opened (or read from a cache or held row) and naming me or nobody (legacy). */
    data class Opened(val message: ChatMessage) : NotesCandidateDecode

    /** Names someone else: not a note. The decoder cached nothing. */
    data object Refused : NotesCandidateDecode

    /**
     * No ciphertext, or the envelope did not open and nothing was cached or held: a stand-in bubble
     * whose recipient is unknown.
     */
    data class Unopened(val message: ChatMessage) : NotesCandidateDecode
}

/**
 * Routes live `message.new`, `message.deleted` and `conversation.deleted` events into Notes (iOS
 * `NotesIngest`, web `notes/ingest.ts`).
 *
 * Human: Notes are the server's self conversation, which the chat list never lists. A live message
 * of mine in the remembered self conversation, or in a conversation not listed yet, is a candidate;
 * it is a note only when its self box opened and the body names me (or nobody, legacy). My message
 * to a brand-new peer from another device is refused by the decoder (which caches nothing it
 * refuses) and goes to the existing path (Review Focus 1). A note deleted here never comes back
 * through a live event, not even the echo of a send that was deleted while in flight.
 * Agent: Pure routing: READS [NotesSync.isDeleted], WRITES only the tracker (`remember` once a note
 * is confirmed, while the session is live). The caller applies the route. Main-confined.
 */
class NotesIngest(private val tracker: SelfConversationTracker, private val sync: NotesSync) {
    /**
     * A `message.new`: [NotesRoute.Note], [NotesRoute.Removed] (deleted here, never decoded) or
     * [NotesRoute.NotNotes]. [listed] is the chat list's conversation ids.
     *
     * Human: One that does not open is a note only in the already-remembered self conversation,
     * shown as a failed bubble; anywhere else it may be my message to a brand-new peer, so it is not
     * a note and teaches the tracker nothing.
     * Agent: [decode] decodes with chat peer = me and reports what it found; it is called only for a
     * candidate that was not deleted here. Annotations (shared transcripts) come back as a note too;
     * the caller folds them into the Notes thread instead of adding a bubble.
     */
    suspend fun routeNew(
        dto: MessageDto,
        me: UUID,
        listed: Set<UUID>,
        decode: suspend (MessageDto) -> NotesCandidateDecode,
    ): NotesRoute {
        if (!tracker.maybeSelfConversation(dto.conversationId, dto.senderUserId, me, listed)) return NotesRoute.NotNotes
        // The client id is the optimistic id of a send from here: its echo is deleted with it.
        if (deletedHere(dto)) return NotesRoute.Removed(dto.id)
        // Notes cannot be unsent for everyone; a tombstone is not a note (as on the web and iOS).
        if (dto.deletedForEveryone) return NotesRoute.NotNotes
        val opened = when (val decoded = decode(dto)) {
            NotesCandidateDecode.Refused -> return NotesRoute.NotNotes
            is NotesCandidateDecode.Unopened -> {
                // Certainly a note only in the self conversation already known; never learned here.
                if (tracker.known != dto.conversationId) return NotesRoute.NotNotes
                if (deletedHere(dto)) return NotesRoute.Removed(dto.id)
                return NotesRoute.Note(NoteCodec.fromServer(decoded.message))
            }
            is NotesCandidateDecode.Opened -> decoded.message
        }
        // Deleted while it was decoding: the caller purges what decoding cached.
        if (deletedHere(dto)) return NotesRoute.Removed(dto.id)
        if (sync.isLive(me)) tracker.remember(dto.conversationId)
        return NotesRoute.Note(NoteCodec.fromServer(opened))
    }

    /**
     * A `message.deleted`: scope `me` is a note deleted on another device of mine and is
     * [NotesRoute.Removed] (an id this device never held is the caller's no-op, Review Focus 4). Once
     * the self conversation is known the event must name it; one naming another conversation (or
     * none) is not Notes. Any other scope, or none, is the existing unsend path.
     */
    fun routeDeleted(event: RealtimeEvent.MessageDeleted): NotesRoute {
        if (event.scope != SCOPE_ME) return NotesRoute.NotNotes
        val known = tracker.known
        if (known != null && event.conversationId != known) return NotesRoute.NotNotes
        return NotesRoute.Removed(event.messageId)
    }

    /**
     * A `conversation.deleted` of the self conversation (initiator and other participant both [me])
     * clears Notes; any other chat is the existing path.
     */
    fun routeConversationDeleted(event: RealtimeEvent.ConversationDeleted, me: UUID): NotesRoute =
        if (event.initiatorUserId == me && event.otherUserId == me) NotesRoute.Cleared else NotesRoute.NotNotes

    /** Deleted on this device (or its server copy still owed a delete), by server or client id. */
    private fun deletedHere(dto: MessageDto): Boolean = sync.isDeleted(dto.id) || sync.isDeleted(dto.clientMessageId)

    private companion object {
        /** The `message.deleted` scope of a note deleted on another device of mine. */
        const val SCOPE_ME = "me"
    }
}
