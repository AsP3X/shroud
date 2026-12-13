package de.corespace.shroud.core.notes

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.net.wire.LinkPreview
import de.corespace.shroud.core.net.wire.MessageReplyReference
import java.time.Instant
import java.util.UUID
import kotlin.coroutines.cancellation.CancellationException

/**
 * What [NotesSync] needs from the messaging state: the threads, saving one, scrubbing a message's
 * local leftovers, the sealed list of server deletes still owed, and the server delete itself
 * (iOS `NotesThreadHost`).
 *
 * Human: Notes live under the local sentinel key ([NotesIdentity.STORE_KEY]); the shared send
 * helpers may park a copy under your own id (the server peer), which [NotesSync] cleans up.
 * Agent: `MessagingNotesHost` implements it over `ThreadStore`; tests use an in-memory fake.
 * Main-confined.
 */
interface NotesThreadHost {
    /** The signed-in user, null when signed out. */
    val currentUserId: UUID?

    /**
     * The threads are in memory and may be written (read from the sealed store, not locked away).
     * While false nothing learned now belongs to the session. Hosts that are always live keep the
     * default.
     */
    val threadsLoaded: Boolean get() = true

    /** The thread stored under [key], empty when there is none. */
    fun messages(key: UUID): List<ChatMessage>

    /**
     * Replaces the thread under [key]. An empty list for any key but Notes drops that key, so no
     * empty ghost chat is left under your own id.
     */
    fun setMessages(key: UUID, messages: List<ChatMessage>)

    /** Saves the thread under [key] to the sealed local store. */
    fun persistThread(key: UUID)

    /** Removes every local artifact of these messages: media, plaintext, annotations, transfers. */
    fun purgeLocalArtifacts(ids: List<UUID>)

    /**
     * An optimistic note became the server's [to]: what was cached under [from] goes, and its
     * transfer ring and UI state (voice playback, transcript disclosure) follow it (Android: media
     * bytes live in the sealed cache, not in the bubble).
     */
    fun handOff(from: UUID, to: UUID)

    /**
     * Server ids of notes whose server copy still has to be deleted, from the sealed store. Null
     * while the store is locked or unreadable — never an empty set that a later save would write
     * over the stored ids with.
     */
    fun loadPendingNoteDeletes(): Set<UUID>?

    /** Saves those ids to the sealed store (a no-op while it is locked). */
    fun savePendingNoteDeletes(ids: Set<UUID>)

    /**
     * Deletes a note's server copy for me (`DELETE /messages/{id}?scope=me`). Returns true once the
     * server no longer has it (a 404 included); false to try again later.
     */
    suspend fun deleteNoteOnServer(messageId: UUID): Boolean
}

/**
 * What the Notes text send needs from the shared send pipeline (`SendPipeline`): sealing and posting
 * the wire to the self conversation, the plaintext cache, and whether a send can go now (iOS puts
 * the same members on `NotesThreadHost`).
 *
 * Agent: Main-confined. Network only in [deliver].
 */
interface NoteTextPipeline {
    /** Changes on every lock; a send that sees it change leaves the threads alone. */
    val lockGeneration: Long

    /** Now, for the optimistic bubble's time. */
    fun now(): Instant

    /** Online and signed in with keys: a note can go to the server now. */
    fun canSend(): Boolean

    /** Caches the plaintext to be sealed under the note's id, as a decode would. */
    suspend fun savePlaintext(messageId: UUID, senderUserId: UUID, plaintext: ByteArray)

    /**
     * Seals [wire] to my own identity and posts it to the self conversation under [clientId] through
     * the shared text pipeline. Returns what the server stored. Throws when it did not go.
     */
    suspend fun deliver(clientId: UUID, wire: String): PostedNote
}

/** A text note as the server stored it: its id and time, and the self conversation it landed in. */
data class PostedNote(val id: UUID, val createdAt: Instant, val createdAtWire: String?, val conversationId: UUID?)

