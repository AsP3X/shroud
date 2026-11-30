#if DEBUG
import Foundation

/// Debug builds only: the long-press menu's "Transcribe with test model".
///
/// Human: Offered for a voice note whose decrypted audio is already in memory on this phone (the
/// same `voiceData` the transcript button needs), sent or received, with or without a normal
/// transcript, while a test model is chosen in Settings › Developer. The action reads that `Data`
/// from the message value and hands it to the test coordinator; it calls nothing that shares,
/// stores or annotates, and writes no file.
/// Agent: READS `message.kind/deleted/voiceData` (a value, no I/O); CALLS
/// `TestTranscription.run(messageID:audioData:)` only.
enum TestTranscriptionMenu {
    /// Whether the menu offers the item for `message`. `testModel` is nil for Off.
    static func offers(_ message: MessagingController.ChatMessage, testModel: TranscriptionModelID?) -> Bool {
        testModel != nil && message.kind == .voice && !message.deleted && message.voiceData != nil
    }

    /// `base` with the test item before "Pin" when `offering` (after Copy, Copy Link and Share, as
    /// on Android); `base` unchanged otherwise.
    static func actions(_ base: [MessageMenuAction], offering: Bool) -> [MessageMenuAction] {
        guard offering else { return base }
        var actions = base
        let index = actions.firstIndex(of: .pin) ?? actions.endIndex
        actions.insert(.transcribeWithTestModel, at: index)
        return actions
    }

    /// Runs the chosen test model on `message`'s audio, when the item is offered for it.
    /// `coordinator` defaults to `TestTranscription.shared`.
    static func transcribe(_ message: MessagingController.ChatMessage, coordinator: TestTranscription? = nil) {
        let coordinator = coordinator ?? .shared
        guard offers(message, testModel: coordinator.selectedModel), let audio = message.voiceData else { return }
        coordinator.run(messageID: message.id.uuidString, audioData: audio)
    }
}
#endif
