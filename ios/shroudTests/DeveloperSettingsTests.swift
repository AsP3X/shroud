#if DEBUG
import Foundation
import Testing
@testable import shroud

/// Settings › Developer's rows, sizes, tap rules and notes, the test panel's text per state, and the
/// long-press menu's "Transcribe with test model" rule. Android's `DeveloperScreenStateTest` and
/// `MessageMenuActionTest` cases, translated. Pure: no view is rendered.
@MainActor
struct DeveloperSettingsTests {
    /// The delete removes only the 1.7B now; the 0.6B is the app's own model.
    @Test func theDeleteMessageSaysTheAppsModelStays() {
        #expect(DeveloperCopy.deleteMessage
            == "Removes the Qwen3-ASR 1.7B files from this phone and turns the test model off. The app's own model and Whisper models stay.")
    }

    // MARK: Rows

    @Test func rowsListQwenThenWhisperWithSizesAndStatus() {
        let rows = developerRows(installed: [.qwen3_0_6b, .base], downloading: nil)

        #expect(rows.map(\.model) == [.qwen3_0_6b, .qwen3_1_7b, .base, .small, .medium])
        #expect(rows.map(\.title) == [
            "Qwen3-ASR 0.6B", "Qwen3-ASR 1.7B", "Whisper Base", "Whisper Small", "Whisper Medium",
        ])
        // WhisperKit's downloads have no pinned size on iOS, so the Whisper rows show none.
        #expect(rows.map(\.size) == ["0.99 GB", "2.4 GB", nil, nil, nil])
        #expect(rows.map(\.status) == [.installed, .download, .installed, .download, .download])
        #expect(rows.map(\.note) == [nil, "Unofficial build. May not load on this phone.", nil, nil, nil])
    }

    @Test func theDownloadingModelShowsDownloading() {
        let rows = developerRows(installed: [], downloading: .qwen3_1_7b)
        #expect(rows.map(\.status) == [.download, .downloading, .download, .download, .download])
    }

    @Test func sizesAreTwoSignificantDigitsInDecimalUnits() {
        #expect(DeveloperCopy.size(987_015_347) == "0.99 GB")
        #expect(DeveloperCopy.size(2_404_222_421) == "2.4 GB")
        #expect(DeveloperCopy.size(1_000_000_000) == "1.0 GB")
        // Half up, and a carry into the next digit keeps two significant digits.
        #expect(DeveloperCopy.size(1_250_000_000) == "1.3 GB")
        #expect(DeveloperCopy.size(995_000_000) == "1.0 GB")
        #expect(DeveloperCopy.size(9_960_000_000) == "10 GB")
        #expect(DeveloperCopy.size(900_000_000) == "0.90 GB")
        #expect(DeveloperCopy.size(59_707_625) == "60 MB")
        #expect(DeveloperCopy.size(190_085_487) == "190 MB")
        #expect(DeveloperCopy.size(148_000_000) == "148 MB")
        #expect(DeveloperCopy.size(899_499_999) == "899 MB")
    }

    @Test func tappingARowDependsOnWhetherItsModelIsHere() {
        func row(_ model: TranscriptionModelID, _ status: DeveloperModelRow.Status) -> DeveloperModelRow {
            DeveloperModelRow(model: model, title: model.displayName, size: "1 MB", status: status, note: nil)
        }
        #expect(developerPick(row(.qwen3_0_6b, .installed)) == .select)
        #expect(developerPick(row(.base, .installed)) == .select)
        #expect(developerPick(row(.qwen3_1_7b, .download)) == .startDownload)
        // Whisper is downloaded in Settings › Transcription, never here: the row stays unselectable.
        #expect(developerPick(row(.small, .download)) == .whisperDownloadInSettings)
        // A running download is stopped with its Cancel button, not by tapping the row.
        #expect(developerPick(row(.qwen3_0_6b, .downloading)) == .nothing)
    }

    @Test func theNoteUnderARowIsItsFailureThenTheBusyHintThenItsOwnNote() {
        func row(_ model: TranscriptionModelID, note: String? = nil) -> DeveloperModelRow {
            DeveloperModelRow(model: model, title: model.displayName, size: "1 MB", status: .download, note: note)
        }
        let small = row(.qwen3_0_6b)
        let large = row(.qwen3_1_7b, note: "Unofficial build. May not load on this phone.")

        // While 0.6B downloads, a tap on 1.7B leaves the hint under 1.7B only.
        let busy = QwenDownloadState(downloading: .qwen3_0_6b, busyHintFor: .qwen3_1_7b)
        #expect(developerNote(large, download: busy) == DeveloperNote(text: "Another download is running.", isFailure: false))
        #expect(developerNote(small, download: busy) == nil)
        // Once the run ends the hint is gone and the row's own note is back.
        #expect(developerNote(large, download: QwenDownloadState())
            == DeveloperNote(text: "Unofficial build. May not load on this phone.", isFailure: false))

        let failed = QwenDownloadState(failedModel: .qwen3_0_6b, failure: "The download failed. Try again.")
        #expect(developerNote(small, download: failed) == DeveloperNote(text: "The download failed. Try again.", isFailure: true))
        #expect(developerNote(large, download: failed)
            == DeveloperNote(text: "Unofficial build. May not load on this phone.", isFailure: false))
    }

    @Test func theKeepOpenLineShowsOnlyWhileADownloadRuns() {
        #expect(developerDownloadFooter(QwenDownloadState(downloading: .qwen3_0_6b, fraction: 0.3))
            == "Keep Shroud open until the download finishes.")
        #expect(developerDownloadFooter(QwenDownloadState()) == nil)
        #expect(developerDownloadFooter(QwenDownloadState(failedModel: .qwen3_0_6b, failure: "Download cancelled.")) == nil)
    }

    @Test func statusTextNamesTheStateAndThePercent() {
        #expect(DeveloperCopy.status(.installed, fraction: 0) == "Installed")
        #expect(DeveloperCopy.status(.download, fraction: 0) == "Download")
        #expect(DeveloperCopy.status(.downloading, fraction: 0.424) == "Downloading 42%")
        #expect(DeveloperCopy.status(.downloading, fraction: 0) == "Downloading 0%")
        #expect(DeveloperCopy.status(.downloading, fraction: 1.7) == "Downloading 100%")
        #expect(DeveloperCopy.status(.downloading, fraction: .nan) == "Downloading 0%")
        #expect(DeveloperCopy.whisperDownloadHint == "Not on this phone. Whisper models are no longer downloaded.")
    }

    @Test func theDetailLineJoinsSizeAndStatusOrNamesWhereWhisperDownloads() {
        let rows = developerRows(installed: [.qwen3_0_6b, .base], downloading: .qwen3_1_7b)
        #expect(DeveloperCopy.detail(rows[0], fraction: 0) == "0.99 GB · Installed")
        #expect(DeveloperCopy.detail(rows[1], fraction: 0.5) == "2.4 GB · Downloading 50%")
        #expect(DeveloperCopy.detail(rows[2], fraction: 0) == "Installed")
        #expect(DeveloperCopy.detail(rows[3], fraction: 0) == "Not on this phone. Whisper models are no longer downloaded.")
    }

    // MARK: Panel

    private let result = TestTranscriptResult(
        modelName: "Qwen3-ASR 0.6B",
        text: "Kannst du mir bitte morgen das Buch mitbringen?",
        language: "de",
        audioSeconds: 12.4,
        decodeSeconds: 3.1,
        peakMemoryBytes: 1_500_000_000
    )

    @Test func thePanelTextFollowsTheState() {
        let name = "Qwen3-ASR 0.6B"
        let loading = testPanelLines(.loadingModel, selectedModelName: name)
        #expect(loading == TestPanelLines(header: "Test · Qwen3-ASR 0.6B", body: "Loading model…", detail: nil, copyText: nil))

        #expect(testPanelLines(.transcribing, selectedModelName: name).body == "Transcribing…")

        let failed = testPanelLines(.failed("This test model is not downloaded."), selectedModelName: name)
        #expect(failed.header == "Test · Qwen3-ASR 0.6B")
        #expect(failed.body == "This test model is not downloaded.")
        #expect(failed.detail == nil)
        #expect(failed.copyText == nil)

        let done = testPanelLines(.done(result), selectedModelName: "ignored")
        #expect(done.header == "Test · Qwen3-ASR 0.6B")
        #expect(done.body == result.text)
        #expect(done.detail == result.summaryLine)
        #expect(done.copyText == result.text + "\n" + result.summaryLine)
    }

    // MARK: Menu

    private func voice(
        mine: Bool = false,
        audio: Data? = Data(count: 4),
        deleted: Bool = false,
        transcript: String? = nil
    ) -> MessagingController.ChatMessage {
        MessagingController.ChatMessage(
            id: UUID(), peerUserID: UUID(), senderUserID: UUID(), text: "Voice message", createdAt: Date(),
            isMine: mine, deleted: deleted, kind: .voice, mediaObjectId: UUID(), voiceData: audio,
            transcript: transcript
        )
    }

    @Test func theMenuOffersTheTestItemOnlyForAVoiceNoteWhenATestModelIsSelected() {
        let model = TranscriptionModelID.qwen3_0_6b
        #expect(TestTranscriptionMenu.offers(voice(), testModel: model))
        #expect(TestTranscriptionMenu.offers(voice(mine: true), testModel: model), "sent notes too")
        #expect(TestTranscriptionMenu.offers(voice(transcript: "hello"), testModel: .base), "with a normal transcript already")

        #expect(!TestTranscriptionMenu.offers(voice(audio: nil), testModel: model), "audio not on this phone")
        #expect(!TestTranscriptionMenu.offers(voice(deleted: true), testModel: model), "a deleted note")
        let text = MessagingController.ChatMessage(
            id: UUID(), peerUserID: UUID(), senderUserID: UUID(), text: "hi", createdAt: Date(),
            isMine: false, deleted: false
        )
        #expect(!TestTranscriptionMenu.offers(text, testModel: model), "text")
        var image = voice()
        image.kind = .image
        #expect(!TestTranscriptionMenu.offers(image, testModel: model), "image")
        // Off (and a release build, which has no coordinator) is no model.
        #expect(!TestTranscriptionMenu.offers(voice(), testModel: nil))
    }

    @Test func theLanguageSwitchCopyMatchesAndroid() {
        #expect(DeveloperCopy.languageHint == "Tell the model the language")
        #expect(DeveloperCopy.languageHintSubtitle
            == "Uses the pinned language, else the chat's usual language, else the phone's. Off: the model detects it.")
        #expect(TestTranscription.languageHintKey == "transcription.test.languageHint")
    }

    @Test func theTestItemSitsBeforePinAndIsOtherwiseAbsent() {
        let base = MessageMenuAction.primary(canReply: true, canCopy: true)
        #expect(TestTranscriptionMenu.actions(base, offering: true)
            == [.reply, .copy, .transcribeWithTestModel, .pin, .forward, .delete])
        #expect(TestTranscriptionMenu.actions(base, offering: false) == base)
        #expect(TestTranscriptionMenu.actions(MessageMenuAction.primary(canShare: true), offering: true)
            == [.reply, .copy, .share, .transcribeWithTestModel, .pin, .forward, .delete])
        #expect(MessageMenuAction.transcribeWithTestModel.title == "Transcribe with test model")
    }

    // MARK: Structure

    /// The new debug UI names nothing that stores, shares, annotates, logs or writes a temp file.
    @Test func theDebugUISourcesNameNoSharingStorageLogOrTempFile() throws {
        let forbidden = [
            "LocalMessageStore", "TranscriptionLanguageMemory", "shareTranscript", "applyOwnVoiceTranscript",
            "MessageAnnotation", "VoiceTranscriber", "print(", "NSLog", "os_log", "Logger(",
            "temporaryDirectory", "NSTemporaryDirectory", "UIPasteboard.general.string",
        ]
        let root = try #require(Self.sourceRoot())
        for path in [
            "Services/Transcription/QwenDownloads.swift",
            "Features/Main/DeveloperSettingsView.swift",
            "Features/Main/TestTranscriptionMenu.swift",
            "ShroudUI/Components/TestTranscriptPanel.swift",
        ] {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            #expect(text.hasPrefix("#if DEBUG"), "\(path) must be debug-only as a whole")
            for token in forbidden {
                #expect(!text.contains(token), "\(path) mentions \(token)")
            }
        }
    }

    /// `ios/shroud/`, found by walking up from this file.
    private static func sourceRoot(from file: String = #filePath) -> URL? {
        var directory = URL(fileURLWithPath: file).deletingLastPathComponent()
        while directory.path != "/" {
            let candidate = directory.appendingPathComponent("shroud/Services", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return directory.appendingPathComponent("shroud", isDirectory: true)
            }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }
}
#endif
