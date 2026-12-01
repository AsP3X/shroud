import Foundation
import Testing
@testable import shroud

/// A take longer than one note (`docs/voice-takes.md`, "Recording"), driven by a fake microphone
/// and fake files: the notes laid end to end are the microphone's samples exactly, the microphone
/// is opened once and stopped once, and no file outlives the take.
///
/// A note is one second long here, so a take of a few seconds runs through several notes.
@MainActor
struct VoiceRecorderTakeTests {
    private let format = VoiceTakeFormat(sampleRate: 44_100, noteSeconds: 1)
    private let capture = FakeCapture()

    private func recorder() -> VoiceRecorder {
        VoiceRecorder(capture: capture, format: format, levelSpacing: .zero)
    }

    /// Samples that are their own index, so a lost, repeated or reordered one shows.
    private func ramp(_ count: Int, from start: Int = 0) -> [Float] {
        (start ..< start + count).map(Float.init)
    }

    /// Hands `samples` to the fake microphone in buffers of uneven sizes, as a real one does.
    private func feed(_ samples: [Float], sizes: [Int] = [1, 441, 4_410, 7, 4_096, 10_000, 3]) {
        var offset = 0
        var turn = 0
        while offset < samples.count {
            let size = min(sizes[turn % sizes.count], samples.count - offset)
            capture.source.feed(Array(samples[offset ..< offset + size]))
            offset += size
            turn += 1
        }
    }

