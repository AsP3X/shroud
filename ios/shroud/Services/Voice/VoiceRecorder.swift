import AVFoundation
import Foundation
import Observation

/// Records voice messages (M4A/AAC) for E2E media upload, and captures a normalised amplitude
/// envelope so the composer can draw a live waveform and each sent note can carry a real (not
/// decorative) one.
///
/// Human: A take has no length limit, but one voice note does (20 minutes,
/// `docs/voice-takes.md`): a take that runs longer carries on into a further note, and nothing
/// may be lost or repeated in between. So the recorder owns the microphone's sample stream
/// (`VoiceSampleSource`) for the whole take and only changes which file the samples go to
/// (`VoiceTakeAssembler`); the microphone is never stopped or reopened between notes. Levels are
/// metered from the same samples, one per 50 ms: `liveLevels` is their tail, which the recording
/// bar animates, and each note's own levels become its waveform.
/// Agent: OWNS one `VoiceSampleSource` and the take's writing task per take; CALLS `VoiceCapture`
/// for permission, the audio session (`.playAndRecord` while recording, back to playback after)
/// and the temp files, which are always removed in `finish`/`cancel` (they hold plaintext audio).
/// Never touches network or key material.
@Observable
@MainActor
final class VoiceRecorder {
    nonisolated enum RecorderError: Error, LocalizedError {
        case permissionDenied
        case alreadyRecording
        case notRecording
        case encodeFailed

        var errorDescription: String? {
            switch self {
            case .permissionDenied: "Microphone access is required for voice messages."
            case .alreadyRecording: "Already recording."
            case .notRecording: "Not recording."
            case .encodeFailed: "Could not finish the recording."
            }
        }
    }

    /// One finished note ready to seal and upload.
    struct Recording: Sendable {
        let data: Data
        let durationMs: Int
        /// Fixed-size amplitude envelope, 0…255 per bucket.
        let waveform: [UInt8]
    }

    /// Anything shorter than this is treated as an accidental tap, not a message.
    nonisolated static let minimumDuration: TimeInterval = 0.6
    /// Bucket count sealed into the payload — enough detail for the widest bubble.
    nonisolated static let waveformBuckets = 44

    private(set) var isRecording = false
    /// Seconds of audio in the whole take, across all its notes; refreshed at metering rate so
    /// the timer can show centiseconds.
    private(set) var elapsed: TimeInterval = 0
    /// Most recent normalised levels (0…1), oldest first — drives the live waveform.
    private(set) var liveLevels: [Float] = []
    /// Which note of the take is being recorded, from 1 (`docs/voice-takes.md`).
    private(set) var note = 1

    /// A take in progress.
    private struct ActiveTake {
        let id: Int
        let source: any VoiceSampleSource
        /// Writes the samples into notes; ends when the source's stream does.
        let writing: Task<VoiceTakeOutcome, Never>
        /// Carries the take's levels over to this actor.
        let metering: Task<Void, Never>
    }

    private let capture: any VoiceCapture
    private let format: VoiceTakeFormat
    /// The least time between two levels reaching the bar.
    ///
    /// Human: The microphone hands over about a tenth of a second at a time, which is two levels
    /// at once; shown as they come, the bar and the timer would move in jerks. Spaced a little
    /// under the 50 ms they are metered at, they move as evenly as they did when a timer read
    /// the meter, and never fall behind.
    private let levelSpacing: Duration
    private var active: ActiveTake?
    private var isStarting = false
    private var takeCount = 0
    /// Counts `cancel()` calls, so a start in progress can tell it was discarded.
    private var discards = 0

    /// How many live samples the recording bar shows at once.
    private let liveWindow = 44

    init(
        capture: any VoiceCapture = MicrophoneCapture(),
        format: VoiceTakeFormat = .standard,
        levelSpacing: Duration = .milliseconds(40)
    ) {
        self.capture = capture
        self.format = format
        self.levelSpacing = levelSpacing
    }

    // MARK: - Permission

    /// Asks for microphone access without starting a take, so the UI can explain a denial
    /// before the user is mid-gesture.
    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    // MARK: - Lifecycle

