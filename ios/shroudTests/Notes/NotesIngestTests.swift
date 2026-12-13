import CryptoKit
import XCTest
@testable import shroud

/// `NotesIngest` routing live socket events into Notes, with the real decoder and an in-memory
/// thread host: a note from my other device, my message to a brand-new peer (Review Focus 1), a
/// note deleted elsewhere (Review Focus 4), and a live note while Notes is open (Review Focus 5).
@MainActor
final class NotesIngestTests: XCTestCase {
    private let me = UUID()
    private let bob = UUID()
    private let notes = NotesIdentity.storeKey
    private let selfChat = UUID()
    private let key = SymmetricKey(size: .bits256)
    private var messageIDs: [UUID] = []

    override func tearDown() {
        MessagingLocalRepository().removeCaches(messageIDs: messageIDs)
        super.tearDown()
    }

    // MARK: - message.new

    /// The bug from the spec: a note written on another device arrives live in the self
    /// conversation, which the chat list never lists. It files under Notes, not under `me`.
    func testOwnNoteFromOtherDeviceFilesUnderNotes() async throws {
        let (ingest, tracker, _, _) = makeIngest()
        let repository = unlocked()
        let id = UUID()
        messageIDs.append(id)
        let wire = MessageTextPayload.wire(body: "[todo:0]milk", replyTo: nil, to: me)
        let dto = try dto(id: id, sender: me, conversation: selfChat, ciphertext: sealedByMe(wire, for: myPublic))

        let route = await ingest.routeNew(dto, me: me, listed: [UUID()]) { candidate in
            await self.decode(candidate, repository: repository)
        }

        guard case let .note(note) = route else { return XCTFail("expected a note, got \(route)") }
        XCTAssertEqual(note.id, id)
        XCTAssertEqual(note.peerUserID, notes)
        XCTAssertEqual(note.text, "milk")
        XCTAssertTrue(note.isMine)
        XCTAssertEqual(tracker.known, selfChat)
    }

    /// Review Focus 1: my message to a brand-new peer from another device (its chat not listed
    /// yet) is a candidate, but it is sealed to Bob: not a note, nothing cached, no self
    /// conversation remembered, the Notes thread untouched.
    func testOwnMessageToNewPeerIsNotANote() async throws {
        let (ingest, tracker, _, host) = makeIngest()
        let kept = note(at: 1_000)
        host.threads[notes] = [kept]
        let repository = unlocked()
        let id = UUID()
        messageIDs.append(id)
        let bobPublic = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let wire = MessageTextPayload.wire(body: "hi Bob", replyTo: nil, to: bob)
        let dto = try dto(id: id, sender: me, conversation: UUID(), ciphertext: sealedByMe(wire, for: bobPublic))

        let route = await ingest.routeNew(dto, me: me, listed: []) { candidate in
            await self.decode(candidate, repository: repository)
        }

        XCTAssertEqual(route, .notNotes)
        XCTAssertNil(repository.sealedPlaintext(for: id, senderUserID: me))
        XCTAssertNil(tracker.known)
        XCTAssertEqual(host.threads[notes], [kept])
        XCTAssertTrue(host.persisted.isEmpty)
    }

    /// A candidate without ciphertext in a conversation not listed yet may be my message to a
    /// brand-new peer: not a note, the tracker learns nothing, Notes is unchanged.
    func testMissingCiphertextInUnlistedChatIsNotANote() async throws {
        let (ingest, tracker, _, host) = makeIngest()
        let kept = note(at: 1_000)
        host.threads[notes] = [kept]
        let repository = unlocked()
        let id = UUID()
        messageIDs.append(id)
        let dto = try dto(id: id, sender: me, conversation: UUID(), ciphertext: nil)

        let route = await ingest.routeNew(dto, me: me, listed: []) { candidate in
            await self.decode(candidate, repository: repository)
        }

        XCTAssertEqual(route, .notNotes)
        XCTAssertNil(tracker.known)
        XCTAssertEqual(host.threads[notes], [kept])
        XCTAssertTrue(host.persisted.isEmpty)
        XCTAssertNil(repository.sealedPlaintext(for: id, senderUserID: me))
    }

