import Foundation
import Testing
@testable import shroud

/// Which note plays after one that reached its end (`docs/voice-takes.md`, "Playback"): the next
/// note of the same take and nothing else.
@MainActor
struct VoiceTakeSequenceTests {
    private let chat = UUID()
    private let alice = UUID()
    private let bob = UUID()
    private let take = "0b0e3a52-6a1f-4c0e-9b61-1f6d3c1a7e55"

    private func note(
        _ takeID: String? = nil,
        _ part: Int = 0,
        of count: Int = 0,
        from sender: UUID? = nil,
        in peer: UUID? = nil,
        kind: MessagingController.ChatMessageKind = .voice,
        deleted: Bool = false
    ) -> MessagingController.ChatMessage {
        MessagingController.ChatMessage(
            id: UUID(),
            peerUserID: peer ?? chat,
            senderUserID: sender ?? alice,
            text: "Voice message",
            createdAt: Date(),
            isMine: false,
            deleted: deleted,
            kind: kind,
            voiceTake: takeID.flatMap { VoiceTakePlace(id: $0, part: part, count: count) }
        )
    }

    @Test
    func aNoteIsFollowedByTheNextNoteOfItsTake() {
        let thread = [note(take, 1, of: 3), note(take, 2, of: 3), note(take, 3, of: 3)]
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread)?.id == thread[1].id)
        #expect(VoiceTakeSequence.next(after: thread[1].id, in: thread)?.id == thread[2].id)
    }

    @Test
    func nothingFollowsTheLastNoteOfATake() {
        let thread = [note(take, 1, of: 2), note(take, 2, of: 2), note(), note("other", 1, of: 2)]
        #expect(VoiceTakeSequence.next(after: thread[1].id, in: thread) == nil)
    }

    @Test
    func nothingFollowsAnOrdinaryNote() {
        let thread = [note(), note(), note(take, 1, of: 2), note(take, 2, of: 2)]
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread) == nil)
        #expect(VoiceTakeSequence.next(after: thread[1].id, in: thread) == nil)
    }

    /// Other messages may arrive between two notes of a take; the take still plays on, and
    /// never into them.
    @Test
    func messagesBetweenTheNotesAreSkipped() {
        let thread = [
            note(take, 1, of: 2), note(), note("other", 2, of: 2), note(kind: .text), note(take, 2, of: 2),
        ]
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread)?.id == thread[4].id)
    }

    @Test
    func playbackNeverCrossesIntoAnotherTake() {
        let thread = [note(take, 1, of: 2), note("other", 2, of: 2), note("other", 1, of: 2)]
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread) == nil)
    }

    /// A take id is the sender's word: someone else using the same one does not join the take.
    @Test
    func anotherSenderWithTheSameTakeIDIsIgnored() {
        let thread = [note(take, 1, of: 2, from: alice), note(take, 2, of: 2, from: bob)]
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread) == nil)
    }

    @Test
    func aNoteInAnotherChatIsIgnored() {
        let thread = [note(take, 1, of: 2), note(take, 2, of: 2, in: UUID())]
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread) == nil)
    }

    @Test
    func aMissingNextNoteStopsPlayback() {
        let thread = [note(take, 1, of: 3), note(take, 3, of: 3)]
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread) == nil)
        #expect(VoiceTakeSequence.next(after: UUID(), in: thread) == nil)
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: []) == nil)
    }

    @Test
    func aDeletedNoteOrOneThatIsNotAVoiceNoteDoesNotFollow() {
        let deleted = [note(take, 1, of: 2), note(take, 2, of: 2, deleted: true)]
        #expect(VoiceTakeSequence.next(after: deleted[0].id, in: deleted) == nil)
        let photo = [note(take, 1, of: 2), note(take, 2, of: 2, kind: .image)]
        #expect(VoiceTakeSequence.next(after: photo[0].id, in: photo) == nil)
    }

    /// Malformed fields never become a place (`VoiceTakePlace.init?`), so such a note is an
    /// ordinary one: nothing follows it and it follows nothing.
    @Test
    func malformedFieldsMeanAnOrdinaryNote() {
        #expect(VoiceTakePlace(id: take, part: 3, count: 2) == nil)
        #expect(VoiceTakePlace(id: take, part: 1, count: 1) == nil)
        #expect(VoiceTakePlace(id: "", part: 1, count: 2) == nil)
        let thread = [note(take, 1, of: 2), note(take, 3, of: 2), note(take, 0, of: 2)]
        #expect(thread[1].voiceTake == nil)
        #expect(VoiceTakeSequence.next(after: thread[0].id, in: thread) == nil)
        #expect(VoiceTakeSequence.next(after: thread[1].id, in: thread) == nil)
    }

    /// The note that follows is the one sent after the finished one, when a sender repeats a place.
    @Test
    func aRepeatedPlaceFollowsInThreadOrder() {
        let thread = [note(take, 2, of: 2), note(take, 1, of: 2), note(take, 2, of: 2)]
        #expect(VoiceTakeSequence.next(after: thread[1].id, in: thread)?.id == thread[2].id)
    }
}
