import XCTest
@testable import shroud

final class NotesPolicyTests: XCTestCase {
    func testPolicyNotesAllFalse() {
        let p = NotesPolicy.policy(for: NotesIdentity.storeKey)
        XCTAssertEqual(p, .notes)
        let flags = [p.showsReceipts, p.sendsTyping, p.showsPresence, p.allowsCalls, p.allowsMute,
                     p.allowsReactions, p.countsUnread, p.allowsDeleteForEveryone, p.prunedByRetention]
        XCTAssertEqual(flags.count, 9)
        XCTAssertTrue(flags.allSatisfy { !$0 })
    }

    func testPolicyPeerAllTrue() {
        let p = NotesPolicy.policy(for: UUID())
        XCTAssertEqual(p, .peer)
        let flags = [p.showsReceipts, p.sendsTyping, p.showsPresence, p.allowsCalls, p.allowsMute,
                     p.allowsReactions, p.countsUnread, p.allowsDeleteForEveryone, p.prunedByRetention]
        XCTAssertTrue(flags.allSatisfy { $0 })
    }

    func testPresentationCopy() {
        XCTAssertEqual(NotesPresentation.title, "Notes to me")
        XCTAssertEqual(NotesPresentation.subtitle, "Only you · end-to-end encrypted")
        XCTAssertEqual(NotesPresentation.emptyLine, "Personal notes, photos & files")
    }
}
