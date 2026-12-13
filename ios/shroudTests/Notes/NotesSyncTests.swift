import CryptoKit
import XCTest
@testable import shroud

/// `NotesSync` against an in-memory host: history pages, adopting a sent note, and deleting
/// one, including the "deleted while still sending" case (Review Focus 3).
@MainActor
final class NotesSyncTests: XCTestCase {
    private let me = UUID(uuidString: "6BA7B810-9DAD-11D1-80B4-00C04FD430C8")!
    private let selfChat = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
    private let notes = NotesIdentity.storeKey

    // MARK: - Fake host

    /// Threads in a dictionary; records what was persisted and purged.
    @MainActor
    private final class FakeHost: NotesThreadHost {
        var currentUserID: UUID?
        var threads: [UUID: [MessagingController.ChatMessage]] = [:]
        var persisted: [UUID] = []
        var purged: [UUID] = []

        init(me: UUID) { currentUserID = me }

        func messages(for key: UUID) -> [MessagingController.ChatMessage] { threads[key] ?? [] }

        func setMessages(_ messages: [MessagingController.ChatMessage], for key: UUID) {
            threads[key] = messages.isEmpty && !NotesIdentity.isNotes(key) ? nil : messages
        }

        func persistThread(_ key: UUID) { persisted.append(key) }

        func purgeLocalArtifacts(messageIDs: [UUID]) { purged += messageIDs }

        /// The sealed store; while `locked` (no history key) it reads nil and saves nothing.
        var storedPendingDeletes: Set<UUID> = []
        var locked = false
        var serverAccepts = true
        var deleteCalls: [UUID] = []

        func loadPendingNoteDeletes() -> Set<UUID>? { locked ? nil : storedPendingDeletes }

        func savePendingNoteDeletes(_ ids: Set<UUID>) {
            guard !locked else { return }
            storedPendingDeletes = ids
        }

        func deleteNoteOnServer(messageID: UUID) async -> Bool {
            deleteCalls.append(messageID)
            return serverAccepts
        }

        var threadsLoaded = true
        var savedPlaintexts: [UUID: String] = [:]
        var canSendNotes = false
        var sentWires: [String] = []
        /// What the server answers a text note: its copy (`nil` throws, as a failed send).
        var deliver: ((UUID, String) -> MessagingController.ChatMessage?)?

        func saveNotePlaintext(messageID: UUID, senderUserID: UUID, text: String) {
            savedPlaintexts[messageID] = text
        }

        func deliverNoteText(clientID: UUID, wire: String) async throws -> MessagingController.ChatMessage {
            sentWires.append(wire)
            guard let sent = deliver?(clientID, wire) else { throw APIError.transport("offline") }
            return sent
        }
    }

    private func message(
        id: UUID = UUID(),
        peer: UUID,
        text: String = "hello",
        kind: MessagingController.ChatMessageKind = .text,
        at seconds: TimeInterval = 1_000,
        receipt: MessageReceiptStatus = .sent
    ) -> MessagingController.ChatMessage {
        MessagingController.ChatMessage(
            id: id,
            peerUserID: peer,
            senderUserID: me,
            text: text,
            createdAt: Date(timeIntervalSince1970: seconds),
            isMine: true,
            deleted: false,
            receipt: receipt,
            kind: kind
        )
    }

    // MARK: - History pages

    func testAbsorbRekeysAndStripsLegacy() {
        let host = FakeHost(me: me)
        let tracker = SelfConversationTracker()
        let sync = NotesSync(host: host, tracker: tracker)
        let todo = message(peer: me, text: "[todo:1]Buy milk")
        let plain = message(peer: me, text: "[todo:2]stays", at: 2_000)

        let page = sync.absorbHistoryPage([todo, plain], conversationID: selfChat)

        XCTAssertEqual(page.map(\.id), [todo.id, plain.id])
        XCTAssertEqual(page.map(\.peerUserID), [notes, notes])
        XCTAssertEqual(page.map(\.text), ["Buy milk", "[todo:2]stays"])
        XCTAssertTrue(page.allSatisfy(\.isMine))
        XCTAssertEqual(tracker.known, selfChat)
    }