    /// An envelope my self box cannot open (sealed by another identity), in a conversation not
    /// listed yet: not a note, nothing cached, the tracker learns nothing.
    func testUnopenableCiphertextInUnlistedChatIsNotANote() async throws {
        let (ingest, tracker, _, host) = makeIngest()
        let kept = note(at: 1_000)
        host.threads[notes] = [kept]
        let repository = unlocked()
        let id = UUID()
        messageIDs.append(id)
        let dto = try dto(id: id, sender: me, conversation: UUID(), ciphertext: try unopenable())

        let route = await ingest.routeNew(dto, me: me, listed: []) { candidate in
            await self.decode(candidate, repository: repository)
        }

        XCTAssertEqual(route, .notNotes)
        XCTAssertNil(tracker.known)
        XCTAssertEqual(host.threads[notes], [kept])
        XCTAssertNil(repository.sealedPlaintext(for: id, senderUserID: me))
    }

    /// In the self conversation already remembered, a note that does not open is still a note:
    /// it shows as a failed bubble, and the tracker stays as it was.
    func testUnopenableCiphertextInKnownSelfChatIsAFailedNote() async throws {
        let (ingest, tracker, _, _) = makeIngest()
        tracker.remember(selfChat)
        let repository = unlocked()
        let id = UUID()
        messageIDs.append(id)
        let dto = try dto(id: id, sender: me, conversation: selfChat, ciphertext: try unopenable())

        let route = await ingest.routeNew(dto, me: me, listed: []) { candidate in
            await self.decode(candidate, repository: repository)
        }

        guard case let .note(note) = route else { return XCTFail("expected a note, got \(route)") }
        XCTAssertEqual(note.id, id)
        XCTAssertEqual(note.peerUserID, notes)
        XCTAssertTrue(ThreadMessageMerge.isFailedDecryptText(note.text))
        XCTAssertEqual(tracker.known, selfChat)
        XCTAssertNil(repository.sealedPlaintext(for: id, senderUserID: me))
    }

    /// Not mine, or mine in a listed peer chat: not a candidate, so nothing is decoded for Notes.
    func testOnlyMyMessagesOutsideListedChatsAreCandidates() async throws {
        let (ingest, _, _, _) = makeIngest()
        let listedChat = UUID()
        var decodes = 0
        let theirs = try dto(id: UUID(), sender: bob, conversation: UUID(), ciphertext: nil)
        let mineListed = try dto(id: UUID(), sender: me, conversation: listedChat, ciphertext: nil)

        for candidate in [theirs, mineListed] {
            let route = await ingest.routeNew(candidate, me: me, listed: [listedChat]) { dto in
                decodes += 1
                return .opened(self.note(id: dto.id, at: 1))
            }
            XCTAssertEqual(route, .notNotes)
        }
        XCTAssertEqual(decodes, 0)
    }

    /// A note deleted here never comes back through a live event: neither its own id nor the
    /// echo of a send deleted while it was in flight (keyed by its client id). Not decoded.
    func testDeletedNoteDoesNotReturnLive() async throws {
        let (ingest, _, sync, host) = makeIngest()
        let gone = note(at: 1_000)
        host.threads[notes] = [gone]
        sync.removeLocally(messageID: gone.id)
        let sending = UUID()
        sync.beginSend(optimisticID: sending)
        host.threads[notes] = [note(id: sending, at: 2_000)]
        sync.removeLocally(messageID: sending)
        var decodes = 0

        let late = try dto(id: gone.id, sender: me, conversation: selfChat, ciphertext: nil)
        let echo = try dto(id: UUID(), sender: me, conversation: selfChat, ciphertext: nil, clientMessageID: sending)
        for candidate in [late, echo] {
            let route = await ingest.routeNew(candidate, me: me, listed: []) { dto in
                decodes += 1
                return .opened(self.note(id: dto.id, at: 1))
            }
            XCTAssertEqual(route, .removed(candidate.id))
        }
        XCTAssertEqual(decodes, 0)
    }

