package de.corespace.shroud.core.notes

import de.corespace.shroud.core.crypto.PeerLocks
import de.corespace.shroud.core.messaging.Dtos
import de.corespace.shroud.core.messaging.FakeKeys
import de.corespace.shroud.core.messaging.FakeMessagingStore
import de.corespace.shroud.core.messaging.FakeOpener
import de.corespace.shroud.core.messaging.MessageDecoder
import de.corespace.shroud.core.messaging.ThreadMessageMerge
import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.net.MessageDto
import de.corespace.shroud.core.net.wire.Icu4jTextUnitsRule
import de.corespace.shroud.core.net.wire.MessageTextPayload
import de.corespace.shroud.core.realtime.RealtimeEvent
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import java.time.Instant
import java.util.UUID

/**
 * [NotesIngest] routing live socket events into Notes (iOS `NotesIngestTests`), with the real
 * decoder and an in-memory thread host: a note from my other device, my message to a brand-new
 * peer (Review Focus 1), undecryptable candidates, a note deleted elsewhere (Review Focus 4), and a
 * live note while Notes is open (Review Focus 5).
 */
class NotesIngestTest {
    @get:Rule
    val textUnits = Icu4jTextUnitsRule()

    private val me = UUID.fromString("6ba7b810-9dad-11d1-80b4-00c04fd430c8")
    private val bob = UUID.fromString("9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d")
    private val selfChat = UUID.fromString("aaaaaaaa-0000-4000-8000-000000000001")
    private val notes = NotesIdentity.STORE_KEY
    private val store = FakeMessagingStore()
    private val keys = FakeKeys()

    /** Threads in a map; records what was persisted and purged. */
    private class FakeHost(me: UUID) : NotesThreadHost {
        override var currentUserId: UUID? = me
        override var threadsLoaded = true
        val threads = HashMap<UUID, List<ChatMessage>>()
        val persisted = ArrayList<UUID>()
        val purged = ArrayList<UUID>()

        override fun messages(key: UUID): List<ChatMessage> = threads[key].orEmpty()

        override fun setMessages(key: UUID, messages: List<ChatMessage>) {
            if (messages.isEmpty() && !NotesIdentity.isNotes(key)) threads.remove(key) else threads[key] = messages
        }

        override fun persistThread(key: UUID) {
            persisted += key
        }

        override fun purgeLocalArtifacts(ids: List<UUID>) {
            purged += ids
        }

        override fun handOff(from: UUID, to: UUID) = Unit
        override fun loadPendingNoteDeletes(): Set<UUID> = emptySet()
        override fun savePendingNoteDeletes(ids: Set<UUID>) = Unit
        override suspend fun deleteNoteOnServer(messageId: UUID): Boolean = true
    }

    private class Env(val ingest: NotesIngest, val tracker: SelfConversationTracker, val sync: NotesSync, val host: FakeHost)

    private fun env(): Env {
        val host = FakeHost(me)
        val tracker = SelfConversationTracker()
        val sync = NotesSync(host, tracker)
        return Env(NotesIngest(tracker, sync), tracker, sync, host)
    }

    private fun note(id: UUID = UUID.randomUUID(), peer: UUID = notes, at: Long = 1_000, text: String = "note") =
        ChatMessage(id, peer, me, text, Instant.ofEpochSecond(at), isMine = true)

    private fun dto(
        id: UUID = UUID.randomUUID(),
        sender: UUID = me,
        conversation: UUID = selfChat,
        ciphertext: String?,
        clientMessageId: UUID = UUID.randomUUID(),
    ): MessageDto = Dtos.message(id = id, sender = sender, conversation = conversation, ciphertext = ciphertext)
        .copy(ciphertext = ciphertext, clientMessageId = clientMessageId)

    /** The controller's Notes decode: the real decoder with the chat peer = me. */
    private suspend fun TestScope.decode(dto: MessageDto): NotesCandidateDecode {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val decoder = MessageDecoder(store, keys, FakeOpener(), PeerLocks(), { false }, dispatcher, dispatcher)
        val context = MessageDecoder.Context(me, emptyList(), emptyMap()) { keys.publicKey.copyOf() }
        val checked = decoder.decodeChecked(dto, context, chatPeer = me)
        return when {
            checked.refused -> NotesCandidateDecode.Refused
            checked.unopened -> NotesCandidateDecode.Unopened(checked.message)
            else -> NotesCandidateDecode.Opened(checked.message)
        }
    }

    // ---- message.new ----

