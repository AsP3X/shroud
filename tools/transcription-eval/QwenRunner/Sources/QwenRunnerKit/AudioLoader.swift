import AVFoundation
import Foundation

nonisolated enum AudioLoaderError: Error, Equatable {
    case unreadable
}

/// A clip as the phone's engine sees a note: 16 kHz mono Float32 in [-1, 1]. Any container Core
/// Audio reads (`.m4a` as the app records, `.wav`, `.aiff`, `.caf`).
// Human: The conversion goes through `AVAudioConverter`, a band-limited resampler, as
// `TranscriptionPCM.mono16k` does on iOS through WhisperKit's `AudioProcessor`; interpolating
// samples directly would fold everything above 8 kHz into the speech.
// Agent: READS the file wholly into memory; THROWS AudioLoaderError.unreadable for anything Core
// Audio or the converter refuses; RETURNS [] for an empty file.
nonisolated enum AudioLoader {
    static let sampleRate = Double(QwenDecodeSettings.sampleRate)

    static func load16k(_ url: URL) throws -> [Float] {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AudioLoaderError.unreadable
        }
        let source = file.processingFormat
        guard file.length > 0 else { return [] }
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw AudioLoaderError.unreadable
        }
        do {
            try file.read(into: input)
        } catch {
            throw AudioLoaderError.unreadable
        }
        if source.sampleRate == sampleRate, source.channelCount == 1 {
            return samples(of: input)
        }
        guard let target = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let converter = AVAudioConverter(from: source, to: target)
        else { throw AudioLoaderError.unreadable }
        if source.channelCount > 1 { converter.downmix = true }

        // Human: The whole clip is one input block; after it the converter is told the stream ended
        // and called again until it has flushed its last frames.
        // Agent: LOOPS convert(to:) while it reports more data; THROWS on .error.
        var handedOver = false
        var pcm: [Float] = []
        let capacity = AVAudioFrameCount(Double(input.frameLength) * sampleRate / source.sampleRate) + 4_096
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                throw AudioLoaderError.unreadable
            }
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
                if handedOver {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                handedOver = true
                outStatus.pointee = .haveData
                return input
            }
            if conversionError != nil || status == .error { throw AudioLoaderError.unreadable }
            pcm.append(contentsOf: samples(of: output))
            if status == .endOfStream || status == .inputRanDry || output.frameLength == 0 { break }
        }
        return pcm
    }

    private static func samples(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}