    /// Review Focus 5: a note from another device that arrives twice (live event, then again)
    /// shows once; the echo of a send still in flight here waits for the send to adopt it, so
    /// the bubble never shows twice.
    func testLiveNoteWhileOpenAppearsOnce() async throws {
        let (ingest, _, sync, host) = makeIngest()
        let fromOther = try dto(id: UUID(), sender: me, conversation: selfChat, ciphertext: nil)
        for _ in 0 ..< 2 {
            let route = await ingest.routeNew(fromOther, me: me, listed: []) { dto in
                .opened(self.note(id: dto.id, peer: self.me, at: 1_000))
            }
            guard case let .note(note) = route else { return XCTFail("expected a note, got \(route)") }
            sync.absorbLive(note, clientMessageID: fromOther.clientMessageId)
        }
        XCTAssertEqual(host.threads[notes]?.map(\.id), [fromOther.id])

        // My own send: optimistic bubble, then the echo before the send's response.
        let optimistic = note(at: 2_000, text: "typed")
        host.threads[notes, default: []].append(optimistic)
        sync.beginSend(optimisticID: optimistic.id)
        let serverID = UUID()
        let echo = try dto(id: serverID, sender: me, conversation: selfChat, ciphertext: nil, clientMessageID: optimistic.id)
        let route = await ingest.routeNew(echo, me: me, listed: []) { dto in
            .opened(self.note(id: dto.id, peer: self.me, at: 2_001))
        }
        guard case let .note(echoed) = route else { return XCTFail("expected a note, got \(route)") }
        XCTAssertFalse(sync.absorbLive(echoed, clientMessageID: echo.clientMessageId))
        XCTAssertEqual(host.threads[notes]?.map(\.id), [fromOther.id, optimistic.id])

        // The response lands: one bubble, under the server id.
        XCTAssertTrue(sync.adoptSent(note(id: serverID, peer: me, at: 2_001), optimisticID: optimistic.id, conversationID: selfChat))
        XCTAssertEqual(host.threads[notes]?.map(\.id), [fromOther.id, serverID])
        // An echo arriving after the adoption is the same id: still once.
        XCTAssertFalse(sync.absorbLive(echoed, clientMessageID: echo.clientMessageId))
        XCTAssertEqual(host.threads[notes]?.map(\.id), [fromOther.id, serverID])
    }

    // MARK: - message.deleted

    /// A note deleted on another device (scope `me`) goes from this one outright: no tombstone.
    func testDeletedScopeMeRemovesNote() {
        let (ingest, _, sync, host) = makeIngest()
        let kept = note(at: 1_000)
        let gone = note(at: 2_000)
        host.threads[notes] = [kept, gone]

        let route = ingest.routeDeleted(deleted(gone.id, scope: "me"))

        XCTAssertEqual(route, .removed(gone.id))
        XCTAssertTrue(sync.removeRemotely(messageID: gone.id))
        XCTAssertEqual(host.threads[notes], [kept])
        XCTAssertEqual(host.persisted, [notes])
        XCTAssertEqual(host.purged, [gone.id])
        XCTAssertTrue(sync.isDeleted(gone.id))
    }

    /// Review Focus 4: a scope `me` delete for a note this device never had changes nothing:
    /// no tombstone, no write, no purge. Other scopes stay on the unsend path.
    func testDeletedScopeMeUnknownIdIsNoOp() {
        let (ingest, _, sync, host) = makeIngest()
        let kept = note(at: 1_000)
        host.threads[notes] = [kept]
        let unknown = UUID()

        XCTAssertEqual(ingest.routeDeleted(deleted(unknown, scope: "me")), .removed(unknown))
        XCTAssertFalse(sync.removeRemotely(messageID: unknown))
        XCTAssertEqual(host.threads[notes], [kept])
        XCTAssertTrue(host.persisted.isEmpty)
        XCTAssertTrue(host.purged.isEmpty)

        XCTAssertEqual(ingest.routeDeleted(deleted(kept.id, scope: "everyone")), .notNotes)
        XCTAssertEqual(ingest.routeDeleted(["type": "message.deleted", "message_id": kept.id.uuidString]), .notNotes)
        XCTAssertEqual(ingest.routeDeleted(["scope": "me", "message_id": "nope"]), .notNotes)
    }

    /// Once the self conversation is known, a scope `me` delete naming another conversation (or
    /// none) is not Notes; one naming it is.
    func testDeletedScopeMeMustNameTheKnownSelfConversation() {
        let (ingest, tracker, _, _) = makeIngest()
        let id = UUID()
        var elsewhere = deleted(id, scope: "me")
        elsewhere["conversation_id"] = UUID().uuidString.lowercased()
        var unnamed = deleted(id, scope: "me")
        unnamed["conversation_id"] = nil

        XCTAssertEqual(ingest.routeDeleted(elsewhere), .removed(id), "unknown self conversation: as before")
        tracker.remember(selfChat)
        XCTAssertEqual(ingest.routeDeleted(deleted(id, scope: "me")), .removed(id))
        XCTAssertEqual(ingest.routeDeleted(elsewhere), .notNotes)
        XCTAssertEqual(ingest.routeDeleted(unnamed), .notNotes)
    }

    // MARK: - Note data and the live-session guard

