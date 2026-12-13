import Foundation

/// What `NotesSync` needs from the messaging controller: the threads, saving one, and scrubbing
/// a message's local leftovers.
///
/// Human: Notes live under the local sentinel key (`NotesIdentity.storeKey`); the shared send
/// helpers may park a copy under your own id (the server peer), which this module cleans up.
/// Agent: `MessagingController` conforms; tests use an in-memory fake.
@MainActor
protocol NotesThreadHost: AnyObject {
    /// The signed-in user, nil when signed out.
    var currentUserID: UUID? { get }
    /// The thread stored under `key`, empty when there is none.
    func messages(for key: UUID) -> [MessagingController.ChatMessage]
    /// Replaces the thread under `key`. An empty list for any key but Notes drops that key, so
    /// no empty ghost chat is left under your own id.
    func setMessages(_ messages: [MessagingController.ChatMessage], for key: UUID)
    /// Saves the thread under `key` to the sealed local store.
    func persistThread(_ key: UUID)
    /// Removes every local artifact of these messages: media, plaintext, decode cache, transfers.
    func purgeLocalArtifacts(messageIDs: [UUID])
    /// Server ids of notes whose server copy still has to be deleted, from the sealed store.
    /// Nil while the store is locked or unreadable (never an empty set that would overwrite it).
    func loadPendingNoteDeletes() -> Set<UUID>?
    /// Saves those ids to the sealed store.
    func savePendingNoteDeletes(_ ids: Set<UUID>)
    /// Deletes a note's server copy for me (`scope=me`). RETURNS true once the server no longer
    /// has it (a 404 included); false to try again later.
    func deleteNoteOnServer(messageID: UUID) async -> Bool
}

/// Keeps the local Notes thread in step with the server's self conversation.
///
/// Human: History pages come in re-keyed under the Notes key with legacy to-do markers removed;
/// a sent note replaces its optimistic bubble; a delete takes the note (and any stray copy under
/// your own id) off this device. A note deleted here stays deleted for the rest of the session,
/// even when its send lands afterwards or a history page read before the delete lists it.
/// A note deleted while it was sending has its server copy deleted once the send lands; until
/// that delete succeeds its id is kept in the sealed store, filtered out of every history page,
/// and retried (`flushPendingDeletes`).
/// Agent: Deleted ids are session memory (`reset()` on sign-out / account change, kept across a
/// lock); pending server deletes persist via the host. Network only through
/// `host.deleteNoteOnServer`.
@MainActor
final class NotesSync {
    private weak var host: NotesThreadHost?
    /// The remembered self conversation (learned from pages and sends).
    let tracker: SelfConversationTracker
    /// Notes deleted this session (here, or on another device of mine), by client and server id.
    private var deletedIDs: Set<UUID> = []
    /// Optimistic ids of notes whose send is in flight (their bubble may still look sent).
    private var sendingIDs: Set<UUID> = []
    /// Server ids whose server copy still has to be deleted (mirrors the sealed store).
    private var pendingDeletes: Set<UUID> = []
    /// The sealed store was read into `pendingDeletes`; nothing is written before that.
    private var pendingLoaded = false
    /// A retry pass is running; a second call waits for the next trigger.
    private var flushingDeletes = false
    /// Bumped by `reset()`, so a retry pass in flight stops touching the next account's state.
    private var generation = 0

    init(host: NotesThreadHost, tracker: SelfConversationTracker) {
        self.host = host
        self.tracker = tracker
    }

    // MARK: - History

    /// A decoded page of the self conversation, ready to merge into the Notes thread.
    ///
    /// Human: Re-keys each note under the Notes key (legacy to-dos read as text) and leaves out
    /// notes deleted here this session: a page read before the server's delete committed must
    /// not bring one back. Decoding already cached their plaintext again, so that is purged.
    /// Agent: Only for freshly decoded server messages (`NoteCodec.fromServer` resets local
    /// state). CALLS host.purgeLocalArtifacts for dropped ids; remembers `conversationID`.
    func absorbHistoryPage(
        _ page: [MessagingController.ChatMessage],
        conversationID: UUID?
    ) -> [MessagingController.ChatMessage] {
        if let conversationID { tracker.remember(conversationID) }
        loadPendingIfNeeded()
        let hidden = deletedIDs.union(pendingDeletes)
        let dropped = page.filter { hidden.contains($0.id) }.map(\.id)
        if !dropped.isEmpty { host?.purgeLocalArtifacts(messageIDs: dropped) }
        return page.filter { !hidden.contains($0.id) }.map(NoteCodec.fromServer)
    }

