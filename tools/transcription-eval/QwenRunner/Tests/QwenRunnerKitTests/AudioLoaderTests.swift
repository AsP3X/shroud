import AVFoundation
import Foundation
import Testing
@testable import QwenRunnerKit

/// Any file Core Audio reads becomes 16 kHz mono Float32, as the phone's engine sees a note.
struct AudioLoaderTests {
    /// One second of a 440 Hz tone at 44.1 kHz, written with `AVAudioFile` as the app records.
    private func toneFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID().uuidString).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
        buffer.frameLength = 44_100
        let channel = try #require(buffer.floatChannelData?[0])
        for i in 0 ..< 44_100 { channel[i] = 0.5 * sinf(Float(i) * 2 * .pi * 440 / 44_100) }
        try file.write(from: buffer)
        return url
    }

    @Test func resamplesTo16kMono() throws {
        let pcm = try AudioLoader.load16k(toneFile())
        #expect(pcm.count >= 15_900 && pcm.count <= 16_100)
        // The band-limited filter rings a little at the tone's onset, so the peak may exceed 0.5 slightly.
        let peak = pcm.map(abs).max() ?? 0
        #expect(peak > 0.4 && peak <= 0.56)
    }

    @Test func unreadableFileThrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("junk-\(UUID().uuidString).m4a")
        try Data(repeating: 7, count: 1_000).write(to: url)
        #expect(throws: AudioLoaderError.unreadable) { try AudioLoader.load16k(url) }
    }
}
