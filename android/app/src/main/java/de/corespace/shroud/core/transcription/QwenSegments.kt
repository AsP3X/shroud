package de.corespace.shroud.core.transcription

/**
 * Which stretches of a note Qwen3-ASR decodes: neighbouring speech packed together ([pack]) and an
 * over-long piece cut ([split]). Pure arithmetic, so it is testable without the debug-only engine
 * that uses it.
 */
object QwenSegments {
    /**
     * Packs the VAD's [speech] ranges (sample indices into the note, in order, non-overlapping) into
     * stretches of at most [maxSamples] samples, so the model hears neighbouring sentences together
     * instead of one at a time. Walking in order, a range joins the current stretch while the stretch
     * from its start to the range's end stays within [maxSamples]; otherwise the stretch is emitted
     * and a new one starts at the range. A stretch runs from a speech start to a speech end and
     * includes the pauses between its ranges. A range longer than [maxSamples] is a stretch on its
     * own (the caller [split]s it). A non-positive [maxSamples] keeps every range on its own; empty
     * ranges are skipped.
     */
    fun pack(speech: List<IntRange>, maxSamples: Int): List<IntRange> {
        val stretches = ArrayList<IntRange>()
        var start = -1
        var end = -1 // exclusive
        for (range in speech) {
            if (range.isEmpty()) continue
            val rangeEnd = range.last + 1
            if (start >= 0 && maxSamples > 0 && rangeEnd.toLong() - start <= maxSamples) {
                end = maxOf(end, rangeEnd)
            } else {
                if (start >= 0) stretches += start until end
                start = range.first
                end = rangeEnd
            }
        }
        if (start >= 0) stretches += start until end
        return stretches
    }

    /**
     * [length] samples as `ceil(length / maxSamples)` contiguous pieces of near-equal size (they
     * differ by at most one sample), so a cut never leaves a tail of a few hundred milliseconds.
     * A [length] of at most [maxSamples] is one piece; 0 gives no pieces.
     */
    fun split(length: Int, maxSamples: Int): List<IntRange> {
        require(maxSamples > 0) { "maxSamples must be positive" }
        if (length <= 0) return emptyList()
        val pieces = (length + maxSamples - 1) / maxSamples
        return List(pieces) { index ->
            val start = (length.toLong() * index / pieces).toInt()
            val end = (length.toLong() * (index + 1) / pieces).toInt()
            start until end
        }
    }
}
