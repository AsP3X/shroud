import Testing
@testable import shroud

/// How VAD speech is packed into decode stretches, and where an over-long one is cut, for
/// Qwen3-ASR. Same cases as Android's `QwenSegmentsTest`.
struct QwenSegmentsTests {
    private let cap = 320_000

    /// The pieces are contiguous, non-empty and cover `0..<length` exactly.
    private func expectCovers(_ length: Int, _ ranges: [Range<Int>]) {
        var next = 0
        for range in ranges {
            #expect(range.lowerBound == next)
            #expect(!range.isEmpty)
            next = range.upperBound
        }
        #expect(next == length)
    }

    @Test func underTheCapIsOnePiece() {
        #expect(QwenSegments.split(length: 1000, maxSamples: cap) == [0 ..< 1000])
    }

    @Test func exactlyTheCapIsOnePiece() {
        #expect(QwenSegments.split(length: cap, maxSamples: cap) == [0 ..< cap])
    }

    @Test func oneOverTheCapIsTwoNearEqualHalves() {
        let ranges = QwenSegments.split(length: cap + 1, maxSamples: cap)
        #expect(ranges.count == 2)
        expectCovers(cap + 1, ranges)
        #expect(abs(ranges[0].count - ranges[1].count) <= 1)
    }

    @Test func twoAndAHalfCapsIsThreeNearEqualThirds() throws {
        let length = cap * 5 / 2
        let ranges = QwenSegments.split(length: length, maxSamples: cap)
        #expect(ranges.count == 3)
        expectCovers(length, ranges)
        let sizes = ranges.map(\.count)
        let largest = try #require(sizes.max())
        let smallest = try #require(sizes.min())
        #expect(largest - smallest <= 1)
        #expect(sizes.allSatisfy { $0 <= cap })
    }

    @Test func zeroLengthIsEmpty() {
        #expect(QwenSegments.split(length: 0, maxSamples: cap).isEmpty)
    }

    /// Kotlin's `require` throws here; Swift answers no pieces rather than trapping.
    @Test func aNonPositiveCapGivesNoPieces() {
        #expect(QwenSegments.split(length: 1000, maxSamples: 0).isEmpty)
    }

    // MARK: - pack: neighbouring VAD speech ranges into stretches of at most the cap

    @Test func packNothingIsNothing() {
        #expect(QwenSegments.pack([], maxSamples: cap).isEmpty)
    }

    @Test func packOneRangeIsItself() {
        #expect(QwenSegments.pack([500 ..< 9000], maxSamples: cap) == [500 ..< 9000])
    }

    @Test func packShortRangesThatFitAreOneStretch() {
        let speech = [1000 ..< 50000, 60000 ..< 120_000, 130_000 ..< 200_000]
        #expect(QwenSegments.pack(speech, maxSamples: cap) == [1000 ..< 200_000])
    }

    /// 0..<100k and 150k..<320k fit (span exactly the cap); 330k..<340k would make it 340k. From
    /// 330k, 400k..<640k fits (310k); 640_001..<650_001 would span cap + 1.
    @Test func packCutsExactlyWhereTheNextRangeWouldExceedTheCap() {
        let speech = [0 ..< 100_000, 150_000 ..< 320_000, 330_000 ..< 340_000, 400_000 ..< 640_000, 640_001 ..< 650_001]
        #expect(
            QwenSegments.pack(speech, maxSamples: cap) == [0 ..< 320_000, 330_000 ..< 640_000, 640_001 ..< 650_001]
        )
    }

    @Test func packKeepsARangeLongerThanTheCapOnItsOwn() {
        let speech = [0 ..< 10000, 20000 ..< 20000 + cap + 5, cap + 30000 ..< cap + 40000]
        #expect(QwenSegments.pack(speech, maxSamples: cap) == speech)
    }

    @Test func packKeepsLargePausesWhenTheSpanFits() {
        let speech = [0 ..< 1000, 150_000 ..< 151_000, 319_000 ..< 320_000]
        #expect(QwenSegments.pack(speech, maxSamples: cap) == [0 ..< 320_000])
    }

    @Test func packWithANonPositiveCapKeepsEachRangeOnItsOwn() {
        let speech = [0 ..< 10, 20 ..< 30]
        #expect(QwenSegments.pack(speech, maxSamples: 0) == speech)
        #expect(QwenSegments.pack(speech, maxSamples: -5) == speech)
    }

    /// Generated inputs: stretches are in order and apart, each starts at a speech start and ends at a
    /// speech end, only a lone speech range exceeds the cap, and every range lies in exactly one stretch.
    @Test func packPutsEveryRangeInsideExactlyOneStretch() {
        var generator = SeededGenerator(seed: 7)
        for _ in 0 ..< 50 {
            var speech: [Range<Int>] = []
            var position = Int.random(in: 0 ..< 5000, using: &generator)
            for _ in 0 ..< Int.random(in: 0 ..< 40, using: &generator) {
                let longest = Int.random(in: 0 ..< 10, using: &generator) == 0 ? 2 * cap : 150_000
                let length = Int.random(in: 1 ... longest, using: &generator)
                speech.append(position ..< position + length)
                position += length + Int.random(in: 0 ..< 100_000, using: &generator)
            }
            let max = Int.random(in: 1 ... cap, using: &generator)
            let stretches = QwenSegments.pack(speech, maxSamples: max)
            for index in stretches.indices.dropFirst() {
                #expect(stretches[index - 1].upperBound <= stretches[index].lowerBound)
            }
            for stretch in stretches {
                #expect(speech.contains { $0.lowerBound == stretch.lowerBound })
                #expect(speech.contains { $0.upperBound == stretch.upperBound })
                if stretch.count > max { #expect(speech.contains(stretch)) }
            }
            for range in speech {
                #expect(stretches.filter { $0.lowerBound <= range.lowerBound && range.upperBound <= $0.upperBound }.count == 1)
            }
        }
    }
}

/// A small deterministic generator (SplitMix64), so the generated `pack` inputs are the same on every run.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
