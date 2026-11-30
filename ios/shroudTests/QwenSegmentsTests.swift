import Testing
@testable import shroud

/// Where an over-long VAD segment is cut for Qwen3-ASR. Same cases as Android's `QwenSegmentsTest`.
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
}
