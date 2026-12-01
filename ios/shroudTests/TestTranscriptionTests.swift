#if DEBUG
import Foundation
import Synchronization
import Testing
@testable import shroud

/// The test-transcription coordinator against fake engines: Android's `TestTranscriptionTest`
/// translated one to one, plus the iOS memory-warning entry point. Nothing here touches a store,
/// sharing or the language history. Ordering is driven by gates, the slot's waiter count and the
/// coordinator's own `waitUntilIdle`. The `until` helper pauses 1 ms between polls only to pace
/// them; no assertion depends on that pause.
@MainActor
struct TestTranscriptionTests {
    // MARK: Results

    @Test(.timeLimit(.minutes(1)))
    func aRunEndsInDoneWithCleanedTextAndTheModelName() async throws {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.qwen.set { $0.transcribeTime = .seconds(2) }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        let done = try #require(rig.done("m1"))
        #expect(done.text == "hello world")
        #expect(done.modelName == "Qwen3-ASR 0.6B")
        #expect(done.language == "en")
        #expect(abs(done.audioSeconds - 1.0) < 0.0001)
        #expect(done.peakMemoryBytes == 777)
    }

    @Test(.timeLimit(.minutes(1)))
    func emptyTextBecomesNoSpeechFound() async {
        let rig = await Rig.make()
        rig.qwen.set { $0.text = "   " }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed("No speech found"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aMissingModelFailsWithTheDownloadSentence() async {
        let rig = await Rig.make()
        rig.qwenInstalled = false
        rig.test.select(.qwen3_1_7b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed("This test model is not downloaded."))
        #expect(rig.decodes == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func anEngineErrorWithAFixedSentenceShowsItAndOtherErrorsAGenericOne() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.qwen.set { $0.failure = TranscriptionEngineError.unavailable }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed("On-device transcription is not available on this device."))
        rig.qwen.set { $0.failure = FakeError.carrying("/data/secret/path hello") }
        rig.test.run(messageID: "m2", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m2"] == .failed("The test model could not transcribe this note."))
    }

    /// Raw engine text (WhisperKit and CoreML descriptions can carry file paths) never reaches state.
    @Test(.timeLimit(.minutes(1)))
    func rawFailedTextOnTheWhisperFamilyBecomesTheGenericSentence() async {
        let rig = await Rig.make()
        rig.test.select(.base)
        rig.whisper.set { $0.failure = TranscriptionEngineError.failed("/var/x hello") }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed(TestTranscription.genericFailure))
    }

    @Test(.timeLimit(.minutes(1)))
    func rawFailedTextOnTheQwenFamilyBecomesTheGenericSentence() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.qwen.set { $0.failure = TranscriptionEngineError.failed("/var/x hello") }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed(TestTranscription.genericFailure))
    }