    func start() async throws {
        guard !isRecording, !isStarting else { throw RecorderError.alreadyRecording }
        isStarting = true
        defer { isStarting = false }
        let discardsBefore = discards

        guard await capture.requestPermission() else { throw RecorderError.permissionDenied }
        try await capture.activateSession()
        // Discarded while the permission or the session was being asked for (the thread closed,
        // a call began): the microphone must not open for a take nobody is waiting for.
        guard discards == discardsBefore else {
            capture.releaseSession()
            throw CancellationError()
        }

        let first: any VoiceNoteWriter
        do {
            first = try capture.openNote()
        } catch {
            capture.releaseSession()
            throw RecorderError.encodeFailed
        }
        let source = capture.makeSource()
        let samples: AsyncStream<[Float]>
        do {
            samples = try source.start()
        } catch {
            first.remove()
            capture.releaseSession()
            throw RecorderError.encodeFailed
        }

        takeCount += 1
        let id = takeCount
        let (progress, progressContinuation) = AsyncStream<VoiceTakeProgress>.makeStream()
        // Off the main actor: encoding and file work never wait for, or hold up, the UI.
        let writing = Task.detached(priority: .userInitiated) { [capture, format] in
            await VoiceTakeAssembler.consume(
                samples,
                first: first,
                format: format,
                openNext: { try capture.openNote() },
                progress: progressContinuation
            )
        }
        let metering = Task { [weak self, levelSpacing] in
            let clock = ContinuousClock()
            var shownAt: ContinuousClock.Instant?
            for await step in progress {
                if levelSpacing > .zero, let shownAt {
                    try? await clock.sleep(until: shownAt + levelSpacing)
                }
                if Task.isCancelled { return }
                shownAt = clock.now
                self?.show(step, ofTake: id)
            }
        }
        active = ActiveTake(id: id, source: source, writing: writing, metering: metering)
        isRecording = true
        elapsed = 0
        liveLevels = []
        note = 1
    }

    /// Stops, keeps the audio, and returns the take's notes in the order they were spoken, each
    /// with its duration and waveform. Empty when the take was too short to be a real message.
    func finish() async throws -> [Recording] {
        guard let take = active else { throw RecorderError.notRecording }
        end(take)
        // The stream ended with the source: this is every sample up to the stop, written.
        let outcome = await take.writing.value
        take.metering.cancel()

        let minimumFrames = format.minimumFrames
        // Closing and reading the files is blocking work; they are deleted in there either way.
        let notes = try await Task.detached(priority: .userInitiated) {
            try outcome.finished(minimumFrames: minimumFrames)
        }.value
        return notes.map { audio in
            Recording(
                data: audio.data,
                durationMs: max(Int((format.seconds(audio.frames) * 1000).rounded()), 1),
                waveform: VoiceWaveform.downsample(audio.envelope, buckets: Self.waveformBuckets)
            )
        }
    }

    /// Stops and throws every note of the take away (slide-to-cancel, trash button, view
    /// teardown).
    func cancel() {
        discards += 1
        guard let take = active else {
            // Still clear any stale UI state if we were mid-teardown.
            resetState()
            return
        }
        end(take)
        take.metering.cancel()
        // Stops the writing where it is; the files go once it has let go of them.
        take.writing.cancel()
        Task.detached(priority: .utility) {
            await take.writing.value.removeFiles()
        }
    }

    // MARK: - Metering

    private func show(_ step: VoiceTakeProgress, ofTake id: Int) {
        // A level of a take that has ended must not move the bar of the next one.
        guard active?.id == id else { return }
        liveLevels.append(step.level)
        if liveLevels.count > liveWindow {
            liveLevels.removeFirst(liveLevels.count - liveWindow)
        }
        elapsed = format.seconds(step.frames)
        note = step.note
    }

    /// Maps a decibel scale (-160…0) onto 0…1.
    ///
    /// Human: Speech sits around -40…-5 dB, so a linear dB map would leave every bar pinned near
    /// the floor. We clamp to a -50 dB noise floor, blend average with peak so transients still
    /// show, then apply a mild curve to spread the quiet half of the range.
    nonisolated static func normalize(average: Float, peak: Float) -> Float {
        let floorDB: Float = -50
        func scaled(_ db: Float) -> Float {
            guard db.isFinite else { return 0 }
            return max(0, min(1, (db - floorDB) / -floorDB))
        }
        let blended = scaled(average) * 0.7 + scaled(peak) * 0.3
        return min(1, pow(blended, 0.6))
    }

    // MARK: - Teardown

    /// Ends the take for the UI and the device: the microphone stops, which ends its stream.
    private func end(_ take: ActiveTake) {
        active = nil
        resetState()
        take.source.stop()
        // After the microphone: the session changes category, which a running input would fight.
        capture.releaseSession()
    }

    private func resetState() {
        isRecording = false
        elapsed = 0
        liveLevels = []
        note = 1
    }
}
