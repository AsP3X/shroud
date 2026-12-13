package de.corespace.shroud.core.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

class NotesIdentityTest {
    private val me = UUID.fromString("6ba7b810-9dad-11d1-80b4-00c04fd430c8")
    private val peer = UUID.fromString("3f2504e0-4f89-41d3-9a0c-0305e82c3301")
    private val selfChat = UUID.fromString("aaaaaaaa-0000-4000-8000-000000000001")
    private val other = UUID.fromString("bbbbbbbb-0000-4000-8000-000000000002")

    @Test
    fun serverPeerMapsNotesToMe() {
        assertTrue(NotesIdentity.isNotes(NotesIdentity.STORE_KEY))
        assertFalse(NotesIdentity.isNotes(peer))
        assertEquals("00000000-0000-4000-8000-6e6f74657321", NotesIdentity.STORE_KEY.toString())
        assertEquals(me, NotesIdentity.serverPeer(NotesIdentity.STORE_KEY, me))
        assertEquals(peer, NotesIdentity.serverPeer(peer, me))
        assertEquals(NotesIdentity.STORE_KEY, NotesIdentity.storeKey(me, me))
        assertEquals(peer, NotesIdentity.storeKey(peer, me))
    }

    @Test
    fun trackerRejectsListedPeerConversation() {
        val tracker = SelfConversationTracker()
        assertNull(tracker.known)
        tracker.remember(selfChat)
        assertEquals(selfChat, tracker.known)
        assertTrue(tracker.maybeSelfConversation(selfChat, me, me, setOf(selfChat)))
        assertFalse(tracker.maybeSelfConversation(selfChat, peer, me, setOf(selfChat)))
        assertFalse(tracker.maybeSelfConversation(other, me, me, setOf(selfChat, other)))
        assertTrue(tracker.maybeSelfConversation(other, me, me, setOf(selfChat)))
        tracker.forget()
        assertNull(tracker.known)
        // After forgetting, the old self conversation is only a candidate when unlisted.
        assertFalse(tracker.maybeSelfConversation(selfChat, me, me, setOf(selfChat)))
    }
}
