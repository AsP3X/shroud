package de.corespace.shroud.core.transcription

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** How VAD speech is packed into decode stretches, and where an over-long one is cut, for Qwen3-ASR. */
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

    // pack: neighbouring VAD speech ranges into stretches of at most the cap.

    @Test
    fun packNothingIsNothing() {
        assertEquals(emptyList<IntRange>(), QwenSegments.pack(emptyList(), cap))
    }

    @Test
    fun packOneRangeIsItself() {
        assertEquals(listOf(500 until 9_000), QwenSegments.pack(listOf(500 until 9_000), cap))
    }

    @Test
    fun packShortRangesThatFitAreOneStretch() {
        val speech = listOf(1_000 until 50_000, 60_000 until 120_000, 130_000 until 200_000)
        assertEquals(listOf(1_000 until 200_000), QwenSegments.pack(speech, cap))
    }

    @Test
    fun packCutsExactlyWhereTheNextRangeWouldExceedTheCap() {
        // 0..<100k and 150k..<320k fit (span exactly the cap); 330k..<340k would make it 340k.
        // From 330k, 400k..<640k fits (310k); 640_001..<650_001 would span cap + 1.
        val speech = listOf(0 until 100_000, 150_000 until 320_000, 330_000 until 340_000, 400_000 until 640_000, 640_001 until 650_001)
        assertEquals(
            listOf(0 until 320_000, 330_000 until 640_000, 640_001 until 650_001),
            QwenSegments.pack(speech, cap),
        )
    }

    @Test
    fun packKeepsARangeLongerThanTheCapOnItsOwn() {
        val speech = listOf(0 until 10_000, 20_000 until 20_000 + cap + 5, cap + 30_000 until cap + 40_000)
        assertEquals(speech, QwenSegments.pack(speech, cap))
    }

    @Test
    fun packKeepsLargePausesWhenTheSpanFits() {
        val speech = listOf(0 until 1_000, 150_000 until 151_000, 319_000 until 320_000)
        assertEquals(listOf(0 until 320_000), QwenSegments.pack(speech, cap))
    }

    @Test
    fun packWithANonPositiveCapKeepsEachRangeOnItsOwn() {
        val speech = listOf(0 until 10, 20 until 30)
        assertEquals(speech, QwenSegments.pack(speech, 0))
        assertEquals(speech, QwenSegments.pack(speech, -5))
    }

    @Test
    fun packPutsEveryRangeInsideExactlyOneStretch() {
        val random = java.util.Random(7)
        repeat(50) {
            val speech = ArrayList<IntRange>()
            var position = random.nextInt(5_000)
            repeat(random.nextInt(40)) {
                val length = 1 + random.nextInt(if (random.nextInt(10) == 0) 2 * cap else 150_000)
                speech += position until position + length
                position += length + random.nextInt(100_000)
            }
            val max = 1 + random.nextInt(cap)
            val stretches = QwenSegments.pack(speech, max)
            for (index in 1 until stretches.size) assertTrue(stretches[index - 1].last < stretches[index].first)
            for (stretch in stretches) {
                assertTrue(speech.any { it.first == stretch.first })
                assertTrue(speech.any { it.last == stretch.last })
                // Over the cap only when it is one speech range on its own.
                if (stretch.count() > max) assertTrue(speech.contains(stretch))
            }
            for (range in speech) {
                assertEquals(1, stretches.count { range.first >= it.first && range.last <= it.last })
            }
        }
    }
}
