package de.corespace.shroud.core.transcription

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [EngineLockState]: which requests may load or decode across a chat lock and the unlock after it. */
class EngineLockStateTest {
    @Test
    fun itStartsOpen() {
        val state = EngineLockState()
        assertFalse(state.isLocked)
        assertTrue(state.admits(state.ticket()))
    }

    @Test
    fun aLockRefusesEveryTicketTakenBeforeOrDuringIt() {
        val state = EngineLockState()
        val before = state.ticket()
        state.lock()
        assertTrue(state.isLocked)
        assertFalse(state.admits(before))
        assertFalse(state.admits(state.ticket()))
    }

    @Test
    fun onlyATicketTakenAfterTheUnlockIsAdmitted() {
        val state = EngineLockState()
        val before = state.ticket()
        state.lock()
        val during = state.ticket()
        state.unlock()
        assertFalse(state.isLocked)
        assertFalse("queued before the lock", state.admits(before))
        assertFalse("requested during the lock", state.admits(during))
        assertTrue(state.admits(state.ticket()))
    }

    @Test
    fun aRepeatedLockOrUnlockChangesNothing() {
        val state = EngineLockState()
        state.unlock()
        val open = state.ticket()
        assertTrue("an unlock while open keeps tickets valid", state.admits(open))
        state.lock()
        val during = state.ticket()
        state.lock()
        assertTrue(state.isLocked)
        state.unlock()
        assertFalse("a second lock did not move the first one's tickets on", state.admits(during))
        val after = state.ticket()
        state.unlock()
        assertTrue(state.admits(after))
    }

    @Test
    fun aLockAndUnlockBetweenTwoChecksStillStopsARun() {
        val state = EngineLockState()
        val run = state.ticket()
        state.lock()
        state.unlock()
        assertFalse(state.admits(run))
    }
}
