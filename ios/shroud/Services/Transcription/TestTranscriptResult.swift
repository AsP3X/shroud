#if DEBUG
import Foundation

/// One finished test transcription: the text and what it cost. Lives in memory only; it is shown
/// beside the normal transcript and never stored or sent. Debug builds only, like the coordinator
/// that makes it.
///
/// `peakMemoryBytes` is the highest `phys_footprint` sampled while this run loaded the model and
/// decoded the note. Unlike Android's process high-water mark it is a per-run peak, but it counts
/// the whole app, not only the test model; label it as such.
nonisolated struct TestTranscriptResult: Sendable, Equatable {
    let modelName: String
    let text: String
    /// ISO code of the language the decode used or detected; nil when the engine does not say.
    let language: String?
    let audioSeconds: Double
    /// Seconds the model took to decode, excluding the model load and the audio decode to PCM. In
    /// the rare case the normal path evicts the test model between the load and the decode, it
    /// includes a reload.
    let decodeSeconds: Double
    let peakMemoryBytes: UInt64

    /// `decodeSeconds` per second of audio; 0 for an empty note.
    var realTimeFactor: Double {
        audioSeconds > 0 ? decodeSeconds / audioSeconds : 0
    }

    /// `12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB`, plus ` · de` when the language is known. Always a
    /// dot as decimal separator, whatever the device's locale, so it reads the same as Android's.
    var summaryLine: String {
        let base = String(format: "%.1f s audio · %.1f s · RTF %.2f · ", locale: Self.posix,
                          audioSeconds, decodeSeconds, realTimeFactor) + Self.memoryLabel(peakMemoryBytes)
        guard let language else { return base }
        return base + " · " + language
    }

    /// `1.4 GB` (one decimal) from 1 GiB up, whole `500 MB` below; binary units, as on Android.
    private static func memoryLabel(_ bytes: UInt64) -> String {
        if bytes >= gigabyte {
            return String(format: "%.1f GB", locale: posix, Double(bytes) / Double(gigabyte))
        }
        return "\(bytes / megabyte) MB"
    }

    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let megabyte: UInt64 = 1024 * 1024
    private static let gigabyte: UInt64 = 1024 * megabyte
}

/// Where a test transcription of one message stands.
nonisolated enum TestTranscriptState: Equatable, Sendable {
    /// The test model is being loaded.
    case loadingModel
    /// The model is decoding the note.
    case transcribing
    case done(TestTranscriptResult)
    /// A sentence for the owner: a fixed one, or a `TranscriptionEngineError`'s own user sentence. It
    /// never carries a path, an error's raw description or words from the note.
    case failed(String)
}
#endif