    /** The bug from the spec: a note written on another device files under Notes, not under `me`. */
    @Test
    fun ownNoteFromOtherDeviceFilesUnderNotes() = runTest {
        val e = env()
        val dto = dto(ciphertext = Dtos.sealed(MessageTextPayload.wire("[todo:0]milk", null, null, me)))

        val route = e.ingest.routeNew(dto, me, setOf(UUID.randomUUID())) { decode(it) }

        val note = (route as? NotesRoute.Note)?.message ?: return@runTest fail("expected a note, got $route")
        assertEquals(dto.id, note.id)
        assertEquals(notes, note.peerUserId)
        assertEquals("milk", note.text)
        assertTrue(note.isMine)
        assertEquals(selfChat, e.tracker.known)
    }

    /**
     * Review Focus 1: my message to a brand-new peer from another device (its chat not listed yet)
     * is a candidate, but it is sealed to Bob: not a note, nothing cached, no self conversation
     * remembered, the Notes thread untouched.
     */
    @Test
    fun ownMessageToNewPeerIsNotANote() = runTest {
        val e = env()
        val kept = note()
        e.host.threads[notes] = listOf(kept)
        val dto = dto(conversation = UUID.randomUUID(), ciphertext = Dtos.sealed(MessageTextPayload.wire("hi Bob", null, null, bob)))

        val route = e.ingest.routeNew(dto, me, emptySet()) { decode(it) }

        assertEquals(NotesRoute.NotNotes, route)
        assertNull(store.plaintexts[dto.id])
        assertNull(e.tracker.known)
        assertEquals(listOf(kept), e.host.threads[notes])
        assertTrue(e.host.persisted.isEmpty())
        assertTrue(e.host.purged.isEmpty())
    }

    /** No ciphertext in a conversation not listed yet: maybe my message to a new peer, so not a note. */
    @Test
    fun missingCiphertextInUnlistedChatIsNotANote() = runTest {
        val e = env()
        val kept = note()
        e.host.threads[notes] = listOf(kept)
        val dto = dto(conversation = UUID.randomUUID(), ciphertext = null)

        val route = e.ingest.routeNew(dto, me, emptySet()) { decode(it) }

        assertEquals(NotesRoute.NotNotes, route)
        assertNull(e.tracker.known)
        assertEquals(listOf(kept), e.host.threads[notes])
        assertTrue(e.host.persisted.isEmpty())
        assertNull(store.plaintexts[dto.id])
    }

    /** An envelope my self box cannot open, in a conversation not listed yet: not a note, nothing learned. */
    @Test
    fun unopenableCiphertextInUnlistedChatIsNotANote() = runTest {
        val e = env()
        val kept = note()
        e.host.threads[notes] = listOf(kept)
        val dto = dto(conversation = UUID.randomUUID(), ciphertext = Dtos.sealed("FAIL"))

        val route = e.ingest.routeNew(dto, me, emptySet()) { decode(it) }

        assertEquals(NotesRoute.NotNotes, route)
        assertNull(e.tracker.known)
        assertEquals(listOf(kept), e.host.threads[notes])
        assertNull(store.plaintexts[dto.id])
    }

    /** In the self conversation already remembered, a note that does not open shows as a failed note. */
    @Test
    fun unopenableCiphertextInKnownSelfChatIsAFailedNote() = runTest {
        val e = env()
        e.tracker.remember(selfChat)
        val dto = dto(ciphertext = Dtos.sealed("FAIL"))

        val route = e.ingest.routeNew(dto, me, emptySet()) { decode(it) }

        val note = (route as? NotesRoute.Note)?.message ?: return@runTest fail("expected a note, got $route")
        assertEquals(dto.id, note.id)
        assertEquals(notes, note.peerUserId)
        assertTrue(ThreadMessageMerge.isFailedDecryptText(note.text))
        assertEquals(selfChat, e.tracker.known)
        assertNull(store.plaintexts[dto.id])
    }

    /** Not mine, or mine in a listed peer chat: not a candidate, so nothing is decoded for Notes. */
    @Test
    fun onlyMyMessagesOutsideListedChatsAreCandidates() = runTest {
        val e = env()
        val listedChat = UUID.randomUUID()
        var decodes = 0
        for (candidate in listOf(dto(sender = bob, conversation = UUID.randomUUID(), ciphertext = null), dto(conversation = listedChat, ciphertext = null))) {
            val route = e.ingest.routeNew(candidate, me, setOf(listedChat)) {
                decodes++
                NotesCandidateDecode.Opened(note(id = it.id))
            }
            assertEquals(NotesRoute.NotNotes, route)
        }
        assertEquals(0, decodes)
    }