    @Test(.timeLimit(.minutes(1)))
    func aModelUnavailableErrorSaysTheTestModelIsNotDownloaded() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.qwen.set { $0.failure = TranscriptionEngineError.modelUnavailable }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed("This test model is not downloaded."))
    }

    @Test(.timeLimit(.minutes(1)))
    func theQwenEnginesFixedSentencePassesThroughUnchanged() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.qwen.set { $0.failure = TranscriptionEngineError.failed(SherpaQwenEngine.failedMessage) }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed(SherpaQwenEngine.failedMessage))
    }

    // MARK: Isolation

    /// Part 2, behavioural: the only effects of a run are its `states` entry, the two UserDefaults
    /// keys of the test path, and the calls on the injected fakes.
    @Test(.timeLimit(.minutes(1)))
    func aRunNeverTouchesStoreSharingOrLanguageHistory() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.events.all == [
            "decode", "sherpa-qwen3-test prepare qwen3-0.6b", "sherpa-qwen3-test transcribe", "sherpa-qwen3-test transcribe end",
        ])
        #expect(rig.decodes == 1)
        #expect(Set(rig.test.states.keys) == ["m1"])
        // The test engine's own ready marker, never the app's `transcription.sherpa-qwen3.ready`.
        #expect(rig.writtenKeys == ["transcription.test.model", "transcription.sherpa-qwen3-test.ready"])
    }

    /// Part 1, structural: the coordinator cannot reach what it never names, and names nothing that
    /// logs or writes a temp file.
    @Test func theCoordinatorSourceNamesNoStoreSharingOrLanguageHistoryAndWritesNoFiles() throws {
        let forbidden = [
            "MessagingController", "LocalMessageStore", "TranscriptionLanguageMemory", "shareTranscript",
            "applyOwnVoiceTranscript", "MessageAnnotation", "print(", "NSLog", "os_log", "Logger(",
            "temporaryDirectory", "NSTemporaryDirectory",
        ]
        let folder = try #require(Self.transcriptionSourceFolder())
        for name in ["TestTranscription.swift", "TestTranscriptResult.swift"] {
            let file = folder.appendingPathComponent(name)
            #expect(FileManager.default.fileExists(atPath: file.path), "\(file.path) must exist")
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.isEmpty)
            for token in forbidden {
                #expect(!Self.names(token, in: text), "\(name) mentions \(token)")
            }
        }
    }

    /// True when `token` appears in `text` as a name of its own: not preceded by a letter, digit or
    /// underscore, so `print(` matches a call but not the end of `memoryFootprint(`.
    private static func names(_ token: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: token, range: searchStart ..< text.endIndex) {
            if range.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: range.lowerBound)]
            if !(before.isLetter || before.isNumber || before == "_") { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// The matcher itself: a call is found, a longer name ending in the token is not.
    @Test func theNameMatcherFindsCallsButNotLongerNames() {
        #expect(Self.names("print(", in: "x\n    print(1)"))
        #expect(Self.names("print(", in: "print(1)"))
        #expect(Self.names("LocalMessageStore", in: "let s: LocalMessageStore"))
        #expect(!Self.names("print(", in: "memoryFootprint()"))
    }

    /// `ios/shroud/Services/Transcription/`, found by walking up from this file.
    private static func transcriptionSourceFolder(from file: String = #filePath) -> URL? {
        var directory = URL(fileURLWithPath: file).deletingLastPathComponent()
        while directory.path != "/" {
            let candidate = directory.appendingPathComponent("shroud/Services/Transcription", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }

    // MARK: Engines and requests

    @Test(.timeLimit(.minutes(1)))
    func aQwenModelUsesTheQwenEngineAndAWhisperModelTheTestWhisperEngine() async throws {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "q", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        rig.test.select(.base)
        rig.test.run(messageID: "w", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.events.all.contains("sherpa-qwen3-test transcribe"))
        #expect(rig.events.all.contains("whisperkit-test prepare base"))
        #expect(rig.events.all.contains("whisperkit-test transcribe"))
        #expect(try #require(rig.done("w")).modelName == "Whisper Base")
        #expect(rig.qwen.unloads == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aWhisperTestModelGetsTheGlobalPinAndIgnoresTheHint() async {
        let rig = await Rig.make()
        rig.pin = "de"
        rig.test.select(.base)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: "fr")
        await rig.test.waitUntilIdle()
        #expect(rig.whisper.lastLanguage == "de")
        rig.pin = nil
        rig.test.run(messageID: "m2", audioData: Data(count: 10), languageHint: "fr")
        await rig.test.waitUntilIdle()
        #expect(rig.whisper.lastLanguage == nil)
        #expect(rig.whisper.requests == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func aQwenTestModelGetsTheCallersHintAndNotItsOwnPinRead() async {
        let rig = await Rig.make()
        rig.pin = "fr"
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: "de")
        await rig.test.waitUntilIdle()
        #expect(rig.qwen.lastLanguage == "de")
        rig.test.run(messageID: "m2", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.qwen.lastLanguage == nil, "no hint: the model detects, pin or not")
        #expect(rig.qwen.requests == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func aQwenResultNamesTheLanguageTheModelWasTold() async throws {
        let rig = await Rig.make()
        rig.qwen.set { $0.echoRequestLanguage = true }
        rig.test.select(.qwen3_1_7b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: "de")
        await rig.test.waitUntilIdle()
        #expect(try #require(rig.done("m1")).language == "de")
    }

    @Test(.timeLimit(.minutes(1)))
    func theMenuHandsItsHintToTheRun() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        let note = MessagingController.ChatMessage(
            id: UUID(), peerUserID: UUID(), senderUserID: UUID(), text: "Voice message", createdAt: Date(),
            isMine: false, deleted: false, kind: .voice, mediaObjectId: UUID(), voiceData: Data(count: 10)
        )
        TestTranscriptionMenu.transcribe(note, languageHint: "de", coordinator: rig.test)
        await rig.test.waitUntilIdle()
        #expect(rig.qwen.lastLanguage == "de")
    }

    @Test(.timeLimit(.minutes(1)))
    func theLanguageHintSwitchIsOnByDefaultAndKeepsRunsAndResults() async throws {
        let rig = await Rig.make()
        #expect(rig.test.languageHintEnabled)
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: "de")
        await rig.test.waitUntilIdle()
        let gate = Gate()
        rig.qwen.set { $0.gate = gate }
        rig.test.run(messageID: "m2", audioData: Data(count: 10), languageHint: "de")
        await until { rig.test.states["m2"] == .transcribing }

        rig.test.languageHintEnabled = false

        #expect(!rig.test.languageHintEnabled)
        #expect(rig.defaults.object(forKey: TestTranscription.languageHintKey) as? Bool == false)
        #expect(rig.done("m1") != nil)
        #expect(rig.test.states["m2"] == .transcribing)
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.done("m2") != nil)

        rig.test.languageHintEnabled = true
        #expect(rig.defaults.object(forKey: TestTranscription.languageHintKey) as? Bool == true)
        // A coordinator on the same defaults reads the stored value.
        rig.test.languageHintEnabled = false
        #expect(!rig.coordinator(qwen: rig.qwen).languageHintEnabled)
    }

    // MARK: Run lifecycle

    @Test(.timeLimit(.minutes(1)))
    func cancelStopsTheRunRemovesItsStateAndFreesTheSlot() async throws {
        let rig = await Rig.make()
        let gate = Gate()
        rig.qwen.set { $0.gate = gate }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test transcribe") }
        #expect(rig.test.states["m1"] == .transcribing)
        rig.test.cancel(messageID: "m1")
        #expect(rig.test.states.isEmpty)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
        #expect(try await rig.slot.run(.normal) { 1 } == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRunInProgressIsNotStartedTwiceButAFinishedOneRunsAgain() async {
        let rig = await Rig.make()
        let gate = Gate()
        rig.qwen.set { $0.gate = gate }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test transcribe") }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        #expect(rig.decodes == 1)
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.done("m1") != nil)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.decodes == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func clearCancelsEverythingAndEmptiesStates() async {
        let rig = await Rig.make()
        let gate = Gate()
        rig.qwen.set { $0.gate = gate }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        rig.test.run(messageID: "b", audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test transcribe") && rig.decodes == 2 }
        rig.test.clear()
        #expect(rig.test.states.isEmpty)
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func selectingOffReleasesTheTestEngineAndForgetsTheChoice() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.selectedModel == .qwen3_0_6b)
        rig.test.select(nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.selectedModel == nil)
        #expect(rig.defaults.object(forKey: "transcription.test.model") == nil)
        #expect(rig.test.states.isEmpty)
        #expect(rig.qwen.unloads == 1)
        rig.test.run(messageID: "b", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
    }

    /// iOS addition: choosing a different model cancels the runs and clears every state, as Off does.
    @Test(.timeLimit(.minutes(1)))
    func selectingAnotherModelCancelsRunsAndClearsStates() async {
        let rig = await Rig.make()
        let gate = Gate()
        rig.qwen.set { $0.gate = gate }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test transcribe") }
        rig.test.selectedModel = .qwen3_1_7b
        #expect(rig.test.states.isEmpty)
        #expect(rig.defaults.string(forKey: "transcription.test.model") == "qwen3-1.7b")
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func theStoredChoiceIsReadBackAndAnUnknownOneMeansOff() async {
        let rig = await Rig.make()
        rig.defaults.set("qwen3-1.7b", forKey: "transcription.test.model")
        #expect(rig.coordinator(qwen: nil).selectedModel == .qwen3_1_7b)
        rig.defaults.set("bogus", forKey: "transcription.test.model")
        #expect(rig.coordinator(qwen: nil).selectedModel == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func anAbsentQwenEngineFailsWithTheDownloadSentence() async {
        let rig = await Rig.make()
        let noQwen = rig.coordinator(qwen: nil)
        noQwen.select(.qwen3_0_6b)
        noQwen.run(messageID: "m", audioData: Data(count: 1), languageHint: nil)
        await noQwen.waitUntilIdle()
        #expect(noQwen.states["m"] == .failed("This test model is not downloaded."))
    }

    @Test(.timeLimit(.minutes(1)))
    func decodeTimeExcludesModelLoad() async throws {
        let rig = await Rig.make()
        rig.qwen.set {
            $0.prepareTime = .seconds(5)
            $0.transcribeTime = .seconds(2)
        }
        rig.decodeTime = .seconds(7)
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(abs(try #require(rig.done("m1")).decodeSeconds - 2.0) < 0.0001)
    }

    /// Between this run's `prepare` and its `transcribe` a normal job takes the slot for 100 s and
    /// evicts the test model, so `transcribe` waits and then loads again for 5 s. Only the engine's
    /// own 2 s `transcribe` counts.
    @Test(.timeLimit(.minutes(1)))
    func decodeTimeExcludesTheWaitForTheSlotAndTheReload() async throws {
        let rig = await Rig.make()
        rig.qwen.set {
            $0.prepareTime = .seconds(5)
            $0.transcribeTime = .seconds(2)
        }
        let prepareGate = Gate()
        rig.qwen.set { $0.prepareGate = prepareGate }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test prepare qwen3-0.6b") }
        let normalGate = Gate()
        let slot = rig.slot
        let normal = Task { try await slot.run(.normal) { try? await normalGate.wait(cancellable: false) } }
        await until { await slot.waitingCount == 1 }
        prepareGate.open()
        await until { rig.qwen.unloads == 1 }
        rig.clock.advance(by: .seconds(100))
        normalGate.open()
        try await normal.value
        await rig.test.waitUntilIdle()
        #expect(rig.events.count("sherpa-qwen3-test prepare qwen3-0.6b") == 2)
        #expect(abs(try #require(rig.done("a")).decodeSeconds - 2.0) < 0.0001)
    }

    @Test(.timeLimit(.minutes(1)))
    func anInstalledModelThatCannotLoadSaysSo() async {
        let rig = await Rig.make()
        rig.qwen.set { $0.prepareFailure = TranscriptionEngineError.modelLoadFailed }
        rig.test.select(.qwen3_1_7b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed("The test model could not be loaded on this phone."))
        #expect(TestTranscription.couldNotLoad == "The test model could not be loaded on this phone.")
        // Missing files keep their own sentence.
        rig.qwenInstalled = false
        rig.test.run(messageID: "m2", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m2"] == .failed("This test model is not downloaded."))
    }

    @Test(.timeLimit(.minutes(1)))
    func theLoadingStateShowsOnlyWhenTheModelIsNotYetPrepared() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        #expect(rig.test.states["a"] == .loadingModel)
        await rig.test.waitUntilIdle()
        let gate = Gate()
        rig.qwen.set { $0.gate = gate }
        rig.test.run(messageID: "b", audioData: Data(count: 10), languageHint: nil)
        #expect(rig.test.states["b"] == .transcribing)
        gate.open()
        await rig.test.waitUntilIdle()
    }

    // MARK: Late writes (atomic state writes)

    /// Parks a run inside the engine's `transcribe`; the wait ignores cancellation, so the run
    /// resumes after a cancel and tries to write its result.
    private func parkedRun(_ rig: Rig, _ id: String = "m1") async -> Gate {
        let gate = Gate()
        rig.qwen.set {
            $0.gate = gate
            $0.ignoreCancel = true
        }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: id, audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test transcribe") }
        #expect(rig.test.states[id] == .transcribing)
        return gate
    }

    @Test(.timeLimit(.minutes(1)))
    func aLateWriteAfterCancelDoesNotBringTheStateBack() async {
        let rig = await Rig.make()
        let gate = await parkedRun(rig)
        rig.test.cancel(messageID: "m1")
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.events.all.contains("sherpa-qwen3-test transcribe end"))
        #expect(rig.test.states.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLateWriteAfterClearDoesNotBringTheStateBack() async {
        let rig = await Rig.make()
        let gate = await parkedRun(rig)
        rig.test.clear()
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.events.all.contains("sherpa-qwen3-test transcribe end"))
        #expect(rig.test.states.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLateWriteAfterSelectingOffDoesNotBringTheStateBack() async {
        let rig = await Rig.make()
        let gate = await parkedRun(rig)
        rig.test.select(nil)
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.events.all.contains("sherpa-qwen3-test transcribe end"))
        #expect(rig.test.states.isEmpty)
    }

    /// The stale run's late `done` would land after the new run's last write: the new run sits in
    /// `.transcribing` (queued behind the stale one in the slot) while the stale one is released.
    /// Without the token check in `write` the state would be `.done`, so this fails under that mutation.
    @Test(.timeLimit(.minutes(1)))
    func aStaleJobsLateWriteDoesNotOverwriteTheNewRun() async throws {
        let rig = await Rig.make()
        let first = await parkedRun(rig)
        rig.test.cancel(messageID: "m1")
        let second = Gate()
        rig.qwen.set {
            $0.gate = second
            $0.ignoreCancel = false
            $0.text = "stale"
        }
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await until { rig.decodes == 2 }
        #expect(rig.test.states["m1"] == .transcribing)
        first.open()
        // The new run reaches the engine only after the stale one has left the slot, which is after
        // the stale one's write attempt.
        await until { rig.events.count("sherpa-qwen3-test transcribe") == 2 }
        #expect(rig.test.states["m1"] == .transcribing)
        #expect(rig.done("m1") == nil)
        rig.qwen.set { $0.text = "fresh" }
        second.open()
        await rig.test.waitUntilIdle()
        #expect(try #require(rig.done("m1")).text == "fresh")
    }

    /// Parks a run in `prepare` of a cold model, past the point where cancellation can reach it.
    private func parkedLoad(_ rig: Rig, _ id: String = "m1") async -> Gate {
        let gate = Gate()
        rig.qwen.set { $0.prepareGate = gate }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: id, audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test prepare qwen3-0.6b") }
        #expect(rig.test.states[id] == .loadingModel)
        return gate
    }

    @Test(.timeLimit(.minutes(1)))
    func aRunParkedInLoadingLeavesNoStateAfterCancel() async {
        let rig = await Rig.make()
        let gate = await parkedLoad(rig)
        rig.test.cancel(messageID: "m1")
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRunParkedInLoadingLeavesNoStateAfterClear() async {
        let rig = await Rig.make()
        let gate = await parkedLoad(rig)
        rig.test.clear()
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRunParkedInLoadingLeavesNoStateAfterSelectingOff() async {
        let rig = await Rig.make()
        let gate = await parkedLoad(rig)
        rig.test.select(nil)
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStaleJobFinishingItsLoadDoesNotOverwriteTheNewRun() async {
        let rig = await Rig.make()
        let first = await parkedLoad(rig)
        rig.test.cancel(messageID: "m1")
        // The new run ends at once, without touching the engine.
        rig.qwenInstalled = false
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        let failed = TestTranscriptState.failed("This test model is not downloaded.")
        await until { rig.test.states["m1"] == failed }
        first.open()
        await rig.test.waitUntilIdle()
        // The first run's late Transcribing must not replace the new run's result.
        #expect(rig.test.states["m1"] == failed)
    }

    // MARK: Freeing the engine

    @Test(.timeLimit(.minutes(1)))
    func anErrorFailsTheRunWithTheGenericSentenceAndFreesTheEngine() async {
        let rig = await Rig.make()
        rig.qwen.set { $0.failure = FakeError.carrying("oom /data/x") }
        rig.test.select(.qwen3_1_7b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed("The test model could not transcribe this note."))
        #expect(rig.qwen.unloads == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func lockingTheAppClearsResultsAndFreesTheEngine() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.done("a") != nil)
        rig.test.onAppLocked()
        #expect(rig.test.states.isEmpty)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
        #expect(rig.qwen.unloads == 1)
    }

    /// iOS addition: memory pressure frees the model but keeps the results on screen.
    @Test(.timeLimit(.minutes(1)))
    func aMemoryWarningFreesTheEngineAndKeepsTheResults() async {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        rig.test.onMemoryWarning()
        await rig.test.waitUntilIdle()
        #expect(rig.done("a") != nil)
        #expect(rig.qwen.unloads == 1)
        // The model is cold again, so the next run shows the loading state first.
        rig.test.run(messageID: "b", audioData: Data(count: 10), languageHint: nil)
        #expect(rig.test.states["b"] == .loadingModel)
        await rig.test.waitUntilIdle()
    }

    @Test(.timeLimit(.minutes(1)))
    func anUndownloadedWhisperModelFailsBeforeAnyDecode() async {
        let rig = await Rig.make()
        rig.whisperInstalled = false
        rig.test.select(.base)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed("This test model is not downloaded."))
        #expect(rig.decodes == 0)
        #expect(rig.events.all.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func theWhisperTestPathUsesItsOwnReadyMarkerOnly() async {
        let rig = await Rig.make()
        rig.test.select(.base)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.writtenKeys == ["transcription.test.model", "transcription.whisperkit-test.ready"])
    }

    @Test(.timeLimit(.minutes(1)))
    func theNormalPathAndTheTestPathEvictEachOther() async throws {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        try await rig.slot.run(.normal) {}
        #expect(rig.qwen.unloads == 1)
        #expect(rig.normalEvictions.all.isEmpty)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.normalEvictions.all == ["normal"])
    }

    /// A decode failure happens before the test path loads anything, so it frees nothing: the
    /// parked decode of another run is untouched and the engine is never unloaded.
    @Test(.timeLimit(.minutes(1)))
    func aDecodeFailureElsewhereDoesNotReleaseTheEngineUnderARunningDecode() async {
        let rig = await Rig.make()
        let gate = await parkedRun(rig, "b")
        rig.test.run(messageID: "a", audioData: Data(count: Rig.failingAudio), languageHint: nil)
        await until {
            if case .failed = rig.test.states["a"] { return true }
            return false
        }
        #expect(rig.test.states["a"] == .failed(TestTranscription.genericFailure))
        gate.open()
        await rig.test.waitUntilIdle()
        #expect(!rig.events.all.contains("sherpa-qwen3-test unload"))
        #expect(rig.done("b") != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailingDecodeUnloadsNothingAndDoesNotEvictTheNormalModel() async throws {
        let rig = await Rig.make()
        try await rig.slot.run(.normal) {}
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: Rig.failingAudio), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed(TestTranscription.genericFailure))
        #expect(rig.qwen.unloads == 0)
        #expect(rig.normalEvictions.all.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailingTranscribeStillUnloadsOnce() async {
        let rig = await Rig.make()
        rig.qwen.set { $0.failure = FakeError.carrying("oom /data/x") }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "m1", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["m1"] == .failed(TestTranscription.genericFailure))
        #expect(rig.qwen.unloads == 1)
    }

    /// The normal path evicted the test model, so the coordinator is cold: locking or a memory
    /// warning has nothing to free and must not take the slot back from the normal model.
    @Test(.timeLimit(.minutes(1)))
    func lockingAfterTheNormalPathEvictedTheTestModelEvictsNothing() async throws {
        let rig = await Rig.make()
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        try await rig.slot.run(.normal) {}
        #expect(rig.qwen.unloads == 1)
        rig.test.onAppLocked()
        rig.test.onMemoryWarning()
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
        #expect(rig.qwen.unloads == 1)
        #expect(rig.normalEvictions.all.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func lockingWithNothingEverLoadedEvictsNothing() async throws {
        let rig = await Rig.make()
        try await rig.slot.run(.normal) {}
        rig.test.select(.qwen3_0_6b)
        rig.test.onAppLocked()
        await rig.test.waitUntilIdle()
        #expect(rig.normalEvictions.all.isEmpty)
        #expect(rig.qwen.unloads == 0)
    }

    // MARK: Knowing whether a model may be loaded

    /// Run A passes `prepare`, then a normal job takes the slot and evicts the test model (unload
    /// count 1), and only then does A's `transcribe` get the slot and reload. Returns once A is done.
    private func evictedBetweenPrepareAndTranscribe(_ rig: Rig) async throws {
        let prepareGate = Gate()
        rig.qwen.set { $0.prepareGate = prepareGate }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await until { rig.events.all.contains("sherpa-qwen3-test prepare qwen3-0.6b") }
        let normalGate = Gate()
        let slot = rig.slot
        let normal = Task { try await slot.run(.normal) { try? await normalGate.wait(cancellable: false) } }
        await until { await slot.waitingCount == 1 }
        prepareGate.open()
        await until { rig.qwen.unloads == 1 }
        normalGate.open()
        try await normal.value
        await rig.test.waitUntilIdle()
        #expect(rig.done("a") != nil)
        #expect(rig.qwen.unloads == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func lockingAfterAReloadInsideTranscribeFreesTheModel() async throws {
        let rig = await Rig.make()
        try await evictedBetweenPrepareAndTranscribe(rig)
        rig.test.onAppLocked()
        await rig.test.waitUntilIdle()
        #expect(rig.test.states.isEmpty)
        #expect(rig.qwen.unloads == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMemoryWarningAfterAReloadInsideTranscribeFreesTheModelAndKeepsResults() async throws {
        let rig = await Rig.make()
        try await evictedBetweenPrepareAndTranscribe(rig)
        rig.test.onMemoryWarning()
        await rig.test.waitUntilIdle()
        #expect(rig.done("a") != nil)
        #expect(rig.qwen.unloads == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func selectingOffAfterAReloadInsideTranscribeFreesTheModel() async throws {
        let rig = await Rig.make()
        try await evictedBetweenPrepareAndTranscribe(rig)
        rig.test.select(nil)
        await rig.test.waitUntilIdle()
        #expect(rig.qwen.unloads == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func aPrepareThatThrowsAnEngineErrorStillLetsLockFreeTheModel() async {
        let rig = await Rig.make()
        rig.qwen.set { $0.prepareFailure = TranscriptionEngineError.failed("/var/x half loaded") }
        rig.test.select(.qwen3_0_6b)
        rig.test.run(messageID: "a", audioData: Data(count: 10), languageHint: nil)
        await rig.test.waitUntilIdle()
        #expect(rig.test.states["a"] == .failed(TestTranscription.genericFailure))
        #expect(rig.qwen.unloads == 0)
        rig.test.onAppLocked()
        await rig.test.waitUntilIdle()
        #expect(rig.qwen.unloads == 1)
    }

    /// A failure that does unload waits for the decode another run has in progress.
    @Test(.timeLimit(.minutes(1)))
    func aFailureThatUnloadsWaitsForAnotherRunsDecode() async {
        let rig = await Rig.make()
        let gate = await parkedRun(rig, "b")
        rig.qwen.set { $0.failOnSamples = 7 * 1600 }
        rig.test.run(messageID: "a", audioData: Data(count: 7), languageHint: nil)
        await until { await rig.slot.waitingCount == 1 }
        #expect(!rig.events.all.contains("sherpa-qwen3-test unload"))
        gate.open()
        await rig.test.waitUntilIdle()
        let events = rig.events.all
        let end = events.firstIndex(of: "sherpa-qwen3-test transcribe end")
        let unload = events.firstIndex(of: "sherpa-qwen3-test unload")
        #expect(end != nil && unload != nil && unload! > end!)
        #expect(rig.test.states["a"] == .failed(TestTranscription.genericFailure))
        #expect(rig.done("b") != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func selectingOffDoesNotReleaseTheEngineUnderARunningDecode() async {
        let rig = await Rig.make()
        let gate = await parkedRun(rig, "b")
        rig.test.select(nil)
        await until { await rig.slot.waitingCount == 1 }
        #expect(!rig.events.all.contains("sherpa-qwen3-test unload"))
        gate.open()
        await rig.test.waitUntilIdle()
        let events = rig.events.all
        let end = events.firstIndex(of: "sherpa-qwen3-test transcribe end")
        let unload = events.firstIndex(of: "sherpa-qwen3-test unload")
        #expect(end != nil && unload != nil && unload! > end!)
    }
}