    // MARK: - Sending

    /// Marks a note's send as in flight, so deleting it meanwhile skips the server.
    func beginSend(optimisticID: UUID) {
        sendingIDs.insert(optimisticID)
    }

    /// The send failed; the note stays on this device as it was.
    func endSend(optimisticID: UUID) {
        sendingIDs.remove(optimisticID)
    }

    /// Whether a send for this optimistic note is still in flight.
    func isSending(_ id: UUID) -> Bool {
        sendingIDs.contains(id)
    }

    /// Replaces the optimistic note by the server copy; returns false (and the caller deletes the server copy) when it was deleted meanwhile.
    ///
    /// Human: The sent copy takes the server's id and time; what only this device has (the text
    /// as typed, loaded media bytes, a transcript made while uploading) carries over. Any copy
    /// the send helper parked under your own id goes. Only an explicit delete counts as
    /// "deleted meanwhile": a thread missing because the app locked is not one.
    /// Agent: WRITES the Notes thread and the stray `me` thread; CALLS host.persistThread.
    /// On false, records `sent.id` as deleted, saves it as a pending server delete (before any
    /// await, so it survives a crash or lock) and purges both ids' artifacts.
    func adoptSent(
        _ sent: MessagingController.ChatMessage,
        optimisticID: UUID,
        conversationID: UUID?
    ) -> Bool {
        sendingIDs.remove(optimisticID)
        if let conversationID { tracker.remember(conversationID) }
        guard let host else { return true }
        let ids: Set<UUID> = [optimisticID, sent.id]
        dropStrays(ids)

        // Checked before anything about the thread: a lock drops threads, not deletes.
        if deletedIDs.contains(optimisticID) || deletedIDs.contains(sent.id) {
            deletedIDs.insert(sent.id)
            addPendingDelete(sent.id)
            let thread = host.messages(for: NotesIdentity.storeKey)
            let kept = thread.filter { !ids.contains($0.id) }
            if kept.count != thread.count {
                host.setMessages(kept, for: NotesIdentity.storeKey)
                host.persistThread(NotesIdentity.storeKey)
            }
            host.purgeLocalArtifacts(messageIDs: Array(ids))
            return false
        }

        var thread = host.messages(for: NotesIdentity.storeKey)
        guard let optimistic = thread.first(where: { $0.id == optimisticID }) else {
            // Not in memory (locked meanwhile): the next history page brings the server copy.
            // Already there under the server id (a page or live event won the race): that row
            // was decoded from the server and keeps its text; the sealed wire never replaces it.
            return true
        }
        let adopted = Self.merged(sent: sent, optimistic: optimistic)
        if let index = thread.firstIndex(where: { ids.contains($0.id) }) {
            thread[index] = adopted
        }
        var seen = false
        thread.removeAll { message in
            guard ids.contains(message.id) else { return false }
            defer { seen = true }
            return seen
        }
        thread.sort { $0.createdAt < $1.createdAt }
        host.setMessages(thread, for: NotesIdentity.storeKey)
        host.persistThread(NotesIdentity.storeKey)
        return true
    }

