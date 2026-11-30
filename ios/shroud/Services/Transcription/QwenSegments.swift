import Foundation

/// Where an over-long speech segment is cut before Qwen3-ASR decodes it. Pure arithmetic, so it is
/// testable without the debug-only engine that uses it. Same rule as Android's `QwenSegments`.
nonisolated enum QwenSegments {
    /// `length` samples as `ceil(length / maxSamples)` contiguous pieces of near-equal size (they
    /// differ by at most one sample), so a cut never leaves a tail of a few hundred milliseconds.
    /// A `length` of at most `maxSamples` is one piece; 0 gives no pieces. A non-positive
    /// `maxSamples` also gives no pieces (Android's `require` throws there; this never traps).
    static func split(length: Int, maxSamples: Int) -> [Range<Int>] {
        guard maxSamples > 0, length > 0 else { return [] }
        let pieces = (length + maxSamples - 1) / maxSamples
        // Human: Boundaries are `length * i / pieces`, rounded down, so sizes differ by at most one.
        // Agent: RETURNS contiguous ranges covering 0..<length; Int64 math avoids overflow on the product.
        return (0 ..< pieces).map { index in
            let start = Int(Int64(length) * Int64(index) / Int64(pieces))
            let end = Int(Int64(length) * Int64(index + 1) / Int64(pieces))
            return start ..< end
        }
    }
}