// MARK: - Rig

/// The coordinator wired to fakes, a private slot and a private UserDefaults suite, so tests can run
/// in parallel and the suite shows exactly which keys a run wrote.
@MainActor
private final class Rig {
    static let failingAudio = 99

    let events = Recorder()
    let normalEvictions = Recorder()
    let clock = FakeClock()
    let slot = TranscriptionModelSlot()
    let suiteName = "TestTranscriptionTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let qwen: FakeEngine
    let whisper: FakeEngine
    var qwenInstalled = true
    var whisperInstalled = true
    var decodeTime: Duration = .zero
    var pin: String?
    var decodes = 0
    private(set) var test: TestTranscription!

    private init() {
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        qwen = FakeEngine(id: TestTranscription.qwenTestEngineID, events: events, clock: clock)
        whisper = FakeEngine(id: "whisperkit-test", events: events, clock: clock)
    }

    static func make() async -> Rig {
        let rig = Rig()
        rig.test = rig.coordinator(qwen: rig.qwen)
        let normal = rig.normalEvictions
        await rig.slot.register(.normal) { normal.add("normal") }
        return rig
    }

    /// A coordinator on this rig's fakes; `qwen: nil` is a build without the Qwen engine.
    func coordinator(qwen: FakeEngine?) -> TestTranscription {
        let defaults = defaults
        let slot = slot
        let whisper = whisper
        let clock = clock
        return TestTranscription(
            defaults: defaults,
            slot: slot,
            makeSession: { engine in
                TranscriptionSession(
                    engine: engine,
                    modelKey: TestTranscription.modelKey,
                    defaults: defaults,
                    slotOwner: .test,
                    slot: slot
                )
            },
            qwenEngine: { qwen },
            whisperTestEngine: { whisper },
            qwenInstalled: { [unowned self] _ in qwenInstalled },
            whisperInstalled: { [unowned self] _ in whisperInstalled },
            decode: { [unowned self] data in
                if data.count == Self.failingAudio { throw FakeError.carrying("decode") }
                decodes += 1
                clock.advance(by: decodeTime)
                events.add("decode")
                return (samples: [Float](repeating: 0, count: data.count * 1600), sampleRate: 16_000)
            },
            clean: { $0.trimmingCharacters(in: .whitespaces) },
            pinnedLanguage: { [unowned self] in pin },
            memoryFootprint: { 777 },
            clock: { clock.now() }
        )
    }