    /// A live note carrying `"n"` keeps its note data through the real decoder (the codec's
    /// decode hook) and shows its body; a v1 note carries none.
    func testLiveNoteCarriesItsNoteData() async throws {
        let (ingest, _, _, _) = makeIngest()
        let repository = unlocked()
        let id = UUID()
        messageIDs.append(id)
        let wire = #"{"c":"pinned","n":{"x":1},"t":"text","to":"\#(me.uuidString.lowercased())"}"#
        let noted = try dto(id: id, sender: me, conversation: selfChat, ciphertext: sealedByMe(wire, for: myPublic))

        let route = await ingest.routeNew(noted, me: me, listed: []) { candidate in
            await self.decode(candidate, repository: repository)
        }

        guard case let .note(note) = route else { return XCTFail("expected a note, got \(route)") }
        XCTAssertEqual(note.text, "pinned")
        XCTAssertEqual(note.note, ["x": .number(1)])

        let plainID = UUID()
        messageIDs.append(plainID)
        let plainWire = MessageTextPayload.wire(body: "v1", replyTo: nil, to: me)
        let plainDTO = try dto(id: plainID, sender: me, conversation: selfChat, ciphertext: sealedByMe(plainWire, for: myPublic))
        let plainRoute = await ingest.routeNew(plainDTO, me: me, listed: []) { candidate in
            await self.decode(candidate, repository: repository)
        }
        guard case let .note(plain) = plainRoute else { return XCTFail("expected a note") }
        XCTAssertNil(plain.note)
    }

    /// A note decoded while the threads are locked away is still routed, but the session learns
    /// no self conversation from it.
    func testNoteRoutedWhileNotLiveTeachesNothing() async throws {
        let (ingest, tracker, _, host) = makeIngest()
        host.threadsLoaded = false
        let repository = unlocked()
        let id = UUID()
        messageIDs.append(id)
        let wire = MessageTextPayload.wire(body: "late", replyTo: nil, to: me)
        let dto = try dto(id: id, sender: me, conversation: selfChat, ciphertext: sealedByMe(wire, for: myPublic))

        let route = await ingest.routeNew(dto, me: me, listed: []) { candidate in
            await self.decode(candidate, repository: repository)
        }

        guard case .note = route else { return XCTFail("expected a note, got \(route)") }
        XCTAssertNil(tracker.known)
    }

    // MARK: - conversation.deleted

    /// "Delete All Notes" on another device: the self conversation (both ids me) clears Notes;
    /// a peer chat stays on the existing path.
    func testConversationDeletedForSelfClears() {
        let (ingest, _, _, _) = makeIngest()
        let selfDeleted: [String: Any] = [
            "type": "conversation.deleted",
            "user_id": me.uuidString.lowercased(),
            "peer_user_id": me.uuidString,
        ]
        let peerDeleted: [String: Any] = [
            "type": "conversation.deleted",
            "user_id": me.uuidString,
            "peer_user_id": bob.uuidString,
        ]

        XCTAssertEqual(ingest.routeConversationDeleted(selfDeleted, me: me), .cleared)
        XCTAssertEqual(ingest.routeConversationDeleted(peerDeleted, me: me), .notNotes)
        XCTAssertEqual(ingest.routeConversationDeleted(["user_id": me.uuidString], me: me), .notNotes)
    }

    // MARK: - Policy

    /// The flags the chat screen and the controller read: Notes shows no receipts, offers no
    /// calls, typing, presence, mute, reactions or delete-for-everyone, and counts no unread.
    func testNotesPolicyHidesReceiptsAndCalls() {
        let policy = NotesPolicy.policy(for: notes)
        XCTAssertFalse(policy.showsReceipts)
        XCTAssertFalse(policy.allowsCalls)
        XCTAssertFalse(policy.sendsTyping)
        XCTAssertFalse(policy.showsPresence)
        XCTAssertFalse(policy.allowsMute)
        XCTAssertFalse(policy.allowsReactions)
        XCTAssertFalse(policy.allowsDeleteForEveryone)
        XCTAssertFalse(policy.countsUnread)
        XCTAssertFalse(policy.prunedByRetention)
        XCTAssertEqual(NotesPolicy.policy(for: bob), .peer)
        // An empty Notes row reads the Notes empty line; a peer chat does not.
        XCTAssertEqual(ChatListFormatting.preview(forPeer: notes, threads: [:], isNotes: true), NotesPresentation.emptyLine)
    }

