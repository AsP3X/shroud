import AVFoundation
import Foundation
import Testing
@testable import shroud

/// The real note file (`AACNoteWriter`), on the simulator's AAC encoder: what a take hands it
/// comes back out of the two files of a boundary as the same number of samples, in place.
///
/// AAC is lossy, so the samples are compared by how far the decoded audio is from the original,
/// not for equality; the exact split is `VoiceRecorderTakeTests`' business.
struct AACNoteWriterTests {
    private let sampleRate = 44_100

    /// Two tones whose periods do not divide the encoder's lead-in (2112 samples), so audio
    /// that came back shifted by it would be far from the original.
    private func tone(_ count: Int) -> [Float] {
        (0 ..< count).map { index in
            let t = Double(index) / Double(sampleRate)
            return Float(0.3 * sin(2 * .pi * 428.05 * t) + 0.2 * sin(2 * .pi * 731 * t))
        }
    }

    private func write(_ samples: ArraySlice<Float>) throws -> (data: Data, decoded: [Float]) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shroud-voice-test-\(UUID().uuidString).m4a")
        let writer = try AACNoteWriter(url: url, sampleRate: sampleRate)
        defer { writer.remove() }
        // In uneven pieces, as the take writes them.
        var offset = samples.startIndex
        var size = 1
        while offset < samples.endIndex {
            let end = min(offset + size, samples.endIndex)
            try writer.write(samples[offset ..< end])
            offset = end
            size = size % 5_000 + 733
        }
        try writer.close()
        let data = try writer.data()

        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length) + 8_192
        ))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData)
        return (data, Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength))))
    }

    private func rms(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Double {
        let squares = zip(a, b).reduce(0.0) { $0 + Double($1.0 - $1.1) * Double($1.0 - $1.1) }
        return (squares / Double(max(a.count, 1))).squareRoot()
    }

    @Test func twoNotesOfOneStreamDecodeToItsSamplesInPlace() throws {
        let boundary = 3 * sampleRate + 1_237
        let spoken = tone(boundary + 2 * sampleRate + 311)
        let first = try write(spoken[..<boundary])
        let second = try write(spoken[boundary...])

        // The container gives back as many samples as went in: none of the encoder's lead-in
        // or padding counts as audio.
        #expect(first.decoded.count == boundary)
        #expect(second.decoded.count == spoken.count - boundary)

        // In place, over each whole note and right at the boundary.
        let joined = first.decoded + second.decoded
        try #require(joined.count == spoken.count)
        #expect(rms(joined[...], spoken[...]) < 0.02)
        let around = (boundary - 2_048) ..< (boundary + 2_048)
        #expect(rms(joined[around], spoken[around]) < 0.05)

        // Far below what a receiver accepts: 20 minutes at this rate must fit 64 MiB.
        let bytesPerSecond = Double(first.data.count) / (Double(boundary) / Double(sampleRate))
        #expect(bytesPerSecond * 1_200 < Double(MediaDownloadLimit.voice.bytes) / 2)
    }

    @Test func aRemovedNoteLeavesNoFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shroud-voice-test-\(UUID().uuidString).m4a")
        let writer = try AACNoteWriter(url: url, sampleRate: sampleRate)
        try writer.write(tone(4_410)[...])
        #expect(FileManager.default.fileExists(atPath: url.path))
        writer.remove()
        writer.remove()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(throws: (any Error).self) { try writer.write(tone(10)[...]) }
    }
}
