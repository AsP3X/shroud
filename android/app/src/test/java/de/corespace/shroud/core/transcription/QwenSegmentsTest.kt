package de.corespace.shroud.core.transcription

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Where an over-long VAD segment is cut for Qwen3-ASR. */
class QwenSegmentsTest {
    private val cap = 320_000

    private fun assertCovers(length: Int, ranges: List<IntRange>) {
        var next = 0
        for (r in ranges) {
            assertEquals(next, r.first)
            assertTrue(!r.isEmpty())
            next = r.last + 1
        }
        assertEquals(length, next)
    }

    @Test
    fun underTheCapIsOnePiece() {
        assertEquals(listOf(0 until 1000), QwenSegments.split(1000, cap))
    }

    @Test
    fun exactlyTheCapIsOnePiece() {
        assertEquals(listOf(0 until cap), QwenSegments.split(cap, cap))
    }

    @Test
    fun oneOverTheCapIsTwoNearEqualHalves() {
        val ranges = QwenSegments.split(cap + 1, cap)
        assertEquals(2, ranges.size)
        assertCovers(cap + 1, ranges)
        assertTrue(Math.abs(ranges[0].count() - ranges[1].count()) <= 1)
    }

    @Test
    fun twoAndAHalfCapsIsThreeNearEqualThirds() {
        val length = cap * 5 / 2
        val ranges = QwenSegments.split(length, cap)
        assertEquals(3, ranges.size)
        assertCovers(length, ranges)
        val sizes = ranges.map { it.count() }
        assertTrue(sizes.max() - sizes.min() <= 1)
        assertTrue(sizes.all { it <= cap })
    }

    @Test
    fun zeroLengthIsEmpty() {
        assertEquals(emptyList<IntRange>(), QwenSegments.split(0, cap))
    }
}