    // MARK: - Helpers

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
        func loadPendingNoteDeletes() -> Set<UUID>? { [] }
        func savePendingNoteDeletes(_ ids: Set<UUID>) {}
        func deleteNoteOnServer(messageID: UUID) async -> Bool { true }
        var threadsLoaded = true
        func saveNotePlaintext(messageID: UUID, senderUserID: UUID, text: String) {}
        var canSendNotes: Bool { false }
        func deliverNoteText(clientID: UUID, wire: String) async throws -> MessagingController.ChatMessage {
            throw APIError.transport("not in these tests")
        }
    }

    private func makeIngest() -> (NotesIngest, SelfConversationTracker, NotesSync, FakeHost) {
        let host = FakeHost(me: me)
        let tracker = SelfConversationTracker()
        let sync = NotesSync(host: host, tracker: tracker)
        hosts.append(host)
        return (NotesIngest(tracker: tracker, sync: sync), tracker, sync, host)
    }

    /// `NotesSync` holds its host weakly; the test keeps it alive.
    private var hosts: [FakeHost] = []

    private func note(
        id: UUID = UUID(),
        peer: UUID? = nil,
        at seconds: TimeInterval,
        text: String = "note"
    ) -> MessagingController.ChatMessage {
        MessagingController.ChatMessage(
            id: id,
            peerUserID: peer ?? notes,
            senderUserID: me,
            text: text,
            createdAt: Date(timeIntervalSince1970: seconds),
            isMine: true,
            deleted: false,
            receipt: .sent
        )
    }

    private func deleted(_ id: UUID, scope: String) -> [String: Any] {
        [
            "type": "message.deleted",
            "message_id": id.uuidString.lowercased(),
            "conversation_id": selfChat.uuidString.lowercased(),
            "scope": scope,
        ]
    }

    /// The controller's Notes decode: the real decoder with the chat peer = me.
    private func decode(
        _ dto: MessageDTO,
        repository: MessagingLocalRepository
    ) async -> NotesCandidateDecode {
        var context = MessageDecoder.Context(
            me: me,
            material: material,
            token: "token",
            conversations: [],
            threads: [:],
            local: repository,
            mediaService: MediaService(),
            resolvePeerIdentityPublicKey: { _, _ in throw APIError.decoding }
        )
        context.chatPeerUserID = me
        let outcome = await MessageDecoder.decodeChecked(dto, context: context)
        if outcome.refused { return .refused }
        return outcome.unopened ? .unopened(outcome.message) : .opened(outcome.message)
    }

    private func unlocked() -> MessagingLocalRepository {
        let repository = MessagingLocalRepository()
        repository.setHistoryKey(key)
        return repository
    }

    private lazy var material = IdentityKeyMaterial(
        userID: me,
        registrationID: 1,
        agreementPrivateKey: Curve25519.KeyAgreement.PrivateKey(),
        signingPrivateKey: Curve25519.Signing.PrivateKey(),
        historyKey: key,
        signedPreKeyID: 1,
        signedPreKeyPrivate: Curve25519.KeyAgreement.PrivateKey(),
        oneTimePreKeys: []
    )

    private var myPublic: Data { material.identityPublicKeyData }

    /// A v2 envelope of mine sealed for `peerPublic`; my `self` box opens it on any device.
    private func sealedByMe(_ plaintext: String, for peerPublic: Data) throws -> String {
        try MessageCrypto.seal(
            plaintext: Data(plaintext.utf8),
            toPeerIdentityPublicKey: peerPublic,
            ourPrivateKey: material.agreementPrivateKey,
            ourIdentityPublicKey: material.identityPublicKeyData
        ).base64EncodedString()
    }

    /// A v2 envelope sealed by another identity: my self box cannot open it.
    private func unopenable() throws -> String {
        let stranger = Curve25519.KeyAgreement.PrivateKey()
        return try MessageCrypto.seal(
            plaintext: Data(MessageTextPayload.wire(body: "hi Bob", replyTo: nil, to: bob).utf8),
            toPeerIdentityPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            ourPrivateKey: stranger,
            ourIdentityPublicKey: stranger.publicKey.rawRepresentation
        ).base64EncodedString()
    }

    private func dto(
        id: UUID,
        sender: UUID,
        conversation: UUID,
        ciphertext: String?,
        clientMessageID: UUID = UUID()
    ) throws -> MessageDTO {
        var json: [String: Any] = [
            "id": id.uuidString,
            "conversation_id": conversation.uuidString,
            "sender_user_id": sender.uuidString,
            "sender_device_id": UUID().uuidString,
            "client_message_id": clientMessageID.uuidString,
            "content_type": "text",
            "deleted_for_everyone": false,
            "created_at": "2026-12-13T12:00:00Z",
        ]
        if let ciphertext { json["ciphertext"] = ciphertext }
        return try JSONDecoder().decode(MessageDTO.self, from: JSONSerialization.data(withJSONObject: json))
    }
}
