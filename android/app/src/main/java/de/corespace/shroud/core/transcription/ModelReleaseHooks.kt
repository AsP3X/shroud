package de.corespace.shroud.core.transcription

import android.content.ComponentCallbacks2
import de.corespace.shroud.core.keys.SealedLocalState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/**
 * When the app's transcription model is freed: when chats lock, and when the process is
 * backgrounded or memory is tight (`TRIM_MEMORY_BACKGROUND` and up), so the weights (about 1.5 to
 * 1.9 GB for Qwen3-ASR 0.6B once loaded) are not held for a phone that is only waiting. The files
 * stay; the next transcription loads the model again.
 */
object ModelReleaseHooks {
    /**
     * Calls [onLock] and [onUnlock] on [state]'s lock and unlock, and [onTrim] on each trim of
     * [TRIM_MEMORY_BACKGROUND][ComponentCallbacks2.TRIM_MEMORY_BACKGROUND] or above that
     * [addTrimListener] reports. None of them may block: the callers are on the main thread (or
     * inside the lock's own bookkeeping).
     */
    fun install(
        state: SealedLocalState,
        addTrimListener: ((Int) -> Unit) -> Unit,
        onLock: () -> Unit,
        onUnlock: () -> Unit,
        onTrim: () -> Unit,
    ) {
        state.addListener(object : SealedLocalState.Listener {
            override fun onUnlock(historyKey: ByteArray) = onUnlock()
            override fun onLock() = onLock()
        })
        addTrimListener { level -> if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) onTrim() }
    }

    /**
     * The app's engine and session:
     * - lock: [SherpaQwenEngine.abortForLock] stops a decode in progress at its next check (within
     *   one piece of at most 20 s of audio) and keeps every request made before the unlock from
     *   loading the model; a release is queued as well, for a model that is loaded but idle;
     * - unlock: [SherpaQwenEngine.allowAfterUnlock], so requests made from now on run;
     * - trim: a release queued behind the decode in progress (as before), and
     *   [TranscriptionSession.releaseWhenDrained], so the notes queued at the trim still run but the
     *   model they reload is freed once the last of them ends.
     * The releases run in [scope]; [SherpaQwenEngine.release] waits for the engine's thread.
     */
    fun forAppEngine(
        state: SealedLocalState,
        addTrimListener: ((Int) -> Unit) -> Unit,
        engine: SherpaQwenEngine,
        session: TranscriptionSession,
        scope: CoroutineScope,
    ) = install(
        state, addTrimListener,
        onLock = {
            engine.abortForLock()
            scope.launch { engine.release() }
        },
        onUnlock = engine::allowAfterUnlock,
        onTrim = {
            session.releaseWhenDrained()
            scope.launch { engine.release() }
        },
    )

    /**
     * The debug test path's engine (`sherpa-qwen3-test`): the same lock flag as the app's engine.
     * Its releases on lock and trim stay with the test coordinator, which also clears its results
     * and cancels its runs on lock.
     */
    fun forTestEngine(state: SealedLocalState, engine: SherpaQwenEngine) = install(
        state,
        addTrimListener = {},
        onLock = engine::abortForLock,
        onUnlock = engine::allowAfterUnlock,
        onTrim = {},
    )
}