    /**
     * A note deleted here never comes back live: neither its own id nor the echo of a send deleted
     * while it was in flight (keyed by its client id). Not decoded.
     */
    @Test
    fun deletedNoteDoesNotReturnLive() = runTest {
        val e = env()
        val gone = note()
        e.host.threads[notes] = listOf(gone)
        e.sync.removeLocally(gone.id)
        val sending = UUID.randomUUID()
        e.sync.beginSend(sending)
        e.host.threads[notes] = listOf(note(id = sending, at = 2_000))
        e.sync.removeLocally(sending)
        var decodes = 0

        val late = dto(id = gone.id, ciphertext = null)
        val echo = dto(ciphertext = null, clientMessageId = sending)
        for (candidate in listOf(late, echo)) {
            val route = e.ingest.routeNew(candidate, me, emptySet()) {
                decodes++
                NotesCandidateDecode.Opened(note(id = it.id))
            }
            assertEquals(NotesRoute.Removed(candidate.id), route)
        }
        assertEquals(0, decodes)
    }

    /** Deleted while it was decoding: removed, never a note, and nothing is learned. */
    @Test
    fun noteDeletedDuringDecodeIsRemoved() = runTest {
        val e = env()
        val dto = dto(ciphertext = null)

        val route = e.ingest.routeNew(dto, me, emptySet()) {
            e.sync.removeLocally(it.id)
            NotesCandidateDecode.Opened(note(id = it.id, peer = me))
        }

        assertEquals(NotesRoute.Removed(dto.id), route)
        assertNull(e.tracker.known)
    }

    /** Locked or signed out while it decoded: the self conversation is not learned (Task 12 carry). */
    @Test
    fun aNoteOpenedAfterTheLockTeachesTheTrackerNothing() = runTest {
        val e = env()
        val dto = dto(ciphertext = null)

        e.ingest.routeNew(dto, me, emptySet()) {
            e.host.threadsLoaded = false
            NotesCandidateDecode.Opened(note(id = it.id, peer = me))
        }

        assertNull(e.tracker.known)
    }

    /**
     * Review Focus 5: a note from another device that arrives twice shows once; the echo of a send
     * still in flight here waits for the send to adopt it, so the bubble never shows twice.
     */
    @Test
    fun liveNoteWhileOpenAppearsOnce() = runTest {
        val e = env()
        val fromOther = dto(ciphertext = null)
        repeat(2) {
            val route = e.ingest.routeNew(fromOther, me, emptySet()) { NotesCandidateDecode.Opened(note(id = it.id, peer = me)) }
            val note = (route as? NotesRoute.Note)?.message ?: return@runTest fail("expected a note, got $route")
            e.sync.absorbLive(note, fromOther.clientMessageId)
        }
        assertEquals(listOf(fromOther.id), e.host.threads[notes]?.map { it.id })

        // My own send: optimistic bubble, then the echo before the send's response.
        val optimistic = note(at = 2_000, text = "typed")
        e.host.threads[notes] = e.host.threads[notes].orEmpty() + optimistic
        e.sync.beginSend(optimistic.id)
        val serverId = UUID.randomUUID()
        val echo = dto(id = serverId, ciphertext = null, clientMessageId = optimistic.id)
        val route = e.ingest.routeNew(echo, me, emptySet()) { NotesCandidateDecode.Opened(note(id = it.id, peer = me, at = 2_001)) }
        val echoed = (route as? NotesRoute.Note)?.message ?: return@runTest fail("expected a note, got $route")
        assertFalse(e.sync.absorbLive(echoed, echo.clientMessageId))
        assertEquals(listOf(fromOther.id, optimistic.id), e.host.threads[notes]?.map { it.id })

        // The response lands: one bubble, under the server id.
        assertTrue(e.sync.adoptSent(note(id = serverId, peer = me, at = 2_001), optimistic.id, selfChat))
        assertEquals(listOf(fromOther.id, serverId), e.host.threads[notes]?.map { it.id })
        // An echo arriving after the adoption is the same id: still once.
        assertFalse(e.sync.absorbLive(echoed, echo.clientMessageId))
        assertEquals(listOf(fromOther.id, serverId), e.host.threads[notes]?.map { it.id })
    }

    // ---- message.deleted ----

    /** A note deleted on another device (scope `me`) goes from this one outright: no tombstone. */
    @Test
    fun deletedScopeMeRemovesNote() {
        val e = env()
        val kept = note()
        val gone = note(at = 2_000)
        e.host.threads[notes] = listOf(kept, gone)

        val route = e.ingest.routeDeleted(RealtimeEvent.MessageDeleted(gone.id, selfChat, scope = "me"))

        assertEquals(NotesRoute.Removed(gone.id), route)
        assertTrue(e.sync.removeRemotely(gone.id))
        assertEquals(listOf(kept), e.host.threads[notes])
        assertEquals(listOf(notes), e.host.persisted)
        assertEquals(listOf(gone.id), e.host.purged)
        assertTrue(e.sync.isDeleted(gone.id))
    }