/**
 * Keeps the local Notes thread in step with the server's self conversation (iOS `NotesSync`).
 *
 * Human: History pages come in re-keyed under the Notes key with legacy to-do markers removed; a
 * sent note replaces its optimistic bubble; a delete takes the note (and any stray copy under your
 * own id) off this device. A note deleted here stays deleted for the rest of the session, even
 * when its send lands afterwards or a history page read before the delete lists it. A note deleted
 * while it was sending has its server copy deleted once the send lands; until that delete succeeds
 * its server id is kept in the sealed store, filtered out of every history page, and retried
 * ([flushPendingDeletes]).
 * Agent: Deleted ids are session memory ([reset] on sign-out / wipe, kept across a [lock]);
 * pending server deletes persist through the host. Network only through
 * [NotesThreadHost.deleteNoteOnServer]. Main-confined.
 */
class NotesSync(private val host: NotesThreadHost, val tracker: SelfConversationTracker) {
    /** Notes deleted this session (here, or on another device of mine), by client and server id. */
    private val deletedIds = HashSet<UUID>()

    /** Optimistic ids of notes whose send is in flight (their bubble may already look sent). */
    private val sendingIds = HashSet<UUID>()

    /** Server ids whose server copy still has to be deleted (mirrors the sealed store). */
    private val pendingDeletes = LinkedHashSet<UUID>()

    /** The sealed store was read into [pendingDeletes]; nothing is written before that. */
    private var pendingLoaded = false

    /** A retry pass is running; a second caller returns (the running pass picks up new ids). */
    private var flushingDeletes = false

    /** Bumped by [reset], so a retry pass in flight stops touching the next account's state. */
    private var generation = 0L

    // ---- History ----

    /**
     * A decoded page of the self conversation, ready to merge into the Notes thread.
     *
     * Human: Re-keys each note under the Notes key (legacy to-dos read as text) and leaves out notes
     * deleted here, or still owed a server delete: a page read before the server's delete committed
     * must not bring one back. Decoding already cached their plaintext again, so that is purged.
     * Agent: Only for freshly decoded server messages ([NoteCodec.fromServer] resets local state).
     * CALLS host.purgeLocalArtifacts for dropped ids; remembers [conversationId].
     */
    fun absorbHistoryPage(page: List<ChatMessage>, conversationId: UUID?): List<ChatMessage> {
        conversationId?.let(tracker::remember)
        loadPendingIfNeeded()
        val dropped = page.filter { it.id in deletedIds || it.id in pendingDeletes }.map { it.id }
        if (dropped.isNotEmpty()) host.purgeLocalArtifacts(dropped)
        val hidden = dropped.toHashSet()
        return page.filter { it.id !in hidden }.map(NoteCodec::fromServer)
    }

    // ---- Sending ----

    /** Marks a note's send as in flight, so deleting it meanwhile skips the server. */
    fun beginSend(optimisticId: UUID) {
        sendingIds += optimisticId
    }

    /** The send ended without [adoptSent] (it failed); the note stays on this device as it is. */
    fun endSend(optimisticId: UUID) {
        sendingIds -= optimisticId
    }

    /** Whether a send for this optimistic note is still in flight. */
    fun isSending(id: UUID): Boolean = id in sendingIds

    /**
     * Runs one Notes send marked in flight ([beginSend]), so deleting the note meanwhile skips the
     * server and its send deletes the server copy instead; the mark ends with [block], whatever it
     * returns or throws. Every Notes sender (text, photo, video, voice, file) goes through here.
     */
    suspend fun <T> trackingSend(optimisticId: UUID, block: suspend () -> T): T {
        beginSend(optimisticId)
        try {
            return block()
        } finally {
            endSend(optimisticId)
        }
    }

    /**
     * [adoptSent], then, for a note deleted while it was sending, the server delete it owes (Notes have
     * no one else, so `scope=me`): `adoptSent` saved its id as a pending delete first, so a failed
     * delete stays owed and is retried on reconnect and beside the next Notes load. Returns whether
     * the note was kept.
     */
    suspend fun adoptSentSettling(sent: ChatMessage, optimisticId: UUID, conversationId: UUID?): Boolean {
        if (adoptSent(sent, optimisticId, conversationId)) return true
        flushPendingDeletes()
        return false
    }