    /// The server copy as a note, keeping what only the optimistic bubble had.
    private static func merged(
        sent: MessagingController.ChatMessage,
        optimistic: MessagingController.ChatMessage
    ) -> MessagingController.ChatMessage {
        var note = NoteCodec.fromServer(sent)
        // The text helpers return the sealed wire as `text`; the note shows what was typed.
        if note.kind == .text { note.text = optimistic.text }
        if note.replyTo == nil { note.replyTo = optimistic.replyTo }
        if note.linkPreview == nil { note.linkPreview = optimistic.linkPreview }
        if note.imageData == nil { note.imageData = optimistic.imageData }
        if note.previewData == nil { note.previewData = optimistic.previewData }
        if note.videoData == nil { note.videoData = optimistic.videoData }
        if note.voiceData == nil { note.voiceData = optimistic.voiceData }
        if note.voiceWaveform == nil { note.voiceWaveform = optimistic.voiceWaveform }
        if note.voiceDurationMs == nil { note.voiceDurationMs = optimistic.voiceDurationMs }
        if note.transcript == nil { note.transcript = optimistic.transcript }
        if note.imageWidth == nil { note.imageWidth = optimistic.imageWidth }
        if note.imageHeight == nil { note.imageHeight = optimistic.imageHeight }
        if note.mediaByteCount == nil { note.mediaByteCount = optimistic.mediaByteCount }
        if note.voiceTake == nil { note.voiceTake = optimistic.voiceTake }
        return note
    }

    // MARK: - Deleting

    /// Deletes one note from this device: the Notes thread and any stray copy under `me`, and
    /// every local artifact. It stays deleted for the session (pages, a send landing late).
    ///
    /// Agent: WRITES threads, CALLS host.persistThread + host.purgeLocalArtifacts. No network.
    func removeLocally(messageID: UUID) {
        deletedIDs.insert(messageID)
        guard let host else { return }
        let thread = host.messages(for: NotesIdentity.storeKey)
        let kept = thread.filter { $0.id != messageID }
        if kept.count != thread.count {
            host.setMessages(kept, for: NotesIdentity.storeKey)
            host.persistThread(NotesIdentity.storeKey)
        }
        dropStrays([messageID])
        host.purgeLocalArtifacts(messageIDs: [messageID])
    }

    /// A note deleted on another device of mine (`message.deleted`, scope `me`). RETURNS whether
    /// this device held it; one it never had changes nothing (Review Focus 4).
    ///
    /// Human: The id is remembered as deleted either way, so a history page read before the
    /// delete cannot bring it back.
    /// Agent: When held, same as `removeLocally` (WRITES threads, CALLS persist + purge); when
    /// not, no host call at all. No network: the server copy is already gone.
    @discardableResult
    func removeRemotely(messageID: UUID) -> Bool {
        deletedIDs.insert(messageID)
        guard let host else { return false }
        let inNotes = host.messages(for: NotesIdentity.storeKey).contains { $0.id == messageID }
        let stray: Bool = {
            guard let me = host.currentUserID, !NotesIdentity.isNotes(me) else { return false }
            return host.messages(for: me).contains { $0.id == messageID }
        }()
        guard inNotes || stray else { return false }
        removeLocally(messageID: messageID)
        return true
    }

    /// Whether a note was deleted (on this device, or on another one) this session, or its
    /// server copy is still owed a delete. The live path checks it so a deleted note never
    /// comes back through a socket event.
    func isDeleted(_ id: UUID) -> Bool {
        loadPendingIfNeeded()
        return deletedIDs.contains(id) || pendingDeletes.contains(id)
    }

    // MARK: - Live notes

    /// Adds a live note (from another device, or the echo of a send from here) to the Notes
    /// thread. RETURNS whether the thread changed.
    ///
    /// Human: Shows once (Review Focus 5): a note already there by id is left as it is, and the
    /// echo of a send still in flight here is left to `adoptSent`, which swaps the bubble in
    /// place when the send's response lands. A deleted note is never added.
    /// Agent: `clientMessageID` is the echo's client id (our optimistic id for sends from
    /// here). WRITES the Notes thread and CALLS host.persistThread only on a change.
    @discardableResult
    func absorbLive(_ note: MessagingController.ChatMessage, clientMessageID: UUID) -> Bool {
        guard let host, !isDeleted(note.id), !isDeleted(clientMessageID) else { return false }
        var thread = host.messages(for: NotesIdentity.storeKey)
        guard !thread.contains(where: { $0.id == note.id }) else { return false }
        if sendingIDs.contains(clientMessageID), thread.contains(where: { $0.id == clientMessageID }) {
            return false
        }
        thread.append(note)
        thread.sort { $0.createdAt < $1.createdAt }
        host.setMessages(thread, for: NotesIdentity.storeKey)
        host.persistThread(NotesIdentity.storeKey)
        return true
    }