    /**
     * Review Focus 4: a scope `me` delete for a note this device never had changes nothing: no
     * tombstone, no write, no purge. Other scopes stay on the unsend path.
     */
    @Test
    fun deletedScopeMeUnknownIdIsNoOp() {
        val e = env()
        val kept = note()
        e.host.threads[notes] = listOf(kept)
        val unknown = UUID.randomUUID()

        assertEquals(NotesRoute.Removed(unknown), e.ingest.routeDeleted(RealtimeEvent.MessageDeleted(unknown, selfChat, scope = "me")))
        assertFalse(e.sync.removeRemotely(unknown))
        assertEquals(listOf(kept), e.host.threads[notes])
        assertTrue(e.host.persisted.isEmpty())
        assertTrue(e.host.purged.isEmpty())

        assertEquals(NotesRoute.NotNotes, e.ingest.routeDeleted(RealtimeEvent.MessageDeleted(kept.id, selfChat, scope = "everyone")))
        assertEquals(NotesRoute.NotNotes, e.ingest.routeDeleted(RealtimeEvent.MessageDeleted(kept.id, selfChat)))
    }

    /**
     * Once the self conversation is known, a scope `me` delete naming another conversation (or none)
     * is not Notes; one naming it is. Unknown: as before.
     */
    @Test
    fun deletedScopeMeMustNameTheKnownSelfConversation() {
        val e = env()
        val id = UUID.randomUUID()
        val elsewhere = RealtimeEvent.MessageDeleted(id, UUID.randomUUID(), scope = "me")
        val unnamed = RealtimeEvent.MessageDeleted(id, null, scope = "me")

        assertEquals(NotesRoute.Removed(id), e.ingest.routeDeleted(elsewhere))
        e.tracker.remember(selfChat)
        assertEquals(NotesRoute.Removed(id), e.ingest.routeDeleted(RealtimeEvent.MessageDeleted(id, selfChat, scope = "me")))
        assertEquals(NotesRoute.NotNotes, e.ingest.routeDeleted(elsewhere))
        assertEquals(NotesRoute.NotNotes, e.ingest.routeDeleted(unnamed))
    }

    // ---- note data ----

    /**
     * A live note carrying `"n"` keeps its note data through the real decoder (the codec's decode
     * hook) and shows its body; a v1 note carries none.
     */
    @Test
    fun liveNoteCarriesItsNoteData() = runTest {
        val e = env()
        val wire = """{"c":"pinned","n":{"x":1},"t":"text","to":"$me"}"""
        val route = e.ingest.routeNew(dto(ciphertext = Dtos.sealed(wire)), me, emptySet()) { decode(it) }

        val note = (route as? NotesRoute.Note)?.message ?: return@runTest fail("expected a note, got $route")
        assertEquals("pinned", note.text)
        assertEquals(buildJsonObject { put("x", 1) }, note.note)

        val plain = e.ingest.routeNew(dto(ciphertext = Dtos.sealed(MessageTextPayload.wire("v1", null, null, me))), me, emptySet()) { decode(it) }
        assertNull((plain as NotesRoute.Note).message.note)
    }

    // ---- conversation.deleted ----

    /** "Delete All Notes" on another device: the self conversation (both ids me) clears Notes. */
    @Test
    fun conversationDeletedForSelfClears() {
        val e = env()
        val selfDeleted = RealtimeEvent.ConversationDeleted(me, me, selfChat, "me", clearedForPeer = false)
        val peerDeleted = RealtimeEvent.ConversationDeleted(me, bob, UUID.randomUUID(), "me", clearedForPeer = false)
        val bobDeleted = RealtimeEvent.ConversationDeleted(bob, me, UUID.randomUUID(), "everyone", clearedForPeer = true)

        assertEquals(NotesRoute.Cleared, e.ingest.routeConversationDeleted(selfDeleted, me))
        assertEquals(NotesRoute.NotNotes, e.ingest.routeConversationDeleted(peerDeleted, me))
        assertEquals(NotesRoute.NotNotes, e.ingest.routeConversationDeleted(bobDeleted, me))
    }

    // ---- Policy ----

    /** The flags the chat screen and the controller read: Notes offers none of the peer features. */
    @Test
    fun notesPolicyHidesReceiptsAndCalls() {
        val policy = NotesPolicy.policyFor(notes)
        assertFalse(policy.showsReceipts)
        assertFalse(policy.allowsCalls)
        assertFalse(policy.sendsTyping)
        assertFalse(policy.showsPresence)
        assertFalse(policy.allowsMute)
        assertFalse(policy.allowsReactions)
        assertFalse(policy.allowsDeleteForEveryone)
        assertFalse(policy.countsUnread)
        assertFalse(policy.prunedByRetention)
        assertEquals(ChatPolicy.PEER, NotesPolicy.policyFor(bob))
    }
}
