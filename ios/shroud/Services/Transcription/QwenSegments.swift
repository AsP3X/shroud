import Foundation

/// Which stretches of a note Qwen3-ASR decodes: neighbouring speech packed together (`pack`) and an
/// over-long piece cut (`split`). Pure arithmetic, so it is testable without the engine that uses
/// it (`SherpaQwenEngine`, the voice-note engine). Same rules as Android's `QwenSegments`.
nonisolated enum QwenSegments {
    /// Packs the VAD's `speech` ranges (sample indices into the note, in order, non-overlapping) into
    /// stretches of at most `maxSamples` samples, so the model hears neighbouring sentences together
    /// instead of one at a time. A stretch runs from a speech start to a speech end and includes the
    /// pauses between its ranges. A range longer than `maxSamples` is a stretch on its own (the
    /// caller `split`s it). A non-positive `maxSamples` keeps every range on its own; empty ranges
    /// are skipped.
    static func pack(_ speech: [Range<Int>], maxSamples: Int) -> [Range<Int>] {
        // Human: Walks the ranges in order; a range joins the current stretch while the stretch from
        // its start to the range's end stays within the cap, otherwise the stretch is emitted and a new
        // one starts at the range.
        // Agent: RETURNS ordered, disjoint stretches; every non-empty input range lies in exactly one.
        var stretches: [Range<Int>] = []
        var current: Range<Int>?
        for range in speech where !range.isEmpty {
            if let open = current, maxSamples > 0, range.upperBound - open.lowerBound <= maxSamples {
                current = open.lowerBound ..< max(open.upperBound, range.upperBound)
            } else {
                if let open = current { stretches.append(open) }
                current = range
            }
        }
        if let open = current { stretches.append(open) }
        return stretches
    }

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
