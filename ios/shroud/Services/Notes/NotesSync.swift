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
}

/// Keeps the local Notes thread in step with the server's self conversation.
///
/// Human: History pages come in re-keyed under the Notes key with legacy to-do markers removed;
/// a sent note replaces its optimistic bubble; a delete takes the note (and any stray copy under
/// your own id) off this device. A note deleted here stays deleted for the rest of the session,
/// even when its send lands afterwards or a history page read before the delete lists it.
/// Agent: Memory only. `reset()` on sign-out / account change. Never calls the network: when
/// `adoptSent` returns false the caller deletes the server copy (`scope=me`).
@MainActor
final class NotesSync {
    private weak var host: NotesThreadHost?
    /// The remembered self conversation (learned from pages and sends).
    let tracker: SelfConversationTracker
    /// Notes deleted on this device this session, by client and server id.
    private var deletedIDs: Set<UUID> = []
    /// Optimistic ids of notes whose send is in flight (their bubble may still look sent).
    private var sendingIDs: Set<UUID> = []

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
        let dropped = page.filter { deletedIDs.contains($0.id) }.map(\.id)
        if !dropped.isEmpty { host?.purgeLocalArtifacts(messageIDs: dropped) }
        return page.filter { !deletedIDs.contains($0.id) }.map(NoteCodec.fromServer)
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
    /// On false, records `sent.id` as deleted and purges both ids' artifacts.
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

        if deletedIDs.contains(optimisticID) || deletedIDs.contains(sent.id) {
            deletedIDs.insert(sent.id)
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
        let optimistic = thread.first { $0.id == optimisticID }
        guard optimistic != nil || thread.contains(where: { $0.id == sent.id }) else {
            // Not in memory (locked meanwhile): the next history page brings the server copy.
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
        optimistic: MessagingController.ChatMessage?
    ) -> MessagingController.ChatMessage {
        var note = NoteCodec.fromServer(sent)
        guard let optimistic else { return note }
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
        host.setMessages(kept, for: NotesIdentity.storeKey)
        host.persistThread(NotesIdentity.storeKey)
        dropStrays([messageID])
        host.purgeLocalArtifacts(messageIDs: [messageID])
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

    /// Forgets the session: deleted ids, sends in flight and the self conversation. Called on
    /// sign-out and account change so nothing crosses accounts.
    func reset() {
        deletedIDs.removeAll()
        sendingIDs.removeAll()
        tracker.forget()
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