    /// The keys a run wrote to this rig's own suite.
    var writtenKeys: Set<String> {
        Set(defaults.persistentDomain(forName: suiteName)?.keys ?? [String: Any]().keys)
    }

    func done(_ id: String) -> TestTranscriptResult? {
        if case let .done(result) = test.states[id] { return result }
        return nil
    }

    deinit {
        UserDefaults().removePersistentDomain(forName: suiteName)
    }
}

/// Polls until `condition` holds, or the test's time limit cancels it. The short pause only paces
/// the poll so it does not starve the main actor; no assertion depends on its length.
@MainActor
private func until(_ condition: () async -> Bool) async {
    while await !condition(), !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(1))
    }
}

private enum FakeError: Error {
    /// Carries text a failure sentence must never show.
    case carrying(String)
}

/// Ordered event log, readable synchronously from the test.
private final class Recorder: Sendable {
    private let state = Mutex<[String]>([])
    func add(_ event: String) { state.withLock { $0.append(event) } }
    var all: [String] { state.withLock { $0 } }
    func count(_ event: String) -> Int { all.filter { $0 == event }.count }
}

/// A monotonic clock the fakes advance by hand.
private final class FakeClock: Sendable {
    private let base = ContinuousClock.now
    private let offset = Mutex<Duration>(.zero)
    func now() -> ContinuousClock.Instant { base + offset.withLock { $0 } }
    func advance(by duration: Duration) { offset.withLock { $0 += duration } }
}

