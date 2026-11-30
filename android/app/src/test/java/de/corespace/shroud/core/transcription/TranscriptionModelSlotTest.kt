package de.corespace.shroud.core.transcription

import de.corespace.shroud.core.storage.StorageSeal
import de.corespace.shroud.testing.FakeSharedPreferences
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
/** The model slot: one block at a time, the previous owner evicted only between blocks. */
class TranscriptionModelSlotTest {
    private fun slotWith(events: MutableList<String>) = TranscriptionModelSlot().also { slot ->
        slot.register(SlotOwner.Normal) { events += "evict normal" }
        slot.register(SlotOwner.Test) { events += "evict test" }
    }

    @Test
    fun switchingOwnerEvictsThePreviousOne() = runTest {
        val events = mutableListOf<String>()
        val slot = slotWith(events)
        slot.run(SlotOwner.Normal) { events += "normal" }
        slot.run(SlotOwner.Test) { events += "test" }
        assertEquals(listOf("normal", "evict normal", "test"), events)
    }

    @Test
    fun sameOwnerTwiceDoesNotEvict() = runTest {
        val events = mutableListOf<String>()
        val slot = slotWith(events)
        slot.run(SlotOwner.Normal) { events += "a" }
        slot.run(SlotOwner.Normal) { events += "b" }
        assertEquals(listOf("a", "b"), events)
    }

    @Test
    fun aRunningBlockIsNeverInterruptedByTheOtherOwner() = runTest {
        val events = mutableListOf<String>()
        val slot = slotWith(events)
        val gate = CompletableDeferred<Unit>()
        val normal = async {
            slot.run(SlotOwner.Normal) {
                events += "normal start"
                gate.await()
                events += "normal end"
                42
            }
        }
        runCurrent()
        val test = async { slot.run(SlotOwner.Test) { events += "test"; "t" } }
        runCurrent()
        assertEquals(listOf("normal start"), events)
        gate.complete(Unit)
        assertEquals(42, normal.await())
        assertEquals("t", test.await())
        assertEquals(listOf("normal start", "normal end", "evict normal", "test"), events)
    }

    @Test
    fun bothRequestedAtOnceBothFinish() = runTest {
        val events = mutableListOf<String>()
        val slot = slotWith(events)
        val normal = async { slot.run(SlotOwner.Normal) { events += "normal"; 1 } }
        val test = async { slot.run(SlotOwner.Test) { events += "test"; 2 } }
        assertEquals(1, normal.await())
        assertEquals(2, test.await())
        assertEquals(listOf("normal", "evict normal", "test"), events)
    }

    @Test
    fun aThrowingBlockFreesTheSlot() = runTest {
        val slot = TranscriptionModelSlot()
        try {
            slot.run(SlotOwner.Normal) { throw IllegalStateException("boom") }
            fail("expected the block's exception")
        } catch (e: IllegalStateException) {
            assertEquals("boom", e.message)
        }
        assertEquals("next", slot.run(SlotOwner.Normal) { "next" })
    }

    @Test
    fun aCancelledBlockFreesTheSlot() = runTest {
        val slot = TranscriptionModelSlot()
        val started = CompletableDeferred<Unit>()
        val job = launch {
            slot.run(SlotOwner.Normal) {
                started.complete(Unit)
                CompletableDeferred<Unit>().await()
            }
        }
        runCurrent()
        assertTrue(started.isCompleted)
        job.cancel(CancellationException("stop"))
        job.join()
        assertEquals("next", slot.run(SlotOwner.Test) { "next" })
    }

    @Test
    fun aThrowingEvictorFreesTheSlotAndIsRetriedOnTheNextSwitch() = runTest {
        val events = mutableListOf<String>()
        val slot = TranscriptionModelSlot()
        var failEviction = true
        slot.register(SlotOwner.Normal) {
            events += "evict normal"
            if (failEviction) throw IllegalStateException("evict failed")
        }
        slot.run(SlotOwner.Normal) { events += "normal" }
        try {
            slot.run(SlotOwner.Test) { events += "test" }
            fail("expected the evictor's exception")
        } catch (e: IllegalStateException) {
            assertEquals("evict failed", e.message)
        }
        assertFalse("the test block must not run after a failed eviction", "test" in events)
        failEviction = false
        slot.run(SlotOwner.Test) { events += "test" }
        assertEquals(listOf("normal", "evict normal", "evict normal", "test"), events)
    }

    @Test
    fun anOwnerWithoutAnEvictorIsFine() = runTest {
        val slot = TranscriptionModelSlot()
        slot.run(SlotOwner.Normal) {}
        assertEquals("ok", slot.run(SlotOwner.Test) { "ok" })
    }

    @Test
    fun sessionTranscribeDoesNotDeadlockOnItsOwnPrepare() = runTest {
        val engine = CountingEngine()
        val session = TranscriptionSession(
            engine,
            FakeSharedPreferences(),
            StorageSeal(),
            slot = TranscriptionModelSlot(),
        )
        val out = session.transcribe(floatArrayOf(0f), TranscriptionRequest.voiceNote())
        assertEquals("text", out.text)
        assertEquals(1, engine.prepares)
    }

    @Test
    fun sessionWithoutASlotBehavesAsBefore() = runTest {
        val engine = CountingEngine()
        val session = TranscriptionSession(engine, FakeSharedPreferences(), StorageSeal())
        assertEquals("text", session.transcribe(floatArrayOf(0f), TranscriptionRequest.voiceNote()).text)
        session.prepare()
        assertEquals(1, engine.prepares)
    }

    private class CountingEngine : TranscriptionEngine {
        override val id = "counting"
        var prepares = 0

        override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) {
            prepares += 1
        }

        override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest) =
            TranscriptionOutput("text", null, 1.0)
    }
}
