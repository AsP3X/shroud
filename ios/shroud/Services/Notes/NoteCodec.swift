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
            voiceTake: message.voiceTake
        )
    }
}
