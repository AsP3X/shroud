package de.corespace.shroud.core.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

class NotesPolicyTest {
    private fun flags(p: ChatPolicy) = listOf(
        p.showsReceipts, p.sendsTyping, p.showsPresence, p.allowsCalls, p.allowsMute,
        p.allowsReactions, p.countsUnread, p.allowsDeleteForEveryone, p.prunedByRetention,
    )

    @Test
    fun notesPolicyAllFalse() {
        val p = NotesPolicy.policyFor(NotesIdentity.STORE_KEY)
        assertEquals(ChatPolicy.NOTES, p)
        assertEquals(9, flags(p).size)
        assertTrue(flags(p).none { it })
    }

    @Test
    fun peerPolicyAllTrue() {
        val p = NotesPolicy.policyFor(UUID.randomUUID())
        assertEquals(ChatPolicy.PEER, p)
        assertTrue(flags(p).all { it })
    }

    @Test
    fun presentationCopy() {
        assertEquals("Notes to me", NotesPresentation.TITLE)
        assertEquals("Only you · end-to-end encrypted", NotesPresentation.SUBTITLE)
        assertEquals("Personal notes, photos & files", NotesPresentation.EMPTY_LINE)
    }
}
