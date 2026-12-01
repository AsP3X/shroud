import Foundation

/// The audio a take is made of, and how long one note of it may be (`docs/voice-takes.md`).
///
/// Human: A note is full at 20 minutes because receivers refuse a voice note of more than
/// 64 MiB, and the web client sends uncompressed audio; the take itself has no limit and runs on
/// into further notes. Tests use a shorter note.
nonisolated struct VoiceTakeFormat: Equatable, Sendable {
    /// Samples per second of the one channel every note is written from.
    var sampleRate: Int
    /// Seconds of audio after which a note is full.
    var noteSeconds: Int

    static let standard = VoiceTakeFormat(sampleRate: 44_100, noteSeconds: 1_200)

    /// Samples in a full note: the take changes files after exactly this many.
    var noteFrames: Int { noteSeconds * sampleRate }
    /// One metered level per 50 ms of audio, the 20 Hz the recording bar always had.
    var windowFrames: Int { max(sampleRate / 20, 1) }
    /// A last note with fewer samples than this (0.6 s) is a mis-tap, not a message.
    var minimumFrames: Int { Int((VoiceRecorder.minimumDuration * Double(sampleRate)).rounded()) }

    func seconds(_ frames: Int) -> TimeInterval { Double(frames) / Double(sampleRate) }
}

/// The microphone as the recorder sees it: one stream of samples for the whole take.
///
/// Human: The stream is mono at `VoiceTakeFormat.sampleRate`, in the order the microphone made
/// the samples, and it is unbounded: a buffer the take has not written yet waits in it, it is
/// never dropped. That is what lets the take change files without the microphone noticing.
/// Agent: `start` is called once and `stop` once per source. `stop` ends the stream after the
/// last buffer; it must be safe from any thread.
nonisolated protocol VoiceSampleSource: AnyObject, Sendable {
    func start() throws -> AsyncStream<[Float]>
    func stop()
}

/// One note's file while a take is recorded.
///
/// Agent: `write` and `close` are called from the take's one writing task, in order; `data` and
/// `remove` after that task ended. `remove` closes if need be, deletes the file (it holds
/// plaintext audio) and may be called more than once.
nonisolated protocol VoiceNoteWriter: AnyObject, Sendable {
    func write(_ samples: ArraySlice<Float>) throws
    /// Completes the file; nothing is written after it.
    func close() throws
    /// The bytes of the closed file.
    func data() throws -> Data
    func remove()
}

/// Everything a take needs from the device, so tests can record without one.
nonisolated protocol VoiceCapture: Sendable {
    func requestPermission() async -> Bool
    func activateSession() async throws
    /// Hands the audio route back to playback. Does not wait.
    func releaseSession()
    func makeSource() -> any VoiceSampleSource
    /// A new, empty note file.
    func openNote() throws -> any VoiceNoteWriter
}

/// What the take reports as it goes, once per metered level.
nonisolated struct VoiceTakeProgress: Equatable, Sendable {
    /// Normalised level (0…1) of the last 50 ms.
    let level: Float
    /// Samples of the whole take up to the end of that window: the timer.
    let frames: Int
    /// The note being recorded, from 1.
    let note: Int
}

/// One note of a take: its file, how many samples went into it and their levels.
nonisolated struct VoiceTakeNote: Sendable {
    let writer: any VoiceNoteWriter
    let frames: Int
    let envelope: [Float]
}

/// A closed note read back from its file.
nonisolated struct VoiceTakeAudio: Sendable {
    let data: Data
    let frames: Int
    let envelope: [Float]
}

/// A take after its last sample: the full notes, closed as the take went on, and the note that
/// was being written, still open.
nonisolated struct VoiceTakeOutcome: Sendable {
    /// Oldest first; the last one is the note that was being written.
    let notes: [VoiceTakeNote]
    /// A file could not be written, closed or opened: the take cannot be sent.
    let failed: Bool

    /// Deletes every file of the take.
    func removeFiles() {
        for note in notes { note.writer.remove() }
    }

    /// The notes to send, oldest first, read back from their files; every file is deleted
    /// whatever happens.
    ///
    /// Human: A last note under the minimum is dropped. Alone it is a mis-tap, whatever else
    /// went wrong in it; after full notes it is the moment between a note filling up and the
    /// finger lifting, and the notes before it are kept.
    /// Agent: READS each note's file, then REMOVES all of them. Throws `encodeFailed` for a
    /// failed take or an empty file. Blocking file work: call it off the main actor.
    func finished(minimumFrames: Int) throws -> [VoiceTakeAudio] {
        defer { removeFiles() }
        var kept = notes
        if let last = kept.last, last.frames < minimumFrames { kept.removeLast() }
        // A mis-tap is a mis-tap whatever else went wrong in it.
        if kept.isEmpty { return [] }
        if failed { throw VoiceRecorder.RecorderError.encodeFailed }
        return try kept.map { note in
            try note.writer.close()
            let data = try note.writer.data()
            guard !data.isEmpty else { throw VoiceRecorder.RecorderError.encodeFailed }
            return VoiceTakeAudio(data: data, frames: note.frames, envelope: note.envelope)
        }
    }
}

