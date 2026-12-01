import Foundation
import Testing
@testable import shroud

/// The note above the recording bar (`docs/voice-takes.md`, "Recording"): nothing during the
/// first note of a take, and from the second on which voice message the take continues as. The
/// web and Android show the same words.
struct VoiceLimitNoticeTests {
    @Test func thereIsNoNoteDuringTheFirstNote() {
        #expect(VoiceLimitNotice.at(note: 1) == nil)
        #expect(VoiceLimitNotice.at(note: 0) == nil)
    }

    @Test func fromTheSecondNoteOnItSaysWhichVoiceMessageTheTakeContinuesAs() {
        #expect(VoiceLimitNotice.at(note: 2) == VoiceLimitNotice(text: "Continues as voice message 2"))
        #expect(VoiceLimitNotice.at(note: 3)?.text == "Continues as voice message 3")
        #expect(VoiceLimitNotice.at(note: 12)?.text == "Continues as voice message 12")
    }

    /// A note is full at 20 minutes, which every receiver's download ceiling has room for.
    @Test func aNoteIsFullAtTwentyMinutes() {
        #expect(VoiceTakeFormat.standard.noteSeconds == 1_200)
        #expect(VoiceTakeFormat.standard.noteFrames == 1_200 * 44_100)
    }
}
