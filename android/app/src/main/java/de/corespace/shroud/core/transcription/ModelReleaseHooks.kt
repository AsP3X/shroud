package de.corespace.shroud.core.transcription

import android.content.ComponentCallbacks2
import de.corespace.shroud.core.keys.SealedLocalState

/**
 * When the app's transcription model is freed: when chats lock, and when the process is
 * backgrounded or memory is tight (`TRIM_MEMORY_BACKGROUND` and up), so the weights (about 1.5 to
 * 1.9 GB for Qwen3-ASR 0.6B once loaded) are not held for a phone that is only waiting. The files
 * stay; the next transcription loads the model again.
 */
object ModelReleaseHooks {
    /**
     * Calls [release] on [state]'s lock and on each trim of [TRIM_MEMORY_BACKGROUND][ComponentCallbacks2.TRIM_MEMORY_BACKGROUND]
     * or above that [addTrimListener] reports. [release] must not block: both callers are on the
     * main thread.
     */
    fun install(state: SealedLocalState, addTrimListener: ((Int) -> Unit) -> Unit, release: () -> Unit) {
        state.addListener(object : SealedLocalState.Listener {
            override fun onUnlock(historyKey: ByteArray) = Unit
            override fun onLock() = release()
        })
        addTrimListener { level -> if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) release() }
    }
}
