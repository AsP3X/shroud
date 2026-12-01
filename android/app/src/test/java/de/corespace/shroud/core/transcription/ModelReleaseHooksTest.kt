package de.corespace.shroud.core.transcription

import android.content.ComponentCallbacks2
import de.corespace.shroud.core.keys.SealedLocalState
import de.corespace.shroud.testing.SealedTestKey
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The hooks `TranscriptionModule` puts on the app's transcription model: the chat lock and memory
 * trim from `TRIM_MEMORY_BACKGROUND` up free it, lighter trims do not.
 */
class ModelReleaseHooksTest {
    private class Rig {
        val state = SealedLocalState()
        val trimListeners = mutableListOf<(Int) -> Unit>()
        var releases = 0
        var unlocks = 0

        init {
            ModelReleaseHooks.install(
                state,
                addTrimListener = { trimListeners += it },
                onLock = { releases += 1 },
                onUnlock = { unlocks += 1 },
                onTrim = { releases += 1 },
            )
        }

        fun trim(level: Int) = trimListeners.forEach { it(level) }
    }

    @Test
    fun lockingTheChatsFreesTheModel() {
        val rig = Rig()
        rig.state.unlock(SealedTestKey.bytes())
        assertEquals(0, rig.releases)
        assertEquals(1, rig.unlocks)
        rig.state.lock()
        assertEquals(1, rig.releases)
    }

    @Test
    fun aBackgroundTrimFreesTheModelAndALighterOneDoesNot() {
        val rig = Rig()
        rig.trim(ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN)
        assertEquals(0, rig.releases)
        rig.trim(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND)
        assertEquals(1, rig.releases)
    }
}
