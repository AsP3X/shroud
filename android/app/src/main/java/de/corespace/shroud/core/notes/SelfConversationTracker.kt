package de.corespace.shroud.core.notes

import java.util.UUID

/**
 * Remembers which server conversation is the self conversation, in memory only.
 *
 * Human: A live message of mine in the remembered self conversation, or in a conversation not
 * listed yet, is only a candidate note; the sealed recipient still has to confirm it.
 * Agent: Memory only, per unlocked session; call [forget] on lock, logout and account switch.
 */
class SelfConversationTracker {
    @Volatile
    private var conversationId: UUID? = null

    /** Remembers [id] as the self conversation once it has been seen. */
    fun remember(id: UUID) {
        conversationId = id
    }

    /** The remembered self conversation id, or null before one has been seen. */
    val known: UUID? get() = conversationId

    /** Drops the remembered id so it never crosses accounts. */
    fun forget() {
        conversationId = null
    }

    /**
     * Candidate check: the sender is [me] and the conversation is the remembered self one or is not
     * in [listed] (the conversation list) yet.
     */
    fun maybeSelfConversation(conversationId: UUID, senderId: UUID, me: UUID, listed: Set<UUID>): Boolean {
        if (senderId != me) return false
        if (conversationId == known) return true
        return conversationId !in listed
    }
}