    private func eventually(_ what: Comment, _ condition: () -> Bool) async {
        for _ in 0 ..< 400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition(), what)
    }

    // MARK: - The boundary

    @Test func theNotesOfATakeLaidEndToEndAreTheMicrophonesSamplesExactly() async throws {
        let recorder = recorder()
        try await recorder.start()
        let spoken = ramp(2 * 44_100 + 30_000)
        feed(spoken)
        let notes = try await recorder.finish()

        #expect(notes.count == 3)
        #expect(capture.writers.count == 3)
        #expect(capture.writers.map(\.samples.count) == [44_100, 44_100, 30_000])
        // None lost, none repeated, none out of order.
        #expect(capture.writers.flatMap(\.samples) == spoken)
        #expect(notes.map(\.durationMs) == [1_000, 1_000, 680])
        #expect(notes.map(\.data) == capture.writers.map(\.bytes))
        // One microphone for the whole take: opened once, stopped only when the take ended.
        #expect(capture.source.starts == 1)
        #expect(capture.source.stops == 1)
        #expect(capture.sourcesMade == 1)
    }

    /// However the microphone's buffers fall on the boundary: ending on it, straddling it, or
    /// one buffer holding the whole take.
    @Test(arguments: [[44_100], [44_099, 2], [50_000], [200_000], [1], [29_400, 29_400]])
    func theSplitDoesNotDependOnWhereTheBuffersFall(sizes: [Int]) async throws {
        let recorder = recorder()
        try await recorder.start()
        let spoken = ramp(3 * 44_100 + 26_460)
        feed(spoken, sizes: sizes)
        let notes = try await recorder.finish()

        #expect(capture.writers.map(\.samples.count) == [44_100, 44_100, 44_100, 26_460])
        #expect(capture.writers.flatMap(\.samples) == spoken)
        #expect(notes.count == 4)
    }

    /// A take that ends exactly as a note fills up is that many notes, with no empty one after.
    @Test func aTakeThatEndsOnTheBoundaryHasNoEmptyNoteAfterIt() async throws {
        let recorder = recorder()
        try await recorder.start()
        let spoken = ramp(2 * 44_100)
        feed(spoken)
        let notes = try await recorder.finish()

        #expect(notes.count == 2)
        #expect(capture.writers.count == 2)
        #expect(capture.writers.flatMap(\.samples) == spoken)
    }

    @Test func fullNotesAreClosedAsTheTakeGoesOnAndEveryNoteIsClosedBeforeItIsRead() async throws {
        let recorder = recorder()
        try await recorder.start()
        feed(ramp(44_100 + 30_000))
        await eventually("the second note is being written") { capture.writers.count == 2 }
        try #require(capture.writers.count == 2)
        await eventually("the full note is closed") { capture.writers[0].isClosed }
        #expect(!capture.writers[1].isClosed)
        _ = try await recorder.finish()
        #expect(capture.writers.filter(\.readWhileOpen).isEmpty)
    }

    // MARK: - Short notes

    /// After full notes, a last note under 0.6 s is the moment between a note filling up and the
    /// finger lifting: it is dropped and the notes before it are kept.
    @Test func aShortLastNoteIsDroppedAndTheNotesBeforeItAreKept() async throws {
        let recorder = recorder()
        try await recorder.start()
        feed(ramp(44_100 + 26_459))
        let notes = try await recorder.finish()

        #expect(notes.count == 1)
        #expect(notes.first?.durationMs == 1_000)
        try #require(capture.writers.count == 2)
        #expect(capture.writers[0].samples == ramp(44_100))
        #expect(capture.writers.filter { !$0.isRemoved }.isEmpty)
    }

    /// Alone, a note under 0.6 s is a mis-tap: no notes, and its audio is gone.
    @Test func aMisTapIsNoNoteAtAll() async throws {
        let recorder = recorder()
        try await recorder.start()
        feed(ramp(26_459))
        #expect(try await recorder.finish().isEmpty)
        #expect(capture.writers.count == 1)
        #expect(capture.writers.filter { !$0.isRemoved }.isEmpty)

        try await recorder.start()
        feed(ramp(26_460))
        #expect(try await recorder.finish().count == 1)
    }

    // MARK: - Plaintext audio never stays behind

    @Test func everyFileIsRemovedOnceATakeIsFinished() async throws {
        let recorder = recorder()
        try await recorder.start()
        feed(ramp(3 * 44_100))
        _ = try await recorder.finish()
        #expect(capture.writers.count == 3)
        #expect(capture.writers.filter { !$0.isRemoved }.isEmpty)
    }

    @Test func discardingDropsEveryNoteOfTheTake() async throws {
        let recorder = recorder()
        try await recorder.start()
        feed(ramp(2 * 44_100 + 10_000))
        await eventually("the third note is being written") { capture.writers.count == 3 }
        recorder.cancel()

        #expect(!recorder.isRecording)
        #expect(capture.source.stops == 1)
        await eventually("every file is removed") { capture.writers.allSatisfy(\.isRemoved) }
        await #expect(throws: VoiceRecorder.RecorderError.notRecording) { try await recorder.finish() }
    }

    @Test func aTakeWhoseFileCannotBeWrittenFailsAndLeavesNothingBehind() async throws {
        let recorder = recorder()
        capture.failWritesInNote = 2
        try await recorder.start()
        feed(ramp(2 * 44_100))
        await #expect(throws: VoiceRecorder.RecorderError.encodeFailed) { try await recorder.finish() }
        #expect(capture.writers.filter { !$0.isRemoved }.isEmpty)
    }

    @Test func aTakeWhoseNextNoteCannotBeOpenedFailsAndLeavesNothingBehind() async throws {
        let recorder = recorder()
        capture.failOpeningNote = 2
        try await recorder.start()
        feed(ramp(2 * 44_100))
        await #expect(throws: VoiceRecorder.RecorderError.encodeFailed) { try await recorder.finish() }
        #expect(capture.writers.count == 1)
        #expect(capture.writers.filter { !$0.isRemoved }.isEmpty)
    }

    // MARK: - What the composer reads

    /// The timer counts the whole take, and the recorder says which note is being recorded.
    @Test func theTimerCountsTheWholeTakeAndTheNoteNumberFollows() async throws {
        let recorder = recorder()
        #expect(recorder.note == 1)
        try await recorder.start()
        #expect(recorder.isRecording)
        #expect(recorder.elapsed == 0)

        feed(ramp(22_050))
        await eventually("half a second in") { recorder.elapsed == 0.5 }
        #expect(recorder.note == 1)

        feed(ramp(44_100))
        await eventually("one and a half seconds in") { recorder.elapsed == 1.5 }
        #expect(recorder.note == 2)

        feed(ramp(44_100))
        await eventually("in the third note") { recorder.note == 3 }
        #expect(recorder.elapsed == 2.5)

        _ = try await recorder.finish()
        #expect(!recorder.isRecording)
        #expect(recorder.elapsed == 0)
        #expect(recorder.note == 1)
        #expect(recorder.liveLevels.isEmpty)
    }

    /// One level every 50 ms of audio, and the bar shows the newest 44.
    @Test func aLevelIsMeteredEveryFiftyMillisecondsAndTheBarKeepsTheNewest() async throws {
        let recorder = recorder()
        try await recorder.start()
        feed([Float](repeating: 1, count: 10 * 2_205))
        await eventually("ten levels") { recorder.liveLevels.count == 10 }
        #expect(recorder.liveLevels == [Float](repeating: 1, count: 10))

        feed([Float](repeating: 0, count: 40 * 2_205))
        await eventually("fifty levels metered") { recorder.elapsed == 2.5 }
        #expect(recorder.liveLevels.count == 44)
        #expect(recorder.liveLevels == [Float](repeating: 1, count: 4) + [Float](repeating: 0, count: 40))
        recorder.cancel()
    }

    /// Each note carries the waveform of its own audio, not the take's.
    @Test func eachNoteCarriesItsOwnWaveform() async throws {
        let recorder = recorder()
        try await recorder.start()
        feed([Float](repeating: 1, count: 44_100))
        feed([Float](repeating: 0, count: 44_100))
        let notes = try await recorder.finish()

        try #require(notes.count == 2)
        #expect(notes[0].waveform == [UInt8](repeating: 255, count: VoiceRecorder.waveformBuckets))
        #expect(notes[1].waveform == [UInt8](repeating: 8, count: VoiceRecorder.waveformBuckets))
    }

    /// The same scale the recorder always used: decibels of the window's mean power and of its
    /// peak, through `VoiceRecorder.normalize`.
    @Test func aWindowIsMeteredInDecibelsOfItsPowerAndItsPeak() {
        #expect(VoiceLevelMeter.level(meanSquare: 1, peak: 1) == 1)
        #expect(VoiceLevelMeter.level(meanSquare: 0, peak: 0) == 0)
        // -20 dB of power under a peak of -6 dB.
        let level = VoiceLevelMeter.level(meanSquare: 0.01, peak: 0.5)
        #expect(abs(level - VoiceRecorder.normalize(average: -20, peak: -6.0206)) < 0.0001)
    }

    /// The microphone hands over several levels' worth of audio at once; the bar still gets them
    /// one after the other, spaced out, as it did when a timer read the meter.
    @Test func levelsThatArriveTogetherReachTheBarSpacedOut() async throws {
        let recorder = VoiceRecorder(capture: capture, format: format, levelSpacing: .milliseconds(40))
        try await recorder.start()
        let clock = ContinuousClock()
        let began = clock.now
        capture.source.feed([Float](repeating: 1, count: 6 * 2_205))
        await eventually("all six levels") { recorder.liveLevels.count == 6 }
        // Five gaps of 40 ms.
        #expect(clock.now - began >= .milliseconds(190))
        #expect(recorder.elapsed == 0.3)
        recorder.cancel()
    }

    // MARK: - Starting and the audio session

    @Test func aTakeNeedsTheMicrophonePermission() async {
        let recorder = recorder()
        capture.permission = false
        await #expect(throws: VoiceRecorder.RecorderError.permissionDenied) { try await recorder.start() }
        #expect(!recorder.isRecording)
        #expect(capture.source.starts == 0)
        #expect(capture.writers.isEmpty)
    }

    @Test func aMicrophoneThatCannotStartLeavesNoFileAndGivesTheSessionBack() async {
        let recorder = recorder()
        capture.source.failsToStart = true
        await #expect(throws: VoiceRecorder.RecorderError.encodeFailed) { try await recorder.start() }
        #expect(!recorder.isRecording)
        #expect(capture.writers.filter { !$0.isRemoved }.isEmpty)
        #expect(capture.sessionsActivated == 1)
        #expect(capture.sessionsReleased == 1)
    }

    @Test func onlyOneTakeAtATime() async throws {
        let recorder = recorder()
        try await recorder.start()
        await #expect(throws: VoiceRecorder.RecorderError.alreadyRecording) { try await recorder.start() }
        recorder.cancel()
    }

    @Test func theAudioSessionIsTakenForATakeAndGivenBackAfterIt() async throws {
        let recorder = recorder()
        try await recorder.start()
        #expect(capture.sessionsActivated == 1)
        #expect(capture.sessionsReleased == 0)
        feed(ramp(44_100))
        _ = try await recorder.finish()
        #expect(capture.sessionsReleased == 1)

        try await recorder.start()
        recorder.cancel()
        #expect(capture.sessionsActivated == 2)
        #expect(capture.sessionsReleased == 2)
    }

    /// Leaving the thread while the microphone is still opening must not leave it open.
    @Test func aTakeDiscardedWhileItStartsNeverRecords() async throws {
        let recorder = recorder()
        capture.onActivate = { recorder.cancel() }
        await #expect(throws: CancellationError.self) { try await recorder.start() }
        #expect(!recorder.isRecording)
        #expect(capture.source.starts == 0)
        #expect(capture.sessionsReleased == 1)
    }
}

