package de.corespace.shroud.core.transcription

/**
 * Where an over-long speech segment is cut before Qwen3-ASR decodes it. Pure arithmetic, so it is
 * testable without the debug-only engine that uses it.
 */
object QwenSegments {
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
