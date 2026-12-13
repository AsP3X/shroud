import Foundation

/// Reads and shapes a note as it comes from the server's self conversation.
///
/// Human: Older builds sent to-dos as text starting with `[todo:0]` / `[todo:1]`; they now show as
/// plain text with that marker removed. Nothing on the server is rewritten.
/// Agent: Note-only plaintext data lives under the optional `"n"` object of the text and media
/// envelopes; only this type reads it (`MessageTextPayload.parse` ignores it).
nonisolated enum NoteCodec {
    /// Length of the `[todo:0]` / `[todo:1]` marker.
    private static let legacyMarkerLength = 8

    /// Removes the 8-character `[todo:0]` / `[todo:1]` marker older to-do notes start with.
    static func stripLegacyTodo(_ text: String) -> String {
        guard text.hasPrefix("[todo:0]") || text.hasPrefix("[todo:1]") else { return text }
        return String(text.dropFirst(legacyMarkerLength))
    }

    /// The note-only `n` object inside a text or media envelope, or nil when there is none.
    static func noteData(fromPlaintext plaintext: String) -> [String: Any]? {
        let trimmed = plaintext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["n"] as? [String: Any]
    }

    /// Decode hook: the note-only data of a self-conversation message's opened plaintext,
    /// attached as `note`. A plaintext without `"n"` leaves the message as it is.
    ///
    /// Agent: Called once, from `MessageDecoder.decodeChecked` for the Notes chat (peer = me).
    static func withNoteData(
        _ message: MessagingController.ChatMessage,
        plaintext: Data
    ) -> MessagingController.ChatMessage {
        guard let text = String(data: plaintext, encoding: .utf8),
              let n = noteData(fromPlaintext: text)
        else { return message }
        var noted = message
        noted.note = NoteValue.object(from: n)
        return noted
    }

    /// Encode hook: the keys a note's envelope carries beyond the ordinary text shape.
    ///
    /// Human: v1 sends no note data, so this returns nil and the wire is unchanged. A feature
    /// that stores note data passes it here and it is sealed as `"n"`.
    static func envelopeExtras(note: [String: NoteValue]? = nil) -> [String: Any]? {
        guard let note, !note.isEmpty else { return nil }
        return ["n": note.mapValues(\.jsonObject)]
    }

    /// The plaintext of a text note: the ordinary text wire (quote, preview) plus
    /// `envelopeExtras`. The recipient (`to`) is bound later by the send, like any text.
    ///
    /// Agent: The single Notes text send (`NotesSync.sendText`) seals this. Main actor, like the
    /// shared `MessagingController.textWire` it builds on.
    @MainActor
    static func textWire(
        body: String,
        replyTo: MessageReplyReference?,
        linkPreview: LinkPreview?,
        note: [String: NoteValue]? = nil
    ) -> (wire: String, sealedPreview: LinkPreview?) {
        let (wire, sealedPreview) = MessagingController.textWire(
            body: body,
            replyTo: replyTo,
            linkPreview: linkPreview
        )
        guard let extras = envelopeExtras(note: note) else { return (wire, sealedPreview) }
        return (adding(extras, to: wire, body: body), sealedPreview)
    }

    /// `wire` as a text envelope with `extras` added; the envelope's own keys always win.
    private static func adding(_ extras: [String: Any], to wire: String, body: String) -> String {
        var object: [String: Any] = ["t": MessageTextPayload.kind, "c": body]
        if let data = wire.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           parsed["t"] as? String == MessageTextPayload.kind
        {
            object = parsed
        }
        for (key, value) in extras where object[key] == nil {
            object[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return wire }
        return text
    }

    /// A message read from the server's self conversation, ready for the Notes thread.
    ///
    /// Human: Re-keys it under the Notes sentinel, marks it mine and sent, and shows legacy
    /// to-do text as plain text.
    /// Agent: Mirrors the field set the old `notesMessageFromServer` carried over; transient
    /// local state (`sendError`, `pendingSync`, `reactions`) is not copied.
    static func fromServer(_ message: MessagingController.ChatMessage) -> MessagingController.ChatMessage {
        MessagingController.ChatMessage(
            id: message.id,
            peerUserID: NotesIdentity.storeKey,
            senderUserID: message.senderUserID,
            text: message.kind == .text ? stripLegacyTodo(message.text) : message.text,
            createdAt: message.createdAt,
            createdAtWire: message.createdAtWire,
            isMine: true,
            deleted: message.deleted,
            receipt: .sent,
            kind: message.kind,
            mediaObjectId: message.mediaObjectId,
            imageWidth: message.imageWidth,
            imageHeight: message.imageHeight,
            imageData: message.imageData,
            previewData: message.previewData,
            mediaByteCount: message.mediaByteCount,
            voiceData: message.voiceData,
            videoData: message.videoData,
            voiceDurationMs: message.voiceDurationMs,
            voiceWaveform: message.voiceWaveform,
            transcript: message.transcript,
            replyTo: message.replyTo,
            linkPreview: message.linkPreview,
            fileName: message.fileName,
            fileStored: message.fileStored,
            filePageCount: message.filePageCount,
            fileTitle: message.fileTitle,
            fileArtist: message.fileArtist,
            voiceTake: message.voiceTake,
            note: message.note
        )
    }
}

/// A JSON value inside a note's `"n"` data, kept as it was sealed so it can be stored and compared.
///
/// Human: Each future note feature adds a sub-key inside `"n"`; values this build does not know
/// are kept as they are (stored with the note, never shown).
/// Agent: Codable as plain JSON, so a stored row holds `{"x":1}`, not an enum encoding.
nonisolated enum NoteValue: Codable, Equatable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([NoteValue])
    case object([String: NoteValue])
    case null

    /// A `JSONSerialization` value; nil for anything JSON cannot hold.
    init?(any value: Any) {
        switch value {
        case let number as NSNumber:
            // JSONSerialization hands booleans over as NSNumber too.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            self = .array(array.compactMap(NoteValue.init(any:)))
        case let object as [String: Any]:
            self = .object(NoteValue.object(from: object))
        case is NSNull:
            self = .null
        default:
            return nil
        }
    }

    /// A `JSONSerialization` object as note data; values JSON cannot hold are left out.
    static func object(from object: [String: Any]) -> [String: NoteValue] {
        object.compactMapValues(NoteValue.init(any:))
    }

    /// The value as `JSONSerialization` writes it.
    var jsonObject: Any {
        switch self {
        case let .string(value): return value
        case let .number(value): return value
        case let .bool(value): return value
        case let .array(values): return values.map(\.jsonObject)
        case let .object(values): return values.mapValues(\.jsonObject)
        case .null: return NSNull()
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([NoteValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: NoteValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .array(values): try container.encode(values)
        case let .object(values): try container.encode(values)
        case .null: try container.encodeNil()
        }
    }
}