// MARK: - Fakes

/// A microphone the test feeds by hand.
private final class FakeSource: VoiceSampleSource, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var startCount = 0
    private var stopCount = 0
    var failsToStart = false

    var starts: Int { lock.withLock { startCount } }
    var stops: Int { lock.withLock { stopCount } }

    func start() throws -> AsyncStream<[Float]> {
        if failsToStart { throw VoiceRecorder.RecorderError.encodeFailed }
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        lock.withLock {
            startCount += 1
            self.continuation = continuation
        }
        return stream
    }

    func feed(_ samples: [Float]) {
        _ = lock.withLock { continuation }?.yield(samples)
    }

    func stop() {
        let ending = lock.withLock {
            stopCount += 1
            defer { continuation = nil }
            return continuation
        }
        ending?.finish()
    }
}

/// A note's file that keeps the samples it was given instead of encoding them.
private final class FakeWriter: VoiceNoteWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var written: [Float] = []
    private var closed = false
    private var removed = false
    private var readOpen = false
    private let failsWrites: Bool
    let bytes: Data

    init(number: Int, failsWrites: Bool) {
        bytes = Data("note \(number)".utf8)
        self.failsWrites = failsWrites
    }

    var samples: [Float] { lock.withLock { written } }
    var isClosed: Bool { lock.withLock { closed } }
    var isRemoved: Bool { lock.withLock { removed } }
    var readWhileOpen: Bool { lock.withLock { readOpen } }

    func write(_ samples: ArraySlice<Float>) throws {
        try lock.withLock {
            if failsWrites || closed || removed { throw VoiceRecorder.RecorderError.encodeFailed }
            written.append(contentsOf: samples)
        }
    }

    func close() throws {
        lock.withLock { closed = true }
    }

    func data() throws -> Data {
        lock.withLock {
            if !closed { readOpen = true }
            return bytes
        }
    }

    func remove() {
        lock.withLock {
            closed = true
            removed = true
        }
    }
}