/// Cuts 50 ms windows out of the sample stream and turns each into one level.
///
/// Human: `AVAudioRecorder` used to hand out an average and a peak power in decibels 20 times a
/// second. The recorder now owns the samples, so it measures the same two numbers itself, over
/// exact 50 ms windows, and puts them through the same `VoiceRecorder.normalize`.
nonisolated struct VoiceLevelMeter {
    let windowFrames: Int
    private var sumOfSquares: Double = 0
    private var peak: Float = 0
    private var count = 0

    init(windowFrames: Int) {
        self.windowFrames = max(windowFrames, 1)
    }

    /// Adds samples; `onLevel` is called once for every window they complete.
    mutating func add(_ samples: ArraySlice<Float>, onLevel: (Float) -> Void) {
        for sample in samples {
            let magnitude = abs(sample)
            sumOfSquares += Double(magnitude) * Double(magnitude)
            if magnitude > peak { peak = magnitude }
            count += 1
            if count == windowFrames {
                onLevel(Self.level(meanSquare: sumOfSquares / Double(count), peak: peak))
                sumOfSquares = 0
                peak = 0
                count = 0
            }
        }
    }

    /// The level of a window with this mean power and peak, both of full scale 1.
    static func level(meanSquare: Double, peak: Float) -> Float {
        let silence: Float = -160
        let average = meanSquare > 0 ? Float(10 * log10(meanSquare)) : silence
        let peakDB = peak > 0 ? 20 * log10(peak) : silence
        return VoiceRecorder.normalize(average: average, peak: peakDB)
    }
}

/// Writes one take's sample stream into its notes.
///
/// Human: The take is one continuous stream of samples and only the file they go to changes: a
/// note takes exactly `noteFrames` samples, and the very next sample is the first of the next
/// note. A buffer that straddles the boundary is cut in two there, so the notes laid end to end
/// are the stream, with nothing lost and nothing repeated. Opening the next file and closing the
/// full one happen here, in the take's writing task and not on the microphone's thread; the
/// buffers that arrive meanwhile wait in the stream.
/// Agent: Not thread-safe; confined to the one task that runs `consume`. WRITES the note files
/// through `VoiceNoteWriter`; CALLS `openNext` at each boundary.
nonisolated final class VoiceTakeAssembler {
    private let format: VoiceTakeFormat
    private let openNext: () throws -> any VoiceNoteWriter
    private let onProgress: (VoiceTakeProgress) -> Void

    /// The full notes before the one being written, oldest first.
    private var full: [VoiceTakeNote] = []
    private var writer: any VoiceNoteWriter
    /// Samples in the note being written, and its levels.
    private var noteFrames = 0
    private var envelope: [Float] = []
    /// Samples of the whole take that have been metered.
    private var meteredFrames = 0
    private var meter: VoiceLevelMeter

    init(
        first: any VoiceNoteWriter,
        format: VoiceTakeFormat,
        openNext: @escaping () throws -> any VoiceNoteWriter,
        onProgress: @escaping (VoiceTakeProgress) -> Void
    ) {
        writer = first
        self.format = format
        self.openNext = openNext
        self.onProgress = onProgress
        meter = VoiceLevelMeter(windowFrames: format.windowFrames)
    }

    /// Writes the next samples of the take, changing notes wherever one fills up.
    func append(_ samples: [Float]) throws {
        var offset = 0
        while offset < samples.count {
            // Only when a sample arrives for it: a take that ends as a note fills up has no
            // empty note after it.
            if noteFrames == format.noteFrames { try startNextNote() }
            // Never past the end of the note: the rest of the buffer belongs to the next one.
            let count = min(samples.count - offset, format.noteFrames - noteFrames)
            let slice = samples[offset ..< offset + count]
            try writer.write(slice)
            noteFrames += count
            offset += count
            meter.add(slice) { level in
                envelope.append(level)
                meteredFrames += format.windowFrames
                onProgress(VoiceTakeProgress(level: level, frames: meteredFrames, note: full.count + 1))
            }
        }
    }

    /// The note is full: later samples go to a new file, and the full one is closed.
    ///
    /// Human: The new file is opened before anything else changes, so a file that cannot be
    /// opened leaves the take as it was. The full note is on the list before it is closed, so
    /// its file is deleted with the others if closing fails.
    private func startNextNote() throws {
        let next = try openNext()
        let finished = VoiceTakeNote(writer: writer, frames: noteFrames, envelope: envelope)
        full.append(finished)
        writer = next
        noteFrames = 0
        envelope = []
        try finished.writer.close()
    }

    func outcome(failed: Bool) -> VoiceTakeOutcome {
        let current = VoiceTakeNote(writer: writer, frames: noteFrames, envelope: envelope)
        return VoiceTakeOutcome(notes: full + [current], failed: failed)
    }

    /// Runs a take: writes `samples` into notes until the stream ends, then says what there is.
    ///
    /// Human: After a failure the stream is still read to its end, so the microphone's buffers
    /// do not pile up behind a take that can no longer be sent. A cancelled task stops reading
    /// at once; its caller deletes the files.
    static func consume(
        _ samples: AsyncStream<[Float]>,
        first: any VoiceNoteWriter,
        format: VoiceTakeFormat,
        openNext: @escaping () throws -> any VoiceNoteWriter,
        progress: AsyncStream<VoiceTakeProgress>.Continuation
    ) async -> VoiceTakeOutcome {
        let assembler = VoiceTakeAssembler(first: first, format: format, openNext: openNext) { progress.yield($0) }
        var failed = false
        for await buffer in samples where !failed {
            do {
                try assembler.append(buffer)
            } catch {
                failed = true
            }
        }
        progress.finish()
        return assembler.outcome(failed: failed)
    }
}
