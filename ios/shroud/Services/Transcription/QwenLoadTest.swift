#if DEBUG
import AVFoundation
import Darwin
import Foundation

/// **Temporary** device load test for the debug-only Qwen3-ASR engine, started by the launch
/// argument `-qwenLoadTest` (optionally `-qwenLoadTestThreads N`). It answers one question before
/// the test panel is built: does the 0.6B load and decode on the owner's iPhone, how fast, and how
/// much memory does it take? Remove this file and its call site in `ShroudApp` in Task 11.
///
/// It installs the 0.6B through `QwenModelStore` if needed, synthesises about ten seconds of English
/// speech in memory (`AVSpeechSynthesizer.write`; nothing bundled, nothing written to disk), then
/// runs `prepare` + `transcribe` twice (cold, warm) and prints only numbers to the console, every
/// line prefixed `QWEN-LOAD-TEST`. The transcript text is never printed; only its length is.
// Human: Debug builds only; does nothing unless the launch argument is present.
// Agent: HTTP via QwenModelStore.install (pinned huggingface.co files only); READS task_vm_info;
// PRINTS numbers to stdout; never logs audio or text; WRITES nothing but the model store's files.
enum QwenLoadTest {
    nonisolated static let argument = "-qwenLoadTest"
    nonisolated static let threadsArgument = "-qwenLoadTestThreads"
    nonisolated private static let prefix = "QWEN-LOAD-TEST"

    /// About ten seconds of speech at the default voice rate.
    nonisolated private static let script = """
        Could you please bring the book tomorrow? I need it for the exam on Friday, \
        and I will give it back to you right after. Let's meet at the library at eight, \
        before the first lecture starts.
        """

    /// Starts the test in the background when the app was launched with `-qwenLoadTest`.
    static func startIfRequested(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard arguments.contains(argument) else { return }
        let threads = threads(in: arguments) ?? SherpaQwenEngine.threads
        Task {
            let audio = await synthesize()
            await run(audio: audio, threads: threads)
        }
    }

    /// The N after `-qwenLoadTestThreads`, when it is a positive integer.
    nonisolated static func threads(in arguments: [String]) -> Int? {
        guard let index = arguments.firstIndex(of: threadsArgument), index + 1 < arguments.count,
              let value = Int(arguments[index + 1]), value > 0
        else { return nil }
        return value
    }

    // MARK: - Run

    nonisolated private static func run(audio: (samples: [Float], sampleRate: Double)?, threads: Int) async {
        say("start threads=\(threads)")
        let store = QwenModelStore(downloader: PinnedModelDownloader(session: URLSession(configuration: .default)))
        let model = TranscriptionModelID.qwen3_0_6b
        if await !store.isInstalled(model) {
            let reporter = PercentReporter()
            do {
                try await store.install(model) { reporter.report($0) }
            } catch {
                say("install=failed")
                return
            }
        }
        say("install=ok")

        guard let audio, !audio.samples.isEmpty,
              let pcm = try? TranscriptionPCM.mono16k(audio.samples, sampleRate: audio.sampleRate)
        else {
            say("no audio: AVSpeechSynthesizer produced no buffers")
            return
        }
        let audioSeconds = Double(pcm.count) / Double(TranscriptionPCM.sampleRate)
        let engine = SherpaQwenEngine(store: store, threads: threads)
        for run in ["cold", "warm"] {
            let before = footprint()
            // Printed and flushed before the load: if iOS kills the app inside it, this is the last
            // line the owner sees, with the memory the app held when it began.
            say(String(format: "stage=load_start run=%@ footprint_mb=%.1f", run, megabytes(before)))
            fflush(stdout)
            let loadSampler = PeakSampler(start: before)
            let loadSampling = Task.detached(priority: .high) { await loadSampler.run() }
            let loadStart = ContinuousClock.now
            do {
                try await engine.prepare(model: model, progress: nil)
            } catch {
                loadSampling.cancel()
                say("run=\(run) prepare=failed")
                return
            }
            let loadSeconds = seconds(since: loadStart)
            loadSampling.cancel()
            let afterLoad = footprint()
            let loadPeak = max(loadSampler.peak, afterLoad)

            let sampler = PeakSampler(start: afterLoad)
            let sampling = Task.detached(priority: .high) { await sampler.run() }
            let decodeStart = ContinuousClock.now
            let output: TranscriptionOutput
            do {
                output = try await engine.transcribe(
                    samples: pcm,
                    sampleRate: Double(TranscriptionPCM.sampleRate),
                    request: .voiceNote(language: "en")
                )
            } catch {
                sampling.cancel()
                say("run=\(run) transcribe=failed")
                return
            }
            let decodeSeconds = seconds(since: decodeStart)
            sampling.cancel()
            let peak = max(sampler.peak, footprint())
            say(String(
                format: "run=%@ load_s=%.3f decode_s=%.3f audio_s=%.3f rtf=%.3f "
                    + "footprint_before_mb=%.1f footprint_peak_load_mb=%.1f footprint_after_load_mb=%.1f "
                    + "footprint_peak_decode_mb=%.1f "
                    + "chars=%d threads=%d",
                run, loadSeconds, decodeSeconds, audioSeconds, decodeSeconds / audioSeconds,
                megabytes(before), megabytes(loadPeak), megabytes(afterLoad), megabytes(peak),
                output.text.count, threads
            ))
        }
        say("done")
    }