    /**
     * A text note: shown at once, sent to the self conversation when it can go, and re-keyed to the
     * server's id in the Notes thread. A note that cannot go now stays local; one whose send failed
     * is marked `pendingSync` (iOS parity).
     *
     * Human: The wire is the ordinary text envelope plus the codec's note data (none in v1).
     * Agent: The single Notes text send. WRITES the Notes thread (host) and the plaintext cache
     * ([pipeline]); network only through [NoteTextPipeline.deliver].
     */
    suspend fun sendText(
        text: String,
        replyTo: MessageReplyReference?,
        linkPreview: LinkPreview?,
        pipeline: NoteTextPipeline,
    ) {
        val key = NotesIdentity.STORE_KEY
        val me = host.currentUserId ?: key
        val noteWire = NoteCodec.textWire(text, replyTo, linkPreview)
        val message = ChatMessage(
            id = UUID.randomUUID(),
            peerUserId = key,
            senderUserId = me,
            text = text,
            createdAt = pipeline.now(),
            isMine = true,
            receipt = ReceiptStatus.Sent,
            replyTo = replyTo,
            linkPreview = noteWire.sealedPreview,
        )
        val generation = pipeline.lockGeneration
        host.setMessages(key, host.messages(key) + message)
        pipeline.savePlaintext(message.id, me, noteWire.wire.toByteArray(Charsets.UTF_8))
        if (pipeline.lockGeneration != generation) return
        host.persistThread(key)

        // Multi-device: sealed to our own identity and sent to the self conversation.
        if (!pipeline.canSend()) return
        try {
            trackingSend(message.id) {
                val posted = pipeline.deliver(message.id, noteWire.wire)
                // Re-keyed to the server's id inside Notes: the plaintext is stored under it, and
                // delete and the next reload match on it.
                val sent = message.copy(id = posted.id, createdAt = posted.createdAt, createdAtWire = posted.createdAtWire)
                adoptSentSettling(sent, message.id, posted.conversationId)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            if (pipeline.lockGeneration != generation) return
            val thread = host.messages(key)
            if (thread.none { it.id == message.id }) return
            host.setMessages(key, thread.map { if (it.id == message.id) it.copy(pendingSync = true) else it })
            host.persistThread(key)
        }
    }

    /**
     * Replaces the optimistic note by the server copy; returns false (and the caller deletes the
     * server copy, [flushPendingDeletes]) when it was deleted meanwhile.
     *
     * Human: The sent copy takes the server's id and time; what only this device has (the text as
     * typed, the poster, a transcript made while uploading) carries over. Any copy the send helper
     * parked under your own id goes. Only an explicit delete counts as "deleted meanwhile": a
     * thread missing because the app locked is not one, so the deleted set is checked first.
     * Agent: WRITES the Notes thread and the stray `me` thread; CALLS host.persistThread and
     * host.handOff. Remembers [conversationId] only for a send begun this session while the threads
     * are loaded ([isLive]). On false, records `sent.id` as deleted, saves it as a pending server delete
     * (before any suspension, so it survives a crash or lock) and purges both ids' artifacts.
     */
    fun adoptSent(sent: ChatMessage, optimisticId: UUID, conversationId: UUID?): Boolean {
        // A send that outlived a lock or a sign-out (its id is gone from the in-flight set then)
        // teaches the tracker nothing: the self conversation is per unlocked session.
        val learns = optimisticId in sendingIds && isLive()
        sendingIds -= optimisticId
        if (learns) conversationId?.let(tracker::remember)
        val ids = setOf(optimisticId, sent.id)
        dropStrays(ids)

        // Checked before anything about the thread: a lock drops threads, not deletes.
        if (optimisticId in deletedIds || sent.id in deletedIds) {
            deletedIds += sent.id
            addPendingDelete(sent.id)
            val thread = host.messages(NotesIdentity.STORE_KEY)
            val kept = thread.filter { it.id !in ids }
            if (kept.size != thread.size) {
                host.setMessages(NotesIdentity.STORE_KEY, kept)
                host.persistThread(NotesIdentity.STORE_KEY)
            }
            host.purgeLocalArtifacts(ids.toList())
            return false
        }

        val thread = host.messages(NotesIdentity.STORE_KEY)
        val optimistic = thread.firstOrNull { it.id == optimisticId }
        if (optimistic == null) {
            // Not in memory (locked meanwhile): the next history page brings the server copy.
            // Already there under the server id (a page or live event won the race): that row was
            // decoded from the server and keeps its text; the send result never replaces it, but
            // what was cached under the optimistic id goes with it. Locked: nothing is touched.
            if (optimisticId != sent.id && thread.any { it.id == sent.id }) host.handOff(optimisticId, sent.id)
            return true
        }
        val adopted = merged(sent, optimistic)
        var placed = false
        val next = thread.mapNotNull { message ->
            when {
                message.id !in ids -> message
                placed -> null
                else -> {
                    placed = true
                    adopted
                }
            }
        }.sortedBy { it.createdAt }
        host.setMessages(NotesIdentity.STORE_KEY, next)
        if (optimisticId != sent.id) host.handOff(optimisticId, sent.id)
        host.persistThread(NotesIdentity.STORE_KEY)
        return true
    }

    // ---- Deleting ----

    /**
     * Deletes one note from this device: the Notes thread and any stray copy under `me`, and every
     * local artifact. It stays deleted for the session (pages, a send landing late).
     *
     * Agent: WRITES and persists only threads that held [messageId]; always CALLS
     * host.purgeLocalArtifacts (a half-deleted media note may have left caches). No network.
     */
    fun removeLocally(messageId: UUID) {
        deletedIds += messageId
        val thread = host.messages(NotesIdentity.STORE_KEY)
        val kept = thread.filter { it.id != messageId }
        if (kept.size != thread.size) {
            host.setMessages(NotesIdentity.STORE_KEY, kept)
            host.persistThread(NotesIdentity.STORE_KEY)
        }
        dropStrays(setOf(messageId))
        host.purgeLocalArtifacts(listOf(messageId))
    }

    /**
     * A sent note deleted here while its server copy could not be deleted (offline, signed out, or the
     * request failed): its id is kept as a server delete still owed, in memory and in the sealed
     * store, so it stays hidden from history pages and live events across restarts and is retried by
     * [flushPendingDeletes] (reconnect, start, beside a Notes load).
     *
     * Agent: Call before [removeLocally]. WRITES the sealed store through the host. No network.
     */
    fun owesServerDelete(id: UUID) {
        deletedIds += id
        addPendingDelete(id)
    }

    /**
     * A note deleted on another device of mine (`message.deleted`, scope `me`). Returns whether this
     * device held it; one it never had changes nothing (Review Focus 4).
     *
     * Human: The id is remembered as deleted either way, so a history page read before the delete
     * cannot bring it back.
     * Agent: When held, same as [removeLocally] (WRITES threads, CALLS persist + purge); when not,
     * no host write at all. No network: the server copy is already gone.
     */
    fun removeRemotely(messageId: UUID): Boolean {
        deletedIds += messageId
        val inNotes = host.messages(NotesIdentity.STORE_KEY).any { it.id == messageId }
        val me = host.currentUserId
        val stray = me != null && !NotesIdentity.isNotes(me) && host.messages(me).any { it.id == messageId }
        if (!inNotes && !stray) return false
        removeLocally(messageId)
        return true
    }

    // ---- Live notes ----

    /**
     * Adds a live note (from another device, or the echo of a send from here) to the Notes thread.
     * Returns whether the thread changed.
     *
     * Human: Shows once (Review Focus 5): a note already there by id is left as it is, and the echo
     * of a send still in flight here is left to [adoptSent], which swaps the bubble in place when the
     * send's response lands. A deleted note is never added.
     * Agent: [clientMessageId] is the echo's client id (our optimistic id for sends from here).
     * WRITES the Notes thread and CALLS host.persistThread only on a change.
     */
    fun absorbLive(note: ChatMessage, clientMessageId: UUID): Boolean {
        if (isDeleted(note.id) || isDeleted(clientMessageId)) return false
        val thread = host.messages(NotesIdentity.STORE_KEY)
        if (thread.any { it.id == note.id }) return false
        if (clientMessageId in sendingIds && thread.any { it.id == clientMessageId }) return false
        host.setMessages(NotesIdentity.STORE_KEY, (thread + note).sortedBy { it.createdAt })
        host.persistThread(NotesIdentity.STORE_KEY)
        return true
    }

    /**
     * Whether what is learned now belongs to the session: signed in (as [me], when given) with the
     * threads loaded. `NotesIngest` and [adoptSent] check it before remembering the self conversation.
     */
    fun isLive(me: UUID? = null): Boolean {
        val current = host.currentUserId ?: return false
        return host.threadsLoaded && (me == null || me == current)
    }

    /**
     * Empties Notes on this device (after "Delete All Notes"), strays under `me` included. Notes
     * still sending count as deleted, so their send deletes its server copy on landing.
     *
     * Agent: WRITES threads, CALLS host.persistThread + host.purgeLocalArtifacts. No network.
     */
    fun clearLocally() {
        val ids = host.messages(NotesIdentity.STORE_KEY).map { it.id }
        deletedIds += ids
        host.setMessages(NotesIdentity.STORE_KEY, emptyList())
        host.persistThread(NotesIdentity.STORE_KEY)
        val purged = ids.toMutableList()
        val me = host.currentUserId
        if (me != null && !NotesIdentity.isNotes(me)) {
            val stray = host.messages(me).map { it.id }
            if (stray.isNotEmpty()) {
                deletedIds += stray
                host.setMessages(me, emptyList())
                host.persistThread(me)
                purged += stray
            }
        }
        if (purged.isNotEmpty()) host.purgeLocalArtifacts(purged)
    }

    /**
     * Whether a note was deleted this session, or its server copy is still owed a delete. The live
     * path (NotesIngest) checks it so a deleted note never comes back through a socket event.
     */
    fun isDeleted(id: UUID): Boolean {
        loadPendingIfNeeded()
        return id in deletedIds || id in pendingDeletes
    }

    // ---- Lock and sign-out ----

    /**
     * The app locked: the self conversation id is forgotten (memory only per unlocked session), but
     * deleted and pending ids stay, so a send landing after the unlock still deletes its server copy.
     *
     * Agent: The store's key goes with the lock, so saves are no-ops until the unlock; the store is
     * marked unread, and the next read merges what was added meanwhile and saves it.
     */
    fun lock() {
        tracker.forget()
        pendingLoaded = false
    }

    /**
     * Forgets the session: deleted ids, sends in flight, pending deletes in memory and the self
     * conversation. Called on sign-out and wipe so nothing crosses accounts; the sealed store
     * itself goes with the account's local data.
     */
    fun reset() {
        deletedIds.clear()
        sendingIds.clear()
        pendingDeletes.clear()
        pendingLoaded = false
        flushingDeletes = false
        generation++
        tracker.forget()
    }

    // ---- Pending server deletes ----

    /** The sealed store's pending deletes have not been read yet (or must be read again after a lock). */
    val needsPendingLoad: Boolean get() = !pendingLoaded

    /**
     * The pending deletes the caller read off the main thread (Android: the store's read waits for its
     * queued writes, and [isDeleted] runs for every live event). Merged as a read on main would be;
     * ignored once the store was read.
     */
    fun adoptStoredPendingDeletes(stored: Set<UUID>) {
        if (pendingLoaded) return
        mergeStored(stored)
    }

    /** Server ids whose server copy still has to be deleted (the store is read first when it can be). */
    val pendingServerDeletes: Set<UUID>
        get() {
            loadPendingIfNeeded()
            return pendingDeletes.toSet()
        }

    /**
     * Retries every pending server delete; a success (404 included) drops the id for good.
     *
     * Human: Called right after a send lands for a note deleted meanwhile, on start, when
     * connectivity returns, and beside (not in front of) a Notes history load. A failure keeps the
     * id for the next trigger. An id added while a pass runs is tried in the same pass. A deleted id
     * stays hidden for the rest of the session.
     * Agent: CALLS host.deleteNoteOnServer per id, one at a time; WRITES the sealed store.
     */
    suspend fun flushPendingDeletes() {
        loadPendingIfNeeded()
        if (flushingDeletes || pendingDeletes.isEmpty()) return
        flushingDeletes = true
        val started = generation
        try {
            val tried = HashSet<UUID>()
            while (true) {
                val next = pendingDeletes.filter { it !in tried }.sortedBy { it.toString() }
                if (next.isEmpty()) break
                for (id in next) {
                    tried += id
                    val deleted = host.deleteNoteOnServer(id)
                    if (generation != started) return
                    if (!deleted) continue
                    // Still hidden for the session: a page read before this delete committed lists it.
                    deletedIds += id
                    if (pendingDeletes.remove(id)) savePending()
                }
            }
        } finally {
            if (generation == started) flushingDeletes = false
        }
    }

    /** Records a server copy to delete, in memory and in the sealed store. */
    private fun addPendingDelete(id: UUID) {
        loadPendingIfNeeded()
        if (pendingDeletes.add(id)) savePending()
    }

    /** Reads the sealed store once it can be read, merging what was added while it could not. */
    private fun loadPendingIfNeeded() {
        if (pendingLoaded) return
        mergeStored(host.loadPendingNoteDeletes() ?: return)
    }

    /** Takes the stored ids in, keeping (and saving) what was added while the store could not be read. */
    private fun mergeStored(stored: Set<UUID>) {
        pendingLoaded = true
        val before = pendingDeletes.toSet()
        pendingDeletes += stored
        if (before.any { it !in stored }) host.savePendingNoteDeletes(pendingDeletes.toSet())
    }

    /** Saves the pending set; never before the store was read (that would drop stored ids). */
    private fun savePending() {
        loadPendingIfNeeded()
        if (pendingLoaded) host.savePendingNoteDeletes(pendingDeletes.toSet())
    }

    /** Removes copies of [ids] the send helpers parked under your own id (the server peer). */
    private fun dropStrays(ids: Set<UUID>) {
        val me = host.currentUserId ?: return
        if (NotesIdentity.isNotes(me)) return
        val stray = host.messages(me)
        val kept = stray.filter { it.id !in ids }
        if (kept.size == stray.size) return
        host.setMessages(me, kept)
        host.persistThread(me)
    }

    private companion object {
        /**
         * The server copy as a note, keeping what only the optimistic bubble had: the text as typed
         * (a text send result may carry the sealed wire), and media metadata the result lacks.
         */
        fun merged(sent: ChatMessage, optimistic: ChatMessage): ChatMessage {
            val note = NoteCodec.fromServer(sent)
            return note.copy(
                text = if (note.kind == ChatMessageKind.Text) optimistic.text else note.text,
                hasFullMedia = note.hasFullMedia || optimistic.hasFullMedia,
                replyTo = note.replyTo ?: optimistic.replyTo,
                linkPreview = note.linkPreview ?: optimistic.linkPreview,
                imageWidth = note.imageWidth ?: optimistic.imageWidth,
                imageHeight = note.imageHeight ?: optimistic.imageHeight,
                posterJpeg = note.posterJpeg ?: optimistic.posterJpeg,
                previewJpeg = note.previewJpeg ?: optimistic.previewJpeg,
                mediaByteCount = note.mediaByteCount ?: optimistic.mediaByteCount,
                fileName = note.fileName ?: optimistic.fileName,
                pageCount = note.pageCount ?: optimistic.pageCount,
                audioTitle = note.audioTitle ?: optimistic.audioTitle,
                audioArtist = note.audioArtist ?: optimistic.audioArtist,
                durationMs = note.durationMs ?: optimistic.durationMs,
                voiceWaveform = note.voiceWaveform ?: optimistic.voiceWaveform,
                voiceTake = note.voiceTake ?: optimistic.voiceTake,
                transcript = note.transcript ?: optimistic.transcript,
            )
        }
    }
}
