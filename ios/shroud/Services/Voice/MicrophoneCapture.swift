import AVFoundation
import Foundation

/// The device behind `VoiceRecorder`: the microphone permission, the audio session, the
/// microphone as a sample stream and AAC files in the temp directory.
nonisolated struct MicrophoneCapture: VoiceCapture {
    var format: VoiceTakeFormat = .standard

    func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func activateSession() async throws {
        try await ChatAudioSession.shared.activate(.voiceRecord)
    }

    func releaseSession() {
        // `.defaultToSpeaker` is only valid with `.playAndRecord`. Pairing it with `.playback`
        // is rejected (SessionCore: "only applicable with category 'playAndRecord'") and leaves
        // the session poisoned for the speech daemon. `.playback` already routes to the speaker.
        Task { try? await ChatAudioSession.shared.activate(.mixedPlayback) }
    }

    func makeSource() -> any VoiceSampleSource {
        MicrophoneSampleSource(sampleRate: format.sampleRate)
    }

    func openNote() throws -> any VoiceNoteWriter {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shroud-voice-\(UUID().uuidString).m4a")
        do {
            return try AACNoteWriter(url: url, sampleRate: format.sampleRate)
        } catch {
            // The file may exist by the time the encoder refuses.
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

/// The microphone as one continuous stream of mono samples at the take's sample rate.
///
/// Human: `AVAudioRecorder` writes one file and cannot be told to carry on in another without
/// stopping, so it cannot keep a take whole across two notes. An `AVAudioEngine` input tap hands
/// over the raw buffers instead. Each is resampled to the take's rate by one converter that lives
/// as long as the microphone runs, so its filter carries over from buffer to buffer, and is put
/// into an unbounded stream. Nothing here knows about notes: the stream is the take.
/// When the audio route changes (headphones, Bluetooth) or an interruption ends, the system has
/// stopped the engine; it is started again on the new input and the stream goes on. The samples
/// the hardware did not deliver in between are a gap no recorder can fill.
/// Agent: OWNS AVAudioEngine and its input tap. The tap runs on the engine's own thread, so the
/// type is nonisolated and guards its state with locks: `lifecycle` around engine calls, `state`
/// around the converter and the stream. Never holds `state` while calling the engine.
nonisolated final class MicrophoneSampleSource: VoiceSampleSource, @unchecked Sendable {
    private let sampleRate: Int
    private let engine = AVAudioEngine()
    /// Serialises start, restart and stop.
    private let lifecycle = NSLock()
    /// The engine has been tapped at least once. Guarded by `lifecycle`.
    private var attached = false
    /// Guards everything below.
    private let state = NSLock()
    private var target: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var stopped = false
    private var observers: [any NSObjectProtocol] = []

    init(sampleRate: Int) {
        self.sampleRate = sampleRate
    }

    deinit {
        stop()
    }

    func start() throws -> AsyncStream<[Float]> {
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ) else { throw VoiceRecorder.RecorderError.encodeFailed }

        let (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .unbounded)
        state.withLock {
            self.target = target
            self.continuation = continuation
        }
        do {
            try lifecycle.withLock { try attach() }
        } catch {
            stop()
            throw error
        }

        let center = NotificationCenter.default
        let restart: @Sendable (Notification) -> Void = { [weak self] _ in self?.restart() }
        let observers = [
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil, using: restart),
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .ended else { return }
                self?.restart()
            },
        ]
        state.withLock { self.observers = observers }
        return stream
    }

    func stop() {
        lifecycle.withLock {
            let (wasStopped, observers) = state.withLock { (stopped, self.observers) }
            guard !wasStopped else { return }
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            // A source that never started has no input node to ask for.
            if attached {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
            }
            state.withLock {
                stopped = true
                self.observers = []
                // The resampler still holds the last few samples it was given.
                if let converter, let target, let continuation {
                    let tail = Self.convert(nil, with: converter, to: target)
                    if !tail.isEmpty { continuation.yield(tail) }
                }
                continuation?.finish()
                continuation = nil
                converter = nil
            }
        }
    }

    /// Taps the input as it is now and starts the engine. Call with `lifecycle` held.
    private func attach() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let target = state.withLock({ self.target }),
              let converter = AVAudioConverter(from: inputFormat, to: target)
        else { throw VoiceRecorder.RecorderError.encodeFailed }
        // More than one microphone channel is mixed into the one the note has.
        if inputFormat.channelCount > 1 { converter.downmix = true }
        state.withLock { self.converter = converter }
        attached = true

        // The size is a wish; iOS usually hands over about a tenth of a second whatever is asked.
        input.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { [weak self] buffer, _ in
            self?.deliver(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw VoiceRecorder.RecorderError.encodeFailed
        }
    }

    /// The route changed or an interruption ended: the engine is stopped and its input may have a
    /// new format. A failure leaves the take waiting for the next such event; it keeps what it has.
    private func restart() {
        lifecycle.withLock {
            guard !state.withLock({ stopped }) else { return }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? attach()
        }
    }

    /// One buffer from the tap, on the engine's thread.
    private func deliver(_ buffer: AVAudioPCMBuffer) {
        state.withLock {
            guard !stopped, let converter, let target, let continuation,
                  buffer.format == converter.inputFormat
            else { return }
            let samples = Self.convert(buffer, with: converter, to: target)
            if !samples.isEmpty { continuation.yield(samples) }
        }
    }

    /// Resamples `buffer` (or, with nil, drains what the converter still holds) to mono samples.
    ///
    /// Human: The converter is asked for output until it wants more input than the one buffer.
    /// "No data now" keeps its state for the next buffer; "end of stream" is only said on stop.
    private static func convert(
        _ buffer: AVAudioPCMBuffer?,
        with converter: AVAudioConverter,
        to target: AVAudioFormat
    ) -> [Float] {
        let ratio = target.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer?.frameLength ?? 0) * ratio).rounded(.up)) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return [] }

        let handedOver = HandedOver()
        var samples: [Float] = []
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                guard let buffer, !handedOver.value else {
                    inputStatus.pointee = buffer == nil ? .endOfStream : .noDataNow
                    return nil
                }
                handedOver.value = true
                inputStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, let channels = output.floatChannelData else { return samples }
            samples.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: Int(output.frameLength)))
            // A full output buffer means there may be more; anything else means the input ran dry.
            guard status == .haveData, output.frameLength == capacity else { return samples }
        }
    }

    /// Whether the one input buffer of a `convert` call has been given to the converter.
    private final class HandedOver: @unchecked Sendable {
        var value = false
    }
}

