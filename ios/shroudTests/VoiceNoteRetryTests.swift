import Foundation
import Testing
@testable import shroud

/// Retrying a failed voice note (`MessagingController.retryFailedVoice`): the first attempt
/// again, under its client message id, and only for a note that did fail.
@MainActor
struct VoiceNoteRetryTests {
    private let peer = UUID()
    private let me = UUID()
    private let audio = Data("m4a".utf8)
    private let quote = MessageReplyReference(messageID: UUID(), senderUserID: UUID(), kind: .text, snippet: "when?")
    private let place = VoiceTakePlace(id: "0b0e3a52-6a1f-4c0e-9b61-1f6d3c1a7e55", part: 2, count: 3)

    private func note(
        id: UUID = UUID(),
        receipt: MessageReceiptStatus = .failed,
        isMine: Bool = true,
        deleted: Bool = false,
        kind: MessagingController.ChatMessageKind = .voice,
        voiceData: Data? = Data("m4a".utf8)
    ) -> MessagingController.ChatMessage {
        MessagingController.ChatMessage(
            id: id,
            peerUserID: peer,
            senderUserID: isMine ? me : peer,
            text: "Voice message",
            createdAt: Date(),
            isMine: isMine,
            deleted: deleted,
            receipt: receipt,
            kind: kind,
            voiceData: voiceData,
            voiceDurationMs: 1_200_000,
            voiceWaveform: [3, 200, 40],
            transcript: "see you at noon",
            sendError: "The network connection was lost.",
            pendingSync: true,
            replyTo: quote,
            voiceTake: place
        )
    }

    private func attempt(
        _ id: UUID,
        in thread: [MessagingController.ChatMessage],
        cache: [UUID: Data] = [:]
    ) -> VoiceNoteRetry.Attempt? {
        VoiceNoteRetry.attempt(for: id, in: thread) { cache[$0] }
    }

    /// The same client message id as the first attempt, so the server can tell a note it
    /// already has from a new one.
    @Test func aRetryIsTheFirstAttemptAgainUnderItsClientMessageID() throws {
        let failed = note()
        let retry = try #require(attempt(failed.id, in: [note(receipt: .sent), failed]))
        #expect(retry.clientMessageID == failed.id)
        #expect(retry.audio == audio)
        #expect(retry.durationMs == 1_200_000)
        #expect(retry.waveform == [3, 200, 40])
        #expect(retry.transcript == "see you at noon")
        #expect(retry.displayText == "Voice message")
    }

    /// A retried note of a longer recording is still that note of its take, and still answers
    /// the message it answered.
    @Test func aRetryKeepsTheTakeFieldsAndTheReply() throws {
        let failed = note()
        let retry = try #require(attempt(failed.id, in: [failed]))
        #expect(place != nil)
        #expect(retry.take == place)
        #expect(retry.replyTo == quote)
    }

    /// After a restart the bubble holds no audio; it is still in the sealed local cache.
    @Test func theAudioComesFromTheSealedCacheWhenTheBubbleHoldsNone() throws {
        let failed = note(voiceData: nil)
        let cached = Data("cached m4a".utf8)
        #expect(try #require(attempt(failed.id, in: [failed], cache: [failed.id: cached])).audio == cached)
        #expect(attempt(failed.id, in: [failed]) == nil)
    }

    /// Once the retry is on its way the note is no longer failed: a second tap sends nothing.
    @Test func aNoteThatIsOnItsWayIsNotSentASecondTime() {
        let sending = note(receipt: .sending)
        #expect(attempt(sending.id, in: [sending]) == nil)
    }

    /// A note that has since been sent is in the thread as sent, usually under the server's id.
    @Test func aNoteThatHasSinceBeenSentIsLeftAlone() {
        let failed = note()
        let sentUnderSameID = note(id: failed.id, receipt: .sent)
        #expect(attempt(failed.id, in: [sentUnderSameID]) == nil)
        #expect(attempt(failed.id, in: [note(receipt: .sent)]) == nil)
        for receipt in [MessageReceiptStatus.delivered, .read] {
            #expect(attempt(failed.id, in: [note(id: failed.id, receipt: receipt)]) == nil)
        }
    }

    @Test func aDeletedNoteIsLeftAlone() {
        let deleted = note(deleted: true)
        #expect(attempt(deleted.id, in: [deleted]) == nil)
    }

    @Test func onlyAVoiceNoteOfMineIsRetried() {
        let theirs = note(isMine: false)
        #expect(attempt(theirs.id, in: [theirs]) == nil)
        let photo = note(kind: .image)
        #expect(attempt(photo.id, in: [photo]) == nil)
        #expect(attempt(UUID(), in: [note()]) == nil)
    }
}
