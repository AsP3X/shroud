import XCTest
@testable import shroud

@MainActor
final class NotesIdentityTests: XCTestCase {
    private let me = UUID(uuidString: "6BA7B810-9DAD-11D1-80B4-00C04FD430C8")!
    private let peer = UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!
    private let selfChat = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
    private let other = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!

    func testServerPeerMapsNotesToMe() {
        XCTAssertTrue(NotesIdentity.isNotes(NotesIdentity.storeKey))
        XCTAssertFalse(NotesIdentity.isNotes(peer))
        XCTAssertEqual(NotesIdentity.storeKey.uuidString.lowercased(), "00000000-0000-4000-8000-6e6f74657321")
        XCTAssertEqual(NotesIdentity.serverPeer(forStoreKey: NotesIdentity.storeKey, me: me), me)
        XCTAssertEqual(NotesIdentity.serverPeer(forStoreKey: peer, me: me), peer)
        XCTAssertEqual(NotesIdentity.storeKey(forServerPeer: me, me: me), NotesIdentity.storeKey)
        XCTAssertEqual(NotesIdentity.storeKey(forServerPeer: peer, me: me), peer)
        XCTAssertEqual(LocalMessageStore.notesPeerID, NotesIdentity.storeKey)
    }

    func testTrackerRejectsListedPeerConversation() {
        let tracker = SelfConversationTracker()
        XCTAssertNil(tracker.known)
        tracker.remember(selfChat)
        XCTAssertEqual(tracker.known, selfChat)
        XCTAssertTrue(tracker.maybeSelfConversation(conversationID: selfChat, senderID: me, me: me, listed: [selfChat]))
        XCTAssertFalse(tracker.maybeSelfConversation(conversationID: selfChat, senderID: peer, me: me, listed: [selfChat]))
        XCTAssertFalse(tracker.maybeSelfConversation(conversationID: other, senderID: me, me: me, listed: [selfChat, other]))
        XCTAssertTrue(tracker.maybeSelfConversation(conversationID: other, senderID: me, me: me, listed: [selfChat]))
        tracker.forget()
        XCTAssertNil(tracker.known)
        // After forgetting, the old self conversation is only a candidate when unlisted.
        XCTAssertFalse(tracker.maybeSelfConversation(conversationID: selfChat, senderID: me, me: me, listed: [selfChat]))
    }
}
