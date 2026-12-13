package de.corespace.shroud.core.notes

import java.util.UUID

/** What a conversation may do; Notes switches every peer feature off. */
data class ChatPolicy(
    val showsReceipts: Boolean,
    val sendsTyping: Boolean,
    val showsPresence: Boolean,
    val allowsCalls: Boolean,
    val allowsMute: Boolean,
    val allowsReactions: Boolean,
    val countsUnread: Boolean,
    val allowsDeleteForEveryone: Boolean,
    val prunedByRetention: Boolean,
) {
    companion object {
        /** Every feature on: an ordinary chat with another person. */
        val PEER = ChatPolicy(
            showsReceipts = true,
            sendsTyping = true,
            showsPresence = true,
            allowsCalls = true,
            allowsMute = true,
            allowsReactions = true,
            countsUnread = true,
            allowsDeleteForEveryone = true,
            prunedByRetention = true,
        )

        /** Every feature off: Notes is only you. */
        val NOTES = ChatPolicy(
            showsReceipts = false,
            sendsTyping = false,
            showsPresence = false,
            allowsCalls = false,
            allowsMute = false,
            allowsReactions = false,
            countsUnread = false,
            allowsDeleteForEveryone = false,
            prunedByRetention = false,
        )
    }
}

/** Picks the policy for a local conversation key. */
object NotesPolicy {
    /** [ChatPolicy.NOTES] for the Notes key, [ChatPolicy.PEER] for everything else. */
    fun policyFor(key: UUID): ChatPolicy = if (NotesIdentity.isNotes(key)) ChatPolicy.NOTES else ChatPolicy.PEER
}
