import CryptoKit
import XCTest
@testable import shroud

@MainActor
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

    // MARK: - The "n" extension point

    func testWithNoteDataAttachesN() {
        let message = MessagingController.ChatMessage(
            id: UUID(), peerUserID: NotesIdentity.storeKey, senderUserID: UUID(), text: "hi",
            createdAt: Date(), isMine: true, deleted: false
        )
        let noted = NoteCodec.withNoteData(message, plaintext: Data(#"{"t":"text","c":"hi","n":{"x":1,"tags":["a"],"on":true}}"#.utf8))
        XCTAssertEqual(noted.note, ["x": .number(1), "tags": .array([.string("a")]), "on": .bool(true)])
        XCTAssertEqual(NoteCodec.withNoteData(message, plaintext: Data(#"{"t":"text","c":"hi"}"#.utf8)), message)
        XCTAssertEqual(NoteCodec.withNoteData(message, plaintext: Data("plain".utf8)), message)
    }

    func testV1SendsNoNoteData() {
        XCTAssertNil(NoteCodec.envelopeExtras())
        XCTAssertNil(NoteCodec.envelopeExtras(note: [:]))
        let (wire, _) = NoteCodec.textWire(body: "hi", replyTo: nil, linkPreview: nil)
        XCTAssertEqual(wire, MessagingController.textWire(body: "hi", replyTo: nil, linkPreview: nil).wire)
        XCTAssertFalse(wire.contains(#""n""#))
    }

    func testNoteDataIsSealedUnderNAndReadersWithoutTheHookShowTheBody() throws {
        let (wire, _) = NoteCodec.textWire(body: "hi", replyTo: nil, linkPreview: nil, note: ["x": .number(1)])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
        XCTAssertEqual(object["t"] as? String, "text")
        XCTAssertEqual(object["c"] as? String, "hi")
        XCTAssertEqual((object["n"] as? [String: Any])?["x"] as? Int, 1)
        // A reader without the hook (any build's text parser) still shows the body.
        XCTAssertEqual(MessageTextPayload.parse(wire).body, "hi")
        // Binding the recipient for the send keeps the note data.
        XCTAssertTrue(MessageTextPayload.bound(wire, to: UUID()).contains(#""n":{"x":1}"#))
    }

    /// Note data survives the local store; rows written before it load without it.
    func testNoteDataRoundTripsThroughTheStore() throws {
        var message = MessagingController.ChatMessage(
            id: UUID(), peerUserID: NotesIdentity.storeKey, senderUserID: UUID(), text: "hi",
            createdAt: Date(timeIntervalSince1970: 1_000), isMine: true, deleted: false
        )
        message.note = ["x": .number(1), "deep": .object(["y": .null])]
        let stored = LocalMessageStore.StoredMessage.from(message)
        let data = try JSONEncoder().encode(stored)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""note":{"#))
        let decoded = try JSONDecoder().decode(LocalMessageStore.StoredMessage.self, from: data)
        let loaded = decoded.toChatMessage(media: LocalMediaCache(), historyKey: SymmetricKey(size: .bits256))
        XCTAssertEqual(loaded.note, message.note)

        // A row from before note data: the key is simply absent.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["note"] = nil
        let old = try JSONDecoder().decode(
            LocalMessageStore.StoredMessage.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(old.note)
    }

    /// `fromServer` keeps the note data the decode hook attached.
    func testFromServerKeepsNoteData() {
        var message = MessagingController.ChatMessage(
            id: UUID(), peerUserID: UUID(), senderUserID: UUID(), text: "hi",
            createdAt: Date(), isMine: true, deleted: false
        )
        message.note = ["x": .number(1)]
        XCTAssertEqual(NoteCodec.fromServer(message).note, ["x": .number(1)])
    }
}