/// One-shot latch. `wait(cancellable: true)` throws `CancellationError` when its task is cancelled;
/// `cancellable: false` ignores cancellation and returns only once `open` was called.
private final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    }

    private let state = Mutex(State())

    func open() {
        let waiters = state.withLock { state in
            state.isOpen = true
            defer { state.waiters = [:] }
            return state.waiters.values
        }
        waiters.forEach { $0.resume() }
    }

    func wait(cancellable: Bool) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome { case wait, open, cancelled }
                let outcome: Outcome = state.withLock { state in
                    if state.isOpen { return .open }
                    if cancellable, Task.isCancelled { return .cancelled }
                    state.waiters[id] = continuation
                    return .wait
                }
                switch outcome {
                case .wait: break
                case .open: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            guard cancellable else { return }
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

/// A test engine: records each call, advances the fake clock, and can park in `prepare` or
/// `transcribe` on a gate.
private final class FakeEngine: TranscriptionEngine, Sendable {
    struct Config: Sendable {
        var text = "  hello world  "
        var language: String? = "en"
        var prepareTime: Duration = .zero
        var transcribeTime: Duration = .zero
        var gate: Gate?
        /// When true the `transcribe` gate ignores cancellation, so the run resumes after a cancel.
        var ignoreCancel = false
        /// Parks `prepare` (always ignoring cancellation), so a run can be caught loading a cold model.
        var prepareGate: Gate?
        var failure: (any Error & Sendable)?
        /// Makes `prepare` throw (after any gate).
        var prepareFailure: (any Error & Sendable)?
        /// Makes `transcribe` throw for exactly this many samples only, whatever its gate says.
        var failOnSamples: Int?
        /// Returns the request's language as the output's, as the Qwen engine does for one it supports.
        var echoRequestLanguage = false
    }

    private struct Calls {
        var unloads = 0
        var requests = 0
        var lastLanguage: String?
    }

    let id: String
    private let events: Recorder
    private let clock: FakeClock
    private let config = Mutex(Config())
    private let calls = Mutex(Calls())

    init(id: String, events: Recorder, clock: FakeClock) {
        self.id = id
        self.events = events
        self.clock = clock
    }

    func set(_ change: (inout Config) -> Void) { config.withLock { change(&$0) } }
    var unloads: Int { calls.withLock { $0.unloads } }
    var requests: Int { calls.withLock { $0.requests } }
    var lastLanguage: String? { calls.withLock { $0.lastLanguage } }

    func prepare(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        events.add("\(id) prepare \(model.rawValue)")
        let current = config.withLock { $0 }
        try? await current.prepareGate?.wait(cancellable: false)
        clock.advance(by: current.prepareTime)
        if let failure = current.prepareFailure { throw failure }
    }

    func transcribe(fileURL: URL, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        throw TranscriptionEngineError.unavailable
    }

    func transcribe(samples: [Float], sampleRate: Double, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        events.add("\(id) transcribe")
        calls.withLock {
            $0.requests += 1
            $0.lastLanguage = request.language
        }
        let gated = config.withLock { $0 }
        if gated.failOnSamples == samples.count { throw FakeError.carrying("samples") }
        try await gated.gate?.wait(cancellable: !gated.ignoreCancel)
        events.add("\(id) transcribe end")
        let current = config.withLock { $0 }
        if let failure = current.failure { throw failure }
        clock.advance(by: current.transcribeTime)
        return TranscriptionOutput(
            text: current.text,
            language: current.echoRequestLanguage ? request.language : current.language,
            confidence: 0
        )
    }

    func unload() async {
        events.add("\(id) unload")
        calls.withLock { $0.unloads += 1 }
    }
}
#endif