    func testAbsorbDropsNoteDeletedThisSession() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let kept = message(peer: notes)
        let gone = message(peer: notes, at: 2_000)
        host.threads[notes] = [kept, gone]
        sync.removeLocally(messageID: gone.id)
        host.purged = []

        // A page that was read before the server's delete committed still lists it.
        let page = sync.absorbHistoryPage(
            [message(id: kept.id, peer: me), message(id: gone.id, peer: me, at: 2_000)],
            conversationID: nil
        )

        XCTAssertEqual(page.map(\.id), [kept.id])
        // Decoding cached its plaintext again; that goes too.
        XCTAssertEqual(host.purged, [gone.id])
    }

    func testResetForgetsDeletedNotesAndSelfConversation() {
        let host = FakeHost(me: me)
        let tracker = SelfConversationTracker()
        let sync = NotesSync(host: host, tracker: tracker)
        let gone = message(peer: notes)
        host.threads[notes] = [gone]
        sync.removeLocally(messageID: gone.id)
        _ = sync.absorbHistoryPage([], conversationID: selfChat)

        sync.reset()

        XCTAssertNil(tracker.known)
        XCTAssertEqual(sync.absorbHistoryPage([message(id: gone.id, peer: me)], conversationID: nil).map(\.id), [gone.id])
    }

    // MARK: - Sending

    func testAdoptReplacesOptimisticAndDropsStrayUnderMe() {
        let host = FakeHost(me: me)
        let tracker = SelfConversationTracker()
        let sync = NotesSync(host: host, tracker: tracker)
        let older = message(peer: notes, text: "older", at: 500)
        var optimistic = message(peer: notes, text: "my note", at: 1_000, receipt: .sending)
        optimistic.pendingSync = true
        host.threads[notes] = [older, optimistic]
        sync.beginSend(optimisticID: optimistic.id)
        XCTAssertTrue(sync.isSending(optimistic.id))
        // The delivery helper keyed by the API peer parked the server copy under `me`.
        let sent = message(id: UUID(), peer: me, text: "{\"wire\":true}", at: 1_001, receipt: .delivered)
        host.threads[me] = [sent]

        let adopted = sync.adoptSent(sent, optimisticID: optimistic.id, conversationID: selfChat)

        XCTAssertTrue(adopted)
        let thread = host.threads[notes] ?? []
        XCTAssertEqual(thread.map(\.id), [older.id, sent.id])
        XCTAssertEqual(thread.last?.peerUserID, notes)
        // A text note keeps the text it was typed with, not the sealed wire.
        XCTAssertEqual(thread.last?.text, "my note")
        XCTAssertEqual(thread.last?.receipt, .sent)
        XCTAssertEqual(thread.last?.pendingSync, false)
        XCTAssertNil(host.threads[me], "no ghost chat under my own id")
        XCTAssertEqual(tracker.known, selfChat)
        XCTAssertFalse(sync.isSending(optimistic.id))
        XCTAssertTrue(host.persisted.contains(notes))
    }

    func testAdoptKeepsLocalMediaAndTranscriptTheServerCopyLacks() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        var optimistic = message(peer: notes, text: "Voice message", kind: .voice, receipt: .sending)
        optimistic.voiceData = Data([1, 2, 3])
        optimistic.transcript = "made while uploading"
        host.threads[notes] = [optimistic]
        let sent = message(id: UUID(), peer: me, text: "Voice message", kind: .voice, at: 1_001)

        XCTAssertTrue(sync.adoptSent(sent, optimisticID: optimistic.id, conversationID: nil))

        let note = host.threads[notes]?.first
        XCTAssertEqual(note?.id, sent.id)
        XCTAssertEqual(note?.voiceData, Data([1, 2, 3]))
        XCTAssertEqual(note?.transcript, "made while uploading")
    }

    func testAdoptAfterLocalDeleteReturnsFalse() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes, text: "oops", receipt: .sending)
        host.threads[notes] = [optimistic]
        sync.beginSend(optimisticID: optimistic.id)

        // Deleted while still sending: gone at once.
        sync.removeLocally(messageID: optimistic.id)
        XCTAssertEqual(host.threads[notes]?.isEmpty, true)

        let sent = message(id: UUID(), peer: me, text: "oops", at: 1_001)
        host.threads[me] = [sent]
        host.purged = []
        let adopted = sync.adoptSent(sent, optimisticID: optimistic.id, conversationID: nil)

        XCTAssertFalse(adopted, "the caller deletes the server copy")
        XCTAssertEqual(host.threads[notes]?.isEmpty, true, "the note does not come back")
        XCTAssertNil(host.threads[me])
        XCTAssertTrue(host.purged.contains(sent.id))
        // Nor does a history page that lists the server copy before its delete lands.
        XCTAssertTrue(sync.absorbHistoryPage([message(id: sent.id, peer: me)], conversationID: nil).isEmpty)
    }

    func testAdoptAfterDeleteAllReturnsFalse() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes, receipt: .sending)
        host.threads[notes] = [message(peer: notes, at: 10), optimistic]

        sync.clearLocally()

        XCTAssertEqual(host.threads[notes]?.isEmpty, true)
        XCTAssertFalse(sync.adoptSent(message(id: UUID(), peer: me), optimisticID: optimistic.id, conversationID: nil))
        XCTAssertEqual(host.threads[notes]?.isEmpty, true)
    }

    func testAdoptWhileThreadsAreLockedAwayIsNotADelete() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes)
        // The app locked mid-send: threads were dropped from memory, nothing was deleted.
        let adopted = sync.adoptSent(message(id: UUID(), peer: me), optimisticID: optimistic.id, conversationID: nil)
        XCTAssertTrue(adopted, "never deletes the server copy of a note the user did not delete")
    }

    /// A note re-added under its server id by a page before the send returned keeps the text
    /// that page decoded; the sealed wire the send helper returned never replaces it.
    func testAdoptKeepsDecodedRowWhenOptimisticIsGone() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let serverID = UUID()
        host.threads[notes] = [message(id: serverID, peer: notes, text: "typed")]

        let adopted = sync.adoptSent(
            message(id: serverID, peer: me, text: "{\"b\":\"typed\"}"),
            optimisticID: UUID(),
            conversationID: nil
        )

        XCTAssertTrue(adopted)
        XCTAssertEqual(host.threads[notes]?.map(\.text), ["typed"])
    }

    // MARK: - Pending server deletes

    func testFailedServerDeleteStaysPendingFilteredAndRetried() async {
        let host = FakeHost(me: me)
        host.serverAccepts = false
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes, receipt: .sending)
        host.threads[notes] = [optimistic]
        sync.removeLocally(messageID: optimistic.id)
        let sent = message(id: UUID(), peer: me, at: 1_001)

        XCTAssertFalse(sync.adoptSent(sent, optimisticID: optimistic.id, conversationID: nil))
        // Saved before any network call, so a crash or lock can't lose it.
        XCTAssertEqual(host.storedPendingDeletes, [sent.id])
        await sync.flushPendingDeletes()
        XCTAssertEqual(host.deleteCalls, [sent.id])
        XCTAssertEqual(host.storedPendingDeletes, [sent.id], "a failed delete stays pending")

        // Next launch: a fresh session reads the sealed store and still hides the note.
        let relaunched = NotesSync(host: host, tracker: SelfConversationTracker())
        XCTAssertTrue(relaunched.absorbHistoryPage([message(id: sent.id, peer: me)], conversationID: nil).isEmpty)

        host.serverAccepts = true
        await relaunched.flushPendingDeletes()
        XCTAssertEqual(host.storedPendingDeletes, [])
        XCTAssertTrue(relaunched.pendingServerDeletes.isEmpty)
    }

    func testPendingDeletesAreNotWrittenOverWhileTheStoreIsLocked() async {
        let host = FakeHost(me: me)
        let stored = UUID()
        host.locked = true
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes)
        host.threads[notes] = [optimistic]
        sync.removeLocally(messageID: optimistic.id)
        let sent = message(id: UUID(), peer: me)
        XCTAssertFalse(sync.adoptSent(sent, optimisticID: optimistic.id, conversationID: nil))
        XCTAssertEqual(host.storedPendingDeletes, [], "nothing written before the store was read")

        // Unlocked: what was owed before and what was added meanwhile are both kept.
        host.storedPendingDeletes = [stored]
        host.locked = false
        XCTAssertEqual(sync.pendingServerDeletes, [stored, sent.id])
        XCTAssertEqual(host.storedPendingDeletes, [stored, sent.id])
    }

    // MARK: - Lock and sign-out

    func testLockKeepsDeletedIDsResetClearsThem() {
        let host = FakeHost(me: me)
        let tracker = SelfConversationTracker()
        let sync = NotesSync(host: host, tracker: tracker)
        let gone = message(peer: notes)
        host.threads[notes] = [gone]
        sync.removeLocally(messageID: gone.id)
        tracker.remember(selfChat)

        sync.lock()

        XCTAssertNil(tracker.known)
        XCTAssertTrue(sync.absorbHistoryPage([message(id: gone.id, peer: me)], conversationID: nil).isEmpty)

        sync.reset()

        XCTAssertEqual(sync.absorbHistoryPage([message(id: gone.id, peer: me)], conversationID: nil).map(\.id), [gone.id])
    }

    /// The store was read, then the app locked (the history key went) and the send of a note
    /// deleted meanwhile landed: the pending delete is saved once the store opens again.
    func testPendingDeleteAddedWhileLockedIsPersistedAfterUnlock() async {
        let host = FakeHost(me: me)
        host.serverAccepts = false
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes, receipt: .sending)
        host.threads[notes] = [optimistic]
        XCTAssertTrue(sync.absorbHistoryPage([], conversationID: nil).isEmpty) // store read
        sync.removeLocally(messageID: optimistic.id)

        sync.lock()
        host.locked = true
        host.threads = [:]
        let sent = message(id: UUID(), peer: me)
        XCTAssertFalse(sync.adoptSent(sent, optimisticID: optimistic.id, conversationID: nil))
        await sync.flushPendingDeletes()
        XCTAssertEqual(host.storedPendingDeletes, [], "no key: the save could not happen yet")

        host.locked = false
        await sync.flushPendingDeletes() // the unlock's first flush reads the store

        XCTAssertEqual(host.storedPendingDeletes, [sent.id])
        let relaunched = NotesSync(host: host, tracker: SelfConversationTracker())
        XCTAssertTrue(relaunched.absorbHistoryPage([message(id: sent.id, peer: me)], conversationID: nil).isEmpty)
    }

    /// Deleted while sending, then the app locked (threads dropped) before the send landed.
    func testAdoptAfterLockForDeletedNoteReturnsFalse() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes, receipt: .sending)
        host.threads[notes] = [optimistic]
        sync.removeLocally(messageID: optimistic.id)

        sync.lock()
        host.threads = [:]

        let sent = message(id: UUID(), peer: me)
        XCTAssertFalse(sync.adoptSent(sent, optimisticID: optimistic.id, conversationID: nil))
        XCTAssertEqual(host.storedPendingDeletes, [sent.id])
    }

    // MARK: - Store

    func testPendingNoteDeletesRoundTripThroughTheSealedStore() {
        let user = UUID()
        defer { LocalMessageStore().clear(userID: user) }
        let locked = MessagingLocalRepository()
        XCTAssertNil(locked.pendingNoteDeletes(userID: user), "locked: unknown, not empty")

        let repository = MessagingLocalRepository()
        repository.setHistoryKey(SymmetricKey(size: .bits256))
        XCTAssertEqual(repository.pendingNoteDeletes(userID: user), [])
        let ids: Set<UUID> = [UUID(), UUID()]
        repository.savePendingNoteDeletes(ids, userID: user)
        XCTAssertEqual(repository.pendingNoteDeletes(userID: user), ids)

        LocalMessageStore().clear(userID: user)
        XCTAssertEqual(repository.pendingNoteDeletes(userID: user), [], "sign-out wipe clears them")
    }

    // MARK: - Deleting

    func testRemoveLocallyPurgesArtifacts() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let keep = message(peer: notes, text: "keep")
        let gone = message(peer: notes, text: "gone", kind: .image, at: 2_000)
        host.threads[notes] = [keep, gone]
        // A half-send parked a stray copy under my own id.
        host.threads[me] = [message(id: gone.id, peer: me)]

        sync.removeLocally(messageID: gone.id)

        XCTAssertEqual(host.threads[notes]?.map(\.id), [keep.id])
        XCTAssertNil(host.threads[me])
        XCTAssertEqual(host.purged, [gone.id])
        XCTAssertTrue(host.persisted.contains(notes))
        XCTAssertTrue(host.persisted.contains(me))
    }

    func testRemoveLocallyOfAMissingNoteWritesNothing() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        host.threads[notes] = [message(peer: notes)]
        let missing = UUID()

        sync.removeLocally(messageID: missing)

        XCTAssertEqual(host.threads[notes]?.count, 1)
        XCTAssertEqual(host.persisted, [])
        XCTAssertEqual(host.purged, [missing], "leftover caches are still scrubbed")
    }

    func testClearLocallyEmptiesNotesAndStrays() {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let first = message(peer: notes)
        let second = message(peer: notes, at: 2_000)
        let stray = message(peer: me)
        host.threads[notes] = [first, second]
        host.threads[me] = [stray]

        sync.clearLocally()

        XCTAssertEqual(host.threads[notes], [])
        XCTAssertNil(host.threads[me])
        XCTAssertEqual(Set(host.purged), [first.id, second.id, stray.id])
    }

    // MARK: - Voice

    /// A voice note recorded in Notes while it cannot be sent stays queued, like any chat's.
    func testVoiceNoteInNotesIsQueuedForSync() async {
        let controller = MessagingController()
        let error = await controller.sendVoice(
            audioData: Data([0, 1, 2, 3]),
            durationMs: 1_200,
            to: MessagingController.notesPeerID
        )
        XCTAssertNotNil(error, "not signed in: nothing went out")

        let note = controller.threads[MessagingController.notesPeerID]?.last
        XCTAssertEqual(note?.kind, .voice)
        XCTAssertEqual(note?.pendingSync, true)
        let pending = OutboundPending.items(from: controller.threads)
        XCTAssertEqual(pending, [.voice(messageID: note!.id, peerID: MessagingController.notesPeerID)])
        MessagingLocalRepository().removeCaches(messageIDs: [note!.id])
    }

    /// Voice notes stored before this change (local only) are not uploaded, nor are Notes
    /// text rows a failed send flagged; only new Notes voice notes queue.
    func testOldLocalNotesAreNotQueued() {
        var oldVoice = message(peer: notes, kind: .voice)
        oldVoice.pendingSync = false
        var failedText = message(peer: notes, text: "failed text", at: 2_000)
        failedText.pendingSync = true
        var newVoice = message(peer: notes, kind: .voice, at: 3_000, receipt: .failed)
        newVoice.pendingSync = true

        let pending = OutboundPending.items(from: [notes: [oldVoice, failedText, newVoice]])

        XCTAssertEqual(pending, [.voice(messageID: newVoice.id, peerID: notes)])
    }

    // MARK: - Offline delete of a sent note (final review, Important 1)

    /// A sent note deleted while its server copy cannot be deleted goes from this device and is
    /// owed a server delete: kept in the sealed store, hidden from pages after a restart, and
    /// deleted on the server once the retry gets through.
    func testOwedServerDeleteIsPersistedHiddenAndRetried() async {
        let host = FakeHost(me: me)
        host.serverAccepts = false
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let sent = message(peer: notes)
        host.threads[notes] = [sent]

        sync.owesServerDelete(sent.id)
        sync.removeLocally(messageID: sent.id)

        XCTAssertEqual(host.threads[notes], [])
        XCTAssertEqual(host.storedPendingDeletes, [sent.id], "saved before any network call")
        XCTAssertTrue(sync.isDeleted(sent.id), "a live echo or page cannot bring it back")
        let relaunched = NotesSync(host: host, tracker: SelfConversationTracker())
        XCTAssertTrue(relaunched.absorbHistoryPage([message(id: sent.id, peer: me)], conversationID: nil).isEmpty)
        host.serverAccepts = true
        await relaunched.flushPendingDeletes()
        XCTAssertEqual(host.deleteCalls, [sent.id])
        XCTAssertEqual(host.storedPendingDeletes, [])
    }

    /// The same through the controller: offline (here: signed out) the delete of a sent note
    /// still owes its server copy a delete instead of only dropping the bubble.
    func testControllerDeleteOfSentNoteOfflineOwesTheServerDelete() async {
        let controller = MessagingController()
        await controller.sendText("written offline", to: MessagingController.notesPeerID)
        guard let note = controller.threads[MessagingController.notesPeerID]?.last else {
            return XCTFail("the note was not written")
        }

        let error = await controller.deleteMessage(note, scope: .me)

        XCTAssertNil(error)
        XCTAssertFalse(controller.threads[MessagingController.notesPeerID]?.contains { $0.id == note.id } ?? false)
        XCTAssertTrue(controller.notesSync.pendingServerDeletes.contains(note.id))
        XCTAssertTrue(controller.notesSync.isDeleted(note.id))
        MessagingLocalRepository().removeCaches(messageIDs: [note.id])
    }

    // MARK: - Text send (moved from the controller)

    /// The Notes text send writes the bubble at once, sends v1 wire (no `"n"`) and swaps in the
    /// server copy; the client id's cached plaintext goes.
    func testSendTextAdoptsTheServerCopyAndSendsNoNoteData() async throws {
        let host = FakeHost(me: me)
        host.canSendNotes = true
        let serverID = UUID()
        host.deliver = { clientID, _ in
            self.message(id: serverID, peer: self.me, text: "hello", at: 2_000)
        }
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())

        await sync.sendText("hello")

        XCTAssertEqual(host.threads[notes]?.map(\.id), [serverID])
        XCTAssertEqual(host.threads[notes]?.first?.text, "hello")
        let wire = try XCTUnwrap(host.sentWires.first)
        XCTAssertFalse(wire.contains("\"n\""), "v1 sends no note data")
        XCTAssertEqual(MessageTextPayload.parse(wire).body, "hello")
        XCTAssertEqual(host.purged.count, 1, "the client id's cached copy goes")
    }

    /// Offline nothing is sent; a failed send keeps the bubble, marked `pendingSync`.
    func testSendTextOfflineStaysLocalAndAFailedSendIsMarked() async {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        await sync.sendText("offline")
        XCTAssertEqual(host.threads[notes]?.count, 1)
        XCTAssertTrue(host.sentWires.isEmpty)
        XCTAssertEqual(host.threads[notes]?.first?.pendingSync, false)

        host.canSendNotes = true
        await sync.sendText("fails")
        XCTAssertEqual(host.sentWires.count, 1)
        XCTAssertEqual(host.threads[notes]?.last?.pendingSync, true)
        XCTAssertFalse(sync.isSending(host.threads[notes]!.last!.id))
    }

    /// A tracked send deleted while in flight: not kept, and its server copy is deleted.
    func testTrackingSendDeletedMeanwhileDeletesTheServerCopy() async throws {
        let host = FakeHost(me: me)
        let sync = NotesSync(host: host, tracker: SelfConversationTracker())
        let optimistic = message(peer: notes, kind: .image)
        host.threads[notes] = [optimistic]
        let serverID = UUID()

        let kept = try await sync.trackingSend(optimisticID: optimistic.id) {
            XCTAssertTrue(sync.isSending(optimistic.id))
            sync.removeLocally(messageID: optimistic.id)
            return self.message(id: serverID, peer: self.me, kind: .image)
        }

        XCTAssertFalse(kept)
        XCTAssertEqual(host.deleteCalls, [serverID])
        XCTAssertFalse(sync.isSending(optimistic.id))
    }

    // MARK: - Live session guard

    /// A send that lands while the threads are locked away teaches the session nothing.
    func testAdoptSentDoesNotRememberTheSelfConversationWhenNotLive() {
        let host = FakeHost(me: me)
        let tracker = SelfConversationTracker()
        let sync = NotesSync(host: host, tracker: tracker)
        host.threadsLoaded = false
        _ = sync.adoptSent(message(peer: me), optimisticID: UUID(), conversationID: selfChat)
        XCTAssertNil(tracker.known)
        host.threadsLoaded = true
        _ = sync.adoptSent(message(peer: me), optimisticID: UUID(), conversationID: selfChat)
        XCTAssertEqual(tracker.known, selfChat)
        host.currentUserID = nil
        tracker.forget()
        _ = sync.adoptSent(message(peer: me), optimisticID: UUID(), conversationID: selfChat)
        XCTAssertNil(tracker.known, "signed out: nothing learned")
    }
}
