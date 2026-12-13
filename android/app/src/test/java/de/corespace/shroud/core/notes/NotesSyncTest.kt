package de.corespace.shroud.core.notes

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.net.wire.MessageTextPayload
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.util.UUID

/**
 * [NotesSync] against an in-memory host (iOS `NotesSyncTests`): history pages, adopting a sent
 * note, deleting one, including "deleted while still sending" (Review Focus 3), and the sealed
 * list of server deletes still owed.
 */
class NotesSyncTest {
    private val me = UUID.fromString("6ba7b810-9dad-11d1-80b4-00c04fd430c8")
    private val selfChat = UUID.fromString("aaaaaaaa-0000-4000-8000-000000000001")
    private val notes = NotesIdentity.STORE_KEY

    /** Threads in a map; records what was persisted, purged and handed off; a sealed store that can lock. */
    private class FakeHost(me: UUID) : NotesThreadHost {
        override var currentUserId: UUID? = me
        override var threadsLoaded = true
        val threads = HashMap<UUID, List<ChatMessage>>()
        val persisted = ArrayList<UUID>()
        val purged = ArrayList<UUID>()
        val handOffs = ArrayList<Pair<UUID, UUID>>()

        /** The sealed store; while [locked] (no key) it reads null and saves nothing. */
        var storedPendingDeletes: Set<UUID> = emptySet()
        var locked = false
        var serverAccepts = true
        val deleteCalls = ArrayList<UUID>()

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

        override fun handOff(from: UUID, to: UUID) {
            handOffs += from to to
        }

        override fun loadPendingNoteDeletes(): Set<UUID>? = if (locked) null else storedPendingDeletes

        override fun savePendingNoteDeletes(ids: Set<UUID>) {
            if (!locked) storedPendingDeletes = ids
        }

        override suspend fun deleteNoteOnServer(messageId: UUID): Boolean {
            deleteCalls += messageId
            return serverAccepts
        }
    }

    private fun message(
        id: UUID = UUID.randomUUID(),
        peer: UUID,
        text: String = "hello",
        kind: ChatMessageKind = ChatMessageKind.Text,
        at: Long = 1_000,
        receipt: ReceiptStatus = ReceiptStatus.Sent,
    ) = ChatMessage(id, peer, me, text, Instant.ofEpochSecond(at), isMine = true, receipt = receipt, kind = kind)

    // ---- History pages ----

    @Test
    fun absorbRekeysAndStripsLegacy() {
        val host = FakeHost(me)
        val tracker = SelfConversationTracker()
        val sync = NotesSync(host, tracker)
        val todo = message(peer = me, text = "[todo:1]Buy milk")
        val plain = message(peer = me, text = "[todo:2]stays", at = 2_000)

        val page = sync.absorbHistoryPage(listOf(todo, plain), selfChat)

        assertEquals(listOf(todo.id, plain.id), page.map { it.id })
        assertEquals(listOf(notes, notes), page.map { it.peerUserId })
        assertEquals(listOf("Buy milk", "[todo:2]stays"), page.map { it.text })
        assertTrue(page.all { it.isMine })
        assertEquals(selfChat, tracker.known)
    }

    @Test
    fun absorbDropsNoteDeletedThisSession() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val kept = message(peer = notes)
        val gone = message(peer = notes, at = 2_000)
        host.threads[notes] = listOf(kept, gone)
        sync.removeLocally(gone.id)
        host.purged.clear()

        // A page read before the server's delete committed still lists it.
        val page = sync.absorbHistoryPage(listOf(message(id = kept.id, peer = me), message(id = gone.id, peer = me, at = 2_000)), null)