    /// Empties Notes on this device (after "Delete All Notes"), strays under `me` included.
    /// Notes still sending count as deleted, so their send deletes its server copy on landing.
    ///
    /// Agent: WRITES threads, CALLS host.persistThread + host.purgeLocalArtifacts. No network.
    func clearLocally() {
        guard let host else { return }
        let ids = host.messages(for: NotesIdentity.storeKey).map(\.id)
        deletedIDs.formUnion(ids)
        host.setMessages([], for: NotesIdentity.storeKey)
        host.persistThread(NotesIdentity.storeKey)
        var purged = ids
        if let me = host.currentUserID, !NotesIdentity.isNotes(me) {
            let stray = host.messages(for: me).map(\.id)
            if !stray.isEmpty {
                host.setMessages([], for: me)
                host.persistThread(me)
                purged += stray
            }
        }
        if !purged.isEmpty { host.purgeLocalArtifacts(messageIDs: purged) }
    }

    /// The app locked: the self conversation id is forgotten (memory-only per unlocked session),
    /// but deleted ids stay, so a send landing after the unlock still deletes its server copy.
    ///
    /// Agent: The history key goes with the lock, so saves are no-ops until the unlock; the store
    /// is marked unread, and the next read merges what was added meanwhile and saves it.
    func lock() {
        tracker.forget()
        pendingLoaded = false
    }

    /// Forgets the session: deleted ids, sends in flight, pending deletes in memory and the self
    /// conversation. Called on sign-out and account change so nothing crosses accounts; the
    /// sealed store itself goes with the account's local data.
    func reset() {
        deletedIDs.removeAll()
        sendingIDs.removeAll()
        pendingDeletes.removeAll()
        pendingLoaded = false
        flushingDeletes = false
        generation += 1
        tracker.forget()
    }

    // MARK: - Pending server deletes

    /// Server ids whose server copy still has to be deleted (store read first when it can be).
    var pendingServerDeletes: Set<UUID> {
        loadPendingIfNeeded()
        return pendingDeletes
    }

    /// Retries every pending server delete; a success (404 included) drops the id for good.
    ///
    /// Human: Called right after a send lands for a note deleted meanwhile, when connectivity
    /// returns, and before a Notes history load. A failure keeps the id for the next trigger.
    /// Agent: CALLS host.deleteNoteOnServer per id, sequentially; WRITES the sealed store.
    func flushPendingDeletes() async {
        loadPendingIfNeeded()
        guard !flushingDeletes, !pendingDeletes.isEmpty, let host else { return }
        flushingDeletes = true
        let started = generation
        defer { if generation == started { flushingDeletes = false } }
        for id in pendingDeletes.sorted(by: { $0.uuidString < $1.uuidString }) {
            let deleted = await host.deleteNoteOnServer(messageID: id)
            guard generation == started else { return }
            if deleted {
                pendingDeletes.remove(id)
                savePending()
            }
        }
    }

    /// Records a server copy to delete, in memory and in the sealed store.
    private func addPendingDelete(_ id: UUID) {
        loadPendingIfNeeded()
        guard pendingDeletes.insert(id).inserted else { return }
        savePending()
    }

    /// Reads the sealed store once it can be read, merging what was added while it could not.
    private func loadPendingIfNeeded() {
        guard !pendingLoaded, let host, let stored = host.loadPendingNoteDeletes() else { return }
        pendingLoaded = true
        let merged = pendingDeletes.union(stored)
        pendingDeletes = merged
        if merged != stored { host.savePendingNoteDeletes(merged) }
    }

    /// Saves the pending set; never before the store was read (that would drop stored ids).
    private func savePending() {
        loadPendingIfNeeded()
        guard pendingLoaded else { return }
        host?.savePendingNoteDeletes(pendingDeletes)
    }

    /// Removes copies of `ids` the send helpers parked under your own id (the server peer).
    private func dropStrays(_ ids: Set<UUID>) {
        guard let host, let me = host.currentUserID, !NotesIdentity.isNotes(me) else { return }
        let stray = host.messages(for: me)
        let kept = stray.filter { !ids.contains($0.id) }
        guard kept.count != stray.count else { return }
        host.setMessages(kept, for: me)
        host.persistThread(me)
    }
}