    nonisolated private static func say(_ line: String) {
        print("\(prefix) \(line)")
    }

    nonisolated private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    nonisolated private static func megabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / 1_048_576
    }

    /// The process's `phys_footprint` (what jetsam judges), or 0 when the kernel call fails.
    nonisolated static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    // MARK: - Speech

    /// About ten seconds of English as mono Float samples at the synthesiser's rate, or nil when
    /// `AVSpeechSynthesizer.write` delivers nothing within 60 s. Kept in memory only.
    private static func synthesize() async -> (samples: [Float], sampleRate: Double)? {
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: script)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        let collector = SpeechCollector()
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<(samples: [Float], sampleRate: Double)?, Never>) in
            collector.onFinish = { continuation.resume(returning: $0) }
            synthesizer.write(utterance) { buffer in collector.append(buffer) }
            Task {
                try? await Task.sleep(for: .seconds(60))
                collector.finish()
            }
        }
        // Keeps the synthesiser alive until its callbacks are done.
        withExtendedLifetime(synthesizer) {}
        return result
    }
}

/// Gathers the synthesiser's buffers as mono Float samples. The write callback arrives on an
/// AVFoundation queue, so the state is behind a lock; `@unchecked Sendable` is true because every
/// stored property is read and written only while holding `lock`.
nonisolated private final class SpeechCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var sampleRate: Double = 0
    private var finished = false
    var onFinish: (@Sendable ((samples: [Float], sampleRate: Double)?) -> Void)? {
        get { lock.withLock { finishHandler } }
        set { lock.withLock { finishHandler = newValue } }
    }

    private var finishHandler: (@Sendable ((samples: [Float], sampleRate: Double)?) -> Void)?

    /// Appends one buffer; an empty PCM buffer marks the end, as `write` documents.
    func append(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
            finish()
            return
        }
        let frames = Int(pcm.frameLength)
        var chunk = [Float](repeating: 0, count: frames)
        if let floats = pcm.floatChannelData?[0] {
            for index in 0 ..< frames { chunk[index] = floats[index] }
        } else if let ints = pcm.int16ChannelData?[0] {
            for index in 0 ..< frames { chunk[index] = Float(ints[index]) / 32768 }
        } else {
            return
        }
        lock.withLock {
            sampleRate = pcm.format.sampleRate
            samples += chunk
        }
    }

    /// Hands the samples over once; later calls do nothing.
    func finish() {
        let handoff: (handler: (@Sendable ((samples: [Float], sampleRate: Double)?) -> Void)?, value: (samples: [Float], sampleRate: Double)?)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let value = samples.isEmpty || sampleRate <= 0 ? nil : (samples: samples, sampleRate: sampleRate)
            return (finishHandler, value)
        }
        guard let handoff else { return }
        handoff.handler?(handoff.value)
    }
}

/// Samples `phys_footprint` every 50 ms while a load or a decode runs and keeps the highest value. `@unchecked
/// Sendable` is true because `peakValue` is only touched while holding `lock`.
nonisolated private final class PeakSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peakValue: UInt64

    init(start: UInt64) {
        peakValue = start
    }

    var peak: UInt64 { lock.withLock { peakValue } }

    func run() async {
        while !Task.isCancelled {
            let now = QwenLoadTest.footprint()
            lock.withLock { peakValue = max(peakValue, now) }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// Prints install progress as whole percent, each value once.
nonisolated private final class PercentReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1

    /// `@unchecked Sendable` is true because `last` is only touched while holding `lock`.
    func report(_ fraction: Double) {
        let percent = Int((fraction * 100).rounded(.down))
        let changed = lock.withLock {
            guard percent != last else { return false }
            last = percent
            return true
        }
        if changed { print("QWEN-LOAD-TEST download_percent=\(percent)") }
    }
}
#endif
