import Foundation

/// A voice note's place in a take: one recording that ran past the longest note and was sent as
/// several notes that play as one (`docs/voice-takes.md`).
///
/// Human: On the wire these are the payload fields `tk`, `tp` and `tn`. They are the sender's
/// word, so a value only exists when all three are well-formed; anything else is an ordinary note.
/// Agent: Built by `read(tk:tp:tn:)` (received) or `places(forNotes:)` (sent). Stored with the
/// message (`LocalMessageStore.StoredMessage`), so a failed note keeps its place for a retry.
nonisolated struct VoiceTakePlace: Codable, Equatable, Hashable, Sendable {
    /// `tk`: the take's id, the same in every note of the take.
    let id: String
    /// `tp`: this note's place in the take, from 1.
    let part: Int
    /// `tn`: how many notes the take has.
    let count: Int

    enum CodingKeys: String, CodingKey {
        case id = "tk"
        case part = "tp"
        case count = "tn"
    }

    /// The longest `tk` a reader keeps, in UTF-16 units as the web and Android count them.
    static let maxIDLength = 64
    /// The most notes a take may claim.
    static let maxCount = 1000

    /// Nil unless the three values are well-formed: a non-empty `id` of at most 64 characters,
    /// `count` from 2 to 1000 and `part` from 1 to `count`.
    init?(id: String, part: Int, count: Int) {
        guard !id.isEmpty, id.utf16.count <= Self.maxIDLength,
              (2...Self.maxCount).contains(count),
              (1...count).contains(part)
        else { return nil }
        self.id = id
        self.part = part
        self.count = count
    }

    /// True when another note follows this one in its take.
    var hasNext: Bool { part < count }

    /// The place read from a received payload's raw JSON values.
    ///
    /// Human: A number must be a whole JSON number; a string, a boolean or a fraction is not an
    /// integer, and the note is then an ordinary one.
    static func read(tk: Any?, tp: Any?, tn: Any?) -> VoiceTakePlace? {
        guard let id = tk as? String, let part = integer(tp), let count = integer(tn) else { return nil }
        return VoiceTakePlace(id: id, part: part, count: count)
    }

    /// The places of a take of `count` notes, oldest first, under a new random id.
    ///
    /// Human: A take of one note has no place, so an ordinary voice note is unchanged on the wire.
    /// A take longer than a reader would accept (over 1000 notes, two weeks of audio) goes out as
    /// ordinary notes too.
    static func places(forNotes count: Int, id: String = UUID().uuidString.lowercased()) -> [VoiceTakePlace?] {
        guard count >= 1 else { return [] }
        return (1...count).map { VoiceTakePlace(id: id, part: $0, count: count) }
    }

    private static func integer(_ value: Any?) -> Int? {
        // JSONSerialization hands over booleans as NSNumber too.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) <= Double(Self.maxCount) else { return nil }
        return number.intValue
    }
}

/// Which note plays after one that reached its end (`docs/voice-takes.md`, "Playback").
///
/// Human: Only the next note of the same take follows: the message in the same chat, from the
/// same sender, with the same take id and the next place. After the last note of a take, and
/// after an ordinary note, nothing follows, and playback never runs on into another take.
/// Agent: Pure. READS the thread only; whether the note's audio is available is the caller's
/// question (`MessagingController.voiceNoteFollowing`).
enum VoiceTakeSequence {
    static func next(
        after finishedID: UUID,
        in thread: [MessagingController.ChatMessage]
    ) -> MessagingController.ChatMessage? {
        guard let index = thread.firstIndex(where: { $0.id == finishedID }),
              let place = thread[index].voiceTake, place.hasNext
        else { return nil }
        let finished = thread[index]
        func follows(_ message: MessagingController.ChatMessage) -> Bool {
            message.kind == .voice
                && !message.deleted
                && message.peerUserID == finished.peerUserID
                // A take id is only the sender's word: someone else's note never joins the take.
                && message.senderUserID == finished.senderUserID
                && message.voiceTake?.id == place.id
                && message.voiceTake?.part == place.part + 1
        }
        // The next note was sent after this one; an out-of-order thread is still searched whole.
        return thread[(index + 1)...].first(where: follows) ?? thread[..<index].first(where: follows)
    }
}

/// What a retry of a failed voice note sends (`MessagingController.retryFailedVoice`).
///
/// Human: A retry is the first attempt again, not a new message: the same audio, duration,
/// waveform and quote, the same place in its take, and the same client message id, so a note
/// whose first attempt did reach the server and only lost its answer is not sent twice. Only a
/// note of mine that failed is retried; one that is deleted, already sent or on its way is left
/// alone, which is also what makes a second tap on Retry harmless.
/// Agent: Pure. READS the thread and, when the bubble holds no audio, the sealed local cache
/// through `cachedAudio`.
enum VoiceNoteRetry {
    struct Attempt: Equatable {
        /// The first attempt's client message id: the failed bubble's id.
        let clientMessageID: UUID
        let audio: Data
        let durationMs: Int
        let waveform: [UInt8]?
        let transcript: String?
        let displayText: String
        let replyTo: MessageReplyReference?
        let take: VoiceTakePlace?
    }

    static func attempt(
        for messageID: UUID,
        in thread: [MessagingController.ChatMessage],
        cachedAudio: (UUID) -> Data?
    ) -> Attempt? {
        guard let message = thread.first(where: { $0.id == messageID }),
              message.isMine, message.kind == .voice, !message.deleted,
              message.receipt == .failed,
              let audio = message.voiceData ?? cachedAudio(messageID)
        else { return nil }
        return Attempt(
            clientMessageID: message.id,
            audio: audio,
            durationMs: message.voiceDurationMs ?? 0,
            waveform: message.voiceWaveform,
            transcript: message.transcript,
            displayText: message.text,
            replyTo: message.replyTo,
            take: message.voiceTake
        )
    }
}