private final class FakeCapture: VoiceCapture, @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [FakeWriter] = []
    private var made = 0
    private var activated = 0
    private var released = 0
    let source = FakeSource()
    var permission = true
    /// The note (from 1) whose file cannot be opened, or whose writes fail.
    var failOpeningNote: Int?
    var failWritesInNote: Int?
    var onActivate: (@MainActor () -> Void)?

    var writers: [FakeWriter] { lock.withLock { opened } }
    var sourcesMade: Int { lock.withLock { made } }
    var sessionsActivated: Int { lock.withLock { activated } }
    var sessionsReleased: Int { lock.withLock { released } }

    func requestPermission() async -> Bool { permission }

    func activateSession() async throws {
        lock.withLock { activated += 1 }
        await onActivate?()
    }

    func releaseSession() {
        lock.withLock { released += 1 }
    }

    func makeSource() -> any VoiceSampleSource {
        lock.withLock { made += 1 }
        return source
    }

    func openNote() throws -> any VoiceNoteWriter {
        try lock.withLock {
            let number = opened.count + 1
            if number == failOpeningNote { throw VoiceRecorder.RecorderError.encodeFailed }
            let writer = FakeWriter(number: number, failsWrites: number == failWritesInNote)
            opened.append(writer)
            return writer
        }
    }
}
