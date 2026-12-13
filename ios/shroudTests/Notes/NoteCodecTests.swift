import XCTest
@testable import shroud

final class NoteCodecTests: XCTestCase {
    func testStripLegacyTodoOnlyExactMarker() {
        XCTAssertEqual(NoteCodec.stripLegacyTodo("[todo:0]Buy milk"), "Buy milk")
        XCTAssertEqual(NoteCodec.stripLegacyTodo("[todo:1]Done"), "Done")
        XCTAssertEqual(NoteCodec.stripLegacyTodo("[todo:2]x"), "[todo:2]x")
        XCTAssertEqual(NoteCodec.stripLegacyTodo("Buy [todo:0]"), "Buy [todo:0]")
    }

    func testNoteDataReadsNKey() {
        let n = NoteCodec.noteData(fromPlaintext: #"{"t":"text","c":"hi","n":{"pin":true}}"#)
        XCTAssertEqual(n?.count, 1)
        XCTAssertEqual(n?["pin"] as? Bool, true)
        XCTAssertNil(NoteCodec.noteData(fromPlaintext: #"{"t":"text","c":"hi"}"#))
        XCTAssertNil(NoteCodec.noteData(fromPlaintext: "plain"))
        XCTAssertNil(NoteCodec.noteData(fromPlaintext: #"{"t":"text","c":"hi","n":[1]}"#))
    }

    func testTextPayloadIgnoresNKey() {
        let parsed = MessageTextPayload.parse(#"{"t":"text","c":"hi","n":{"x":1}}"#)
        XCTAssertEqual(parsed.body, "hi")
        XCTAssertNil(parsed.replyTo)
    }

    func testFromServerRekeysAndStrips() {
        let me = UUID()
        let id = UUID()
        let message = MessagingController.ChatMessage(
            id: id, peerUserID: me, senderUserID: me, text: "[todo:1]x",
            createdAt: Date(timeIntervalSince1970: 1_000), createdAtWire: "wire",
            isMine: false, deleted: false, receipt: .sending, kind: .text
        )
        let out = NoteCodec.fromServer(message)
        XCTAssertEqual(out.peerUserID, NotesIdentity.storeKey)
        XCTAssertEqual(out.id, id)
        XCTAssertEqual(out.text, "x")
        XCTAssertTrue(out.isMine)
        XCTAssertEqual(out.receipt, .sent)
        XCTAssertEqual(out.kind, .text)
        XCTAssertEqual(out.createdAtWire, "wire")

        let image = MessagingController.ChatMessage(
            id: UUID(), peerUserID: me, senderUserID: me, text: "[todo:0]Photo",
            createdAt: Date(), isMine: true, deleted: false, kind: .image
        )
        XCTAssertEqual(NoteCodec.fromServer(image).text, "[todo:0]Photo")
    }
}