        assertEquals(listOf(kept.id), page.map { it.id })
        // Decoding cached its plaintext again; that goes too.
        assertEquals(listOf(gone.id), host.purged)
    }

    // ---- Sending ----

    @Test
    fun adoptReplacesOptimisticAndDropsStrayUnderMe() {
        val host = FakeHost(me)
        val tracker = SelfConversationTracker()
        val sync = NotesSync(host, tracker)
        val older = message(peer = notes, text = "older", at = 500)
        val optimistic = message(peer = notes, text = "my note", at = 1_000, receipt = ReceiptStatus.Sending).copy(pendingSync = true)
        host.threads[notes] = listOf(older, optimistic)
        sync.beginSend(optimistic.id)
        assertTrue(sync.isSending(optimistic.id))
        // The delivery helper keyed by the API peer parked the server copy under `me`.
        val sent = message(peer = me, text = "{\"wire\":true}", at = 1_001, receipt = ReceiptStatus.Delivered)
        host.threads[me] = listOf(sent)

        assertTrue(sync.adoptSent(sent, optimistic.id, selfChat))

        val thread = host.threads[notes].orEmpty()
        assertEquals(listOf(older.id, sent.id), thread.map { it.id })
        assertEquals(notes, thread.last().peerUserId)
        // A text note keeps the text it was typed with, not the sealed wire.
        assertEquals("my note", thread.last().text)
        assertEquals(ReceiptStatus.Sent, thread.last().receipt)
        assertFalse(thread.last().pendingSync)
        assertNull("no ghost chat under my own id", host.threads[me])
        assertEquals(selfChat, tracker.known)
        assertFalse(sync.isSending(optimistic.id))
        assertTrue(notes in host.persisted)
        assertEquals(listOf(optimistic.id to sent.id), host.handOffs)
    }

    @Test
    fun adoptKeepsLocalMediaAndTranscriptTheServerCopyLacks() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val optimistic = message(peer = notes, text = "Voice message", kind = ChatMessageKind.Voice, receipt = ReceiptStatus.Sending)
            .copy(hasFullMedia = true, transcript = "made while uploading", durationMs = 1_200)
        host.threads[notes] = listOf(optimistic)
        val sent = message(peer = me, text = "Voice message", kind = ChatMessageKind.Voice, at = 1_001)

        assertTrue(sync.adoptSent(sent, optimistic.id, null))

        val note = host.threads[notes]!!.single()
        assertEquals(sent.id, note.id)
        assertTrue(note.hasFullMedia)
        assertEquals("made while uploading", note.transcript)
        assertEquals(1_200, note.durationMs)
    }

    @Test
    fun adoptAfterLocalDeleteReturnsFalse() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val optimistic = message(peer = notes, text = "oops", receipt = ReceiptStatus.Sending)
        host.threads[notes] = listOf(optimistic)
        sync.beginSend(optimistic.id)

        // Deleted while still sending: gone at once.
        sync.removeLocally(optimistic.id)
        assertEquals(emptyList<ChatMessage>(), host.threads[notes])

        val sent = message(peer = me, text = "oops", at = 1_001)
        host.threads[me] = listOf(sent)
        host.purged.clear()

        assertFalse("the caller deletes the server copy", sync.adoptSent(sent, optimistic.id, null))
        assertEquals("the note does not come back", emptyList<ChatMessage>(), host.threads[notes])
        assertNull(host.threads[me])
        assertTrue(sent.id in host.purged)
        assertEquals(setOf(sent.id), host.storedPendingDeletes)
        assertTrue(sync.isDeleted(sent.id))
        // Nor does a history page that lists the server copy before its delete lands.
        assertTrue(sync.absorbHistoryPage(listOf(message(id = sent.id, peer = me)), null).isEmpty())
    }

    @Test
    fun adoptAfterDeleteAllReturnsFalse() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val optimistic = message(peer = notes, receipt = ReceiptStatus.Sending)
        host.threads[notes] = listOf(message(peer = notes, at = 10), optimistic)

        sync.clearLocally()

        assertEquals(emptyList<ChatMessage>(), host.threads[notes])
        assertFalse(sync.adoptSent(message(peer = me), optimistic.id, null))
        assertEquals(emptyList<ChatMessage>(), host.threads[notes])
    }

    @Test
    fun adoptWhileThreadsAreLockedAwayIsNotADelete() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        // The app locked mid-send: threads were dropped from memory, nothing was deleted.
        assertTrue(
            "never deletes the server copy of a note the user did not delete",
            sync.adoptSent(message(peer = me), UUID.randomUUID(), null),
        )
        assertTrue(host.purged.isEmpty())
        assertTrue(host.storedPendingDeletes.isEmpty())
    }

    /** A send landing after the chats locked, or after a sign-out, teaches the tracker nothing (Task 12 carry). */
    @Test
    fun adoptAfterLockOrResetDoesNotRememberTheSelfConversation() {
        val host = FakeHost(me)
        val tracker = SelfConversationTracker()
        val sync = NotesSync(host, tracker)

        val locked = message(peer = notes, receipt = ReceiptStatus.Sending)
        sync.beginSend(locked.id)
        sync.lock()
        host.threadsLoaded = false
        host.threads.clear()
        assertTrue(sync.adoptSent(message(peer = me), locked.id, selfChat))
        assertNull("locked: threads not loaded", tracker.known)

        host.threadsLoaded = true
        val signedOut = message(peer = notes, receipt = ReceiptStatus.Sending)
        host.threads[notes] = listOf(signedOut)
        sync.beginSend(signedOut.id)
        sync.reset()
        sync.adoptSent(message(peer = me), signedOut.id, selfChat)
        assertNull("after a reset", tracker.known)

        val live = message(peer = notes, receipt = ReceiptStatus.Sending)
        host.threads[notes] = listOf(live)
        sync.beginSend(live.id)
        host.currentUserId = null
        sync.adoptSent(message(peer = me), live.id, selfChat)
        assertNull("signed out", tracker.known)
    }

    // ---- Live ----

    /** A note deleted on another device leaves this one; one never held changes nothing (Review Focus 4). */
    @Test
    fun removeRemotelyDropsHeldNotesAndStraysOnly() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val kept = message(peer = notes)
        val stray = message(peer = me, at = 2_000)
        host.threads[notes] = listOf(kept)
        host.threads[me] = listOf(stray)

        assertFalse(sync.removeRemotely(UUID.randomUUID()))
        assertTrue(host.persisted.isEmpty())
        assertTrue(host.purged.isEmpty())

        assertTrue(sync.removeRemotely(stray.id))
        assertNull(host.threads[me])
        assertEquals(listOf(stray.id), host.purged)
        assertTrue(sync.isDeleted(stray.id))
        // A page read before the delete does not bring it back.
        assertTrue(sync.absorbHistoryPage(listOf(message(id = stray.id, peer = me)), null).isEmpty())
    }

    /** A live note is added once, in time order; a deleted one never. */
    @Test
    fun absorbLiveAddsOnceAndNeverADeletedNote() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val later = message(peer = notes, at = 3_000)
        host.threads[notes] = listOf(later)
        val live = message(peer = notes, at = 2_000)

        assertTrue(sync.absorbLive(live, UUID.randomUUID()))
        assertFalse(sync.absorbLive(live, UUID.randomUUID()))
        assertEquals(listOf(live.id, later.id), host.threads[notes]!!.map { it.id })

        val gone = message(peer = notes, at = 4_000)
        sync.removeLocally(gone.id)
        assertFalse(sync.absorbLive(gone, UUID.randomUUID()))
        val deletedSend = UUID.randomUUID()
        sync.removeLocally(deletedSend)
        assertFalse(sync.absorbLive(message(peer = notes, at = 5_000), deletedSend))
        assertEquals(listOf(live.id, later.id), host.threads[notes]!!.map { it.id })
    }

    /** The pending deletes read off the main thread are adopted once; a read on main is not repeated. */
    @Test
    fun storedPendingDeletesReadOffMainAreAdopted() {
        val host = FakeHost(me)
        val owed = UUID.randomUUID()
        host.storedPendingDeletes = setOf(owed)
        host.locked = true
        val sync = NotesSync(host, SelfConversationTracker())
        assertTrue(sync.needsPendingLoad)

        sync.adoptStoredPendingDeletes(setOf(owed))

        assertFalse(sync.needsPendingLoad)
        // The store stays locked: the adopted set answers without another read.
        assertTrue(sync.isDeleted(owed))
        assertEquals(setOf(owed), sync.pendingServerDeletes)
        sync.adoptStoredPendingDeletes(setOf(UUID.randomUUID()))
        assertEquals("a second read is ignored", setOf(owed), sync.pendingServerDeletes)
    }

    /** A note re-added under its server id before the send returned keeps the text that page decoded. */
    @Test
    fun adoptKeepsDecodedRowWhenOptimisticIsGone() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val serverId = UUID.randomUUID()
        val optimisticId = UUID.randomUUID()
        host.threads[notes] = listOf(message(id = serverId, peer = notes, text = "typed"))

        assertTrue(sync.adoptSent(message(id = serverId, peer = me, text = "{\"b\":\"typed\"}"), optimisticId, null))

        assertEquals(listOf("typed"), host.threads[notes]!!.map { it.text })
        // The optimistic id's caches go with it.
        assertEquals(listOf(optimisticId to serverId), host.handOffs)
    }

    // ---- Pending server deletes ----

    @Test
    fun failedServerDeleteStaysPendingFilteredAndRetried() = runTest {
        val host = FakeHost(me)
        host.serverAccepts = false
        val sync = NotesSync(host, SelfConversationTracker())
        val optimistic = message(peer = notes, receipt = ReceiptStatus.Sending)
        host.threads[notes] = listOf(optimistic)
        sync.removeLocally(optimistic.id)
        val sent = message(peer = me, at = 1_001)

        assertFalse(sync.adoptSent(sent, optimistic.id, null))
        // Saved before any network call, so a crash or lock can't lose it.
        assertEquals(setOf(sent.id), host.storedPendingDeletes)
        sync.flushPendingDeletes()
        assertEquals(listOf(sent.id), host.deleteCalls)
        assertEquals("a failed delete stays pending", setOf(sent.id), host.storedPendingDeletes)

        // Next launch: a fresh session reads the sealed store and still hides the note.
        val relaunched = NotesSync(host, SelfConversationTracker())
        assertTrue(relaunched.absorbHistoryPage(listOf(message(id = sent.id, peer = me)), null).isEmpty())
        assertTrue(relaunched.isDeleted(sent.id))

        host.serverAccepts = true
        relaunched.flushPendingDeletes()
        assertEquals(emptySet<UUID>(), host.storedPendingDeletes)
        assertTrue(relaunched.pendingServerDeletes.isEmpty())
        assertTrue("still hidden for the session", relaunched.isDeleted(sent.id))
    }

    @Test
    fun pendingDeletesAreNotWrittenOverWhileTheStoreIsLocked() {
        val host = FakeHost(me)
        val stored = UUID.randomUUID()
        host.locked = true
        val sync = NotesSync(host, SelfConversationTracker())
        val optimistic = message(peer = notes)
        host.threads[notes] = listOf(optimistic)
        sync.removeLocally(optimistic.id)
        val sent = message(peer = me)
        assertFalse(sync.adoptSent(sent, optimistic.id, null))
        assertEquals("nothing written before the store was read", emptySet<UUID>(), host.storedPendingDeletes)

        // Unlocked: what was owed before and what was added meanwhile are both kept.
        host.storedPendingDeletes = setOf(stored)
        host.locked = false
        assertEquals(setOf(stored, sent.id), sync.pendingServerDeletes)
        assertEquals(setOf(stored, sent.id), host.storedPendingDeletes)
    }

    /** The store was read, then the app locked and the send of a note deleted meanwhile landed. */
    @Test
    fun pendingDeleteAddedWhileLockedIsPersistedAfterUnlock() = runTest {
        val host = FakeHost(me)
        host.serverAccepts = false
        val sync = NotesSync(host, SelfConversationTracker())
        val optimistic = message(peer = notes, receipt = ReceiptStatus.Sending)
        host.threads[notes] = listOf(optimistic)
        assertTrue(sync.absorbHistoryPage(emptyList(), null).isEmpty()) // store read
        sync.removeLocally(optimistic.id)

        sync.lock()
        host.locked = true
        host.threads.clear()
        val sent = message(peer = me)
        assertFalse(sync.adoptSent(sent, optimistic.id, null))
        sync.flushPendingDeletes()
        assertEquals("no key: the save could not happen yet", emptySet<UUID>(), host.storedPendingDeletes)

        host.locked = false
        sync.flushPendingDeletes() // the unlock's first flush reads the store

        assertEquals(setOf(sent.id), host.storedPendingDeletes)
        val relaunched = NotesSync(host, SelfConversationTracker())
        assertTrue(relaunched.absorbHistoryPage(listOf(message(id = sent.id, peer = me)), null).isEmpty())
    }

    /** Deleted while sending, then the app locked (threads dropped) before the send landed. */
    @Test
    fun adoptAfterLockForDeletedNoteReturnsFalse() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val optimistic = message(peer = notes, receipt = ReceiptStatus.Sending)
        host.threads[notes] = listOf(optimistic)
        sync.removeLocally(optimistic.id)

        sync.lock()
        host.threads.clear()

        val sent = message(peer = me)
        assertFalse(sync.adoptSent(sent, optimistic.id, null))
        assertEquals(setOf(sent.id), host.storedPendingDeletes)
    }

    @Test
    fun aDeleteAddedDuringAFlushIsTriedInTheSamePass() = runTest {
        val first = UUID.randomUUID()
        val second = UUID.randomUUID()
        lateinit var sync: NotesSync
        val host = object : NotesThreadHost by FakeHost(me) {
            var stored: Set<UUID> = setOf(first)
            val calls = ArrayList<UUID>()
            override fun loadPendingNoteDeletes(): Set<UUID> = stored
            override fun savePendingNoteDeletes(ids: Set<UUID>) {
                stored = ids
            }

            override suspend fun deleteNoteOnServer(messageId: UUID): Boolean {
                calls += messageId
                // The send of another note deleted meanwhile lands while this delete is out.
                if (messageId == first) {
                    val optimistic = UUID.randomUUID()
                    sync.removeLocally(optimistic)
                    sync.adoptSent(ChatMessage(second, me, me, "x", Instant.EPOCH, isMine = true), optimistic, null)
                }
                return true
            }
        }
        sync = NotesSync(host, SelfConversationTracker())

        sync.flushPendingDeletes()

        assertEquals(listOf(first, second), host.calls)
        assertEquals(emptySet<UUID>(), host.stored)
    }

    // ---- Lock and sign-out ----

    @Test
    fun lockKeepsDeletedIdsResetClearsThem() {
        val host = FakeHost(me)
        val tracker = SelfConversationTracker()
        val sync = NotesSync(host, tracker)
        val gone = message(peer = notes)
        host.threads[notes] = listOf(gone)
        sync.removeLocally(gone.id)
        tracker.remember(selfChat)

        sync.lock()

        assertNull(tracker.known)
        assertTrue(sync.absorbHistoryPage(listOf(message(id = gone.id, peer = me)), null).isEmpty())

        sync.reset()

        assertEquals(listOf(gone.id), sync.absorbHistoryPage(listOf(message(id = gone.id, peer = me)), null).map { it.id })
    }

    // ---- Deleting ----

    @Test
    fun removeLocallyPurgesArtifacts() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val keep = message(peer = notes, text = "keep")
        val gone = message(peer = notes, text = "gone", kind = ChatMessageKind.Image, at = 2_000)
        host.threads[notes] = listOf(keep, gone)
        // A half-send parked a stray copy under my own id.
        host.threads[me] = listOf(message(id = gone.id, peer = me))

        sync.removeLocally(gone.id)

        assertEquals(listOf(keep.id), host.threads[notes]!!.map { it.id })
        assertNull(host.threads[me])
        assertEquals(listOf(gone.id), host.purged)
        assertTrue(notes in host.persisted)
        assertTrue(me in host.persisted)
    }

    @Test
    fun removeLocallyOfAMissingNoteWritesNothing() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        host.threads[notes] = listOf(message(peer = notes))
        val missing = UUID.randomUUID()

        sync.removeLocally(missing)

        assertEquals(1, host.threads[notes]!!.size)
        assertEquals(emptyList<UUID>(), host.persisted)
        assertEquals("leftover caches are still scrubbed", listOf(missing), host.purged)
    }

    @Test
    fun clearLocallyEmptiesNotesAndStrays() {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val first = message(peer = notes)
        val second = message(peer = notes, at = 2_000)
        val stray = message(peer = me)
        host.threads[notes] = listOf(first, second)
        host.threads[me] = listOf(stray)

        sync.clearLocally()

        assertEquals(emptyList<ChatMessage>(), host.threads[notes])
        assertNull(host.threads[me])
        assertEquals(setOf(first.id, second.id, stray.id), host.purged.toSet())
        assertTrue(sync.isDeleted(stray.id))
    }

    // ---- Offline delete of a sent note (final review, Important 1) ----

    /**
     * A sent note deleted while its server copy cannot be deleted is owed a server delete: saved in
     * the sealed store, hidden from pages after a restart, and deleted once the retry gets through.
     */
    @Test
    fun anOwedServerDeleteIsPersistedHiddenAndRetried() = runTest {
        val host = FakeHost(me)
        host.serverAccepts = false
        val sync = NotesSync(host, SelfConversationTracker())
        val sent = message(peer = notes)
        host.threads[notes] = listOf(sent)

        sync.owesServerDelete(sent.id)
        sync.removeLocally(sent.id)

        assertEquals(emptyList<ChatMessage>(), host.threads[notes])
        assertEquals(setOf(sent.id), host.storedPendingDeletes)
        assertTrue(sync.isDeleted(sent.id))
        val relaunched = NotesSync(host, SelfConversationTracker())
        assertTrue(relaunched.absorbHistoryPage(listOf(message(id = sent.id, peer = me)), null).isEmpty())
        host.serverAccepts = true
        relaunched.flushPendingDeletes()
        assertEquals(listOf(sent.id), host.deleteCalls)
        assertEquals(emptySet<UUID>(), host.storedPendingDeletes)
    }

    // ---- Text send (moved from SendPipeline) ----

    /** The shared pipeline as the Notes text send sees it; records what was sent and cached. */
    private class FakePipeline : NoteTextPipeline {
        override var lockGeneration = 0L
        var online = true
        val sentWires = ArrayList<String>()
        val cached = HashMap<UUID, String>()
        var answer: ((UUID) -> PostedNote)? = null

        override fun now(): Instant = Instant.ofEpochSecond(5_000)

        override fun canSend(): Boolean = online

        override suspend fun savePlaintext(messageId: UUID, senderUserId: UUID, plaintext: ByteArray) {
            cached[messageId] = plaintext.toString(Charsets.UTF_8)
        }

        override suspend fun deliver(clientId: UUID, wire: String): PostedNote {
            sentWires += wire
            return answer?.invoke(clientId) ?: throw IllegalStateException("offline")
        }
    }

    /** The Notes text send shows the note at once, sends v1 wire (no `"n"`) and adopts the server copy. */
    @Test
    fun sendTextAdoptsTheServerCopyAndSendsNoNoteData() = runTest {
        val host = FakeHost(me)
        val tracker = SelfConversationTracker()
        val sync = NotesSync(host, tracker)
        val pipeline = FakePipeline()
        val serverId = UUID.randomUUID()
        pipeline.answer = { PostedNote(serverId, Instant.ofEpochSecond(5_001), "wire-time", selfChat) }

        sync.sendText("hello", null, null, pipeline)

        assertEquals(listOf(serverId), host.threads[notes]?.map { it.id })
        assertEquals("hello", host.threads[notes]?.single()?.text)
        val wire = pipeline.sentWires.single()
        assertFalse("v1 sends no note data", wire.contains("\"n\""))
        assertEquals("hello", MessageTextPayload.parse(wire).body)
        assertEquals(selfChat, tracker.known)
        assertFalse(sync.isSending(pipeline.cached.keys.single()))
    }

    /** Offline nothing is sent; a failed send keeps the bubble, marked `pendingSync`. */
    @Test
    fun sendTextOfflineStaysLocalAndAFailedSendIsMarked() = runTest {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val pipeline = FakePipeline()
        pipeline.online = false
        sync.sendText("offline", null, null, pipeline)
        assertEquals(1, host.threads[notes]?.size)
        assertTrue(pipeline.sentWires.isEmpty())
        assertFalse(host.threads[notes]!!.single().pendingSync)

        pipeline.online = true
        sync.sendText("fails", null, null, pipeline)
        assertEquals(1, pipeline.sentWires.size)
        val failed = host.threads[notes]!!.last()
        assertTrue(failed.pendingSync)
        assertFalse(sync.isSending(failed.id))
    }

    /** A note deleted while its text send is in flight: not shown, and its server copy is deleted. */
    @Test
    fun sendTextDeletedMeanwhileDeletesTheServerCopy() = runTest {
        val host = FakeHost(me)
        val sync = NotesSync(host, SelfConversationTracker())
        val pipeline = FakePipeline()
        val serverId = UUID.randomUUID()
        pipeline.answer = { clientId ->
            assertTrue(sync.isSending(clientId))
            sync.removeLocally(clientId)
            PostedNote(serverId, Instant.ofEpochSecond(5_001), null, null)
        }

        sync.sendText("gone", null, null, pipeline)

        assertEquals(emptyList<ChatMessage>(), host.threads[notes])
        assertEquals(listOf(serverId), host.deleteCalls)
    }
}