/// One note's `.m4a` file: AAC, mono, at the take's sample rate.
///
/// Human: `AVAudioFile` encodes the samples it is given and writes the container, with the
/// encoder's lead-in and padding recorded in it so a player gives back the samples that went in.
/// Agent: WRITES a temp file of plaintext audio; `remove` deletes it. Calls are serialised by the
/// take (`VoiceNoteWriter`), so the type has no lock of its own.
nonisolated final class AACNoteWriter: VoiceNoteWriter, @unchecked Sendable {
    let url: URL
    private var file: AVAudioFile?
    private let processingFormat: AVAudioFormat

    init(url: URL, sampleRate: Int) throws {
        self.url = url
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        self.file = file
        processingFormat = file.processingFormat
    }

    func write(_ samples: ArraySlice<Float>) throws {
        guard let file else { throw VoiceRecorder.RecorderError.encodeFailed }
        guard !samples.isEmpty else { return }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: processingFormat,
            frameCapacity: AVAudioFrameCount(samples.count)
        ), let channels = buffer.floatChannelData
        else { throw VoiceRecorder.RecorderError.encodeFailed }
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channels[0].update(from: base, count: source.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        try file.write(from: buffer)
    }

    func close() throws {
        // Flushes the encoder and writes the container's index.
        file?.close()
        file = nil
    }

    func data() throws -> Data {
        try Data(contentsOf: url)
    }

    func remove() {
        file?.close()
        file = nil
        try? FileManager.default.removeItem(at: url)
    }
}
