package de.corespace.shroud.core.transcription

import android.content.ComponentCallbacks2
import de.corespace.shroud.core.keys.SealedLocalState
import de.corespace.shroud.core.storage.StorageSeal
import de.corespace.shroud.testing.FakeSharedPreferences
import de.corespace.shroud.testing.SealedTestKey
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The chat lock and memory trim against [SherpaQwenEngine]'s real decode loop, its
 * [TranscriptionSession] and [ModelReleaseHooks], with a fake [QwenRuntime] in place of
 * sherpa-onnx (no native object). The engine runs on its own one thread, as in the app, so a
 * release queued by a hook waits behind a running decode exactly as it does on a phone.
 *
 * A 50 s note is one VAD segment the engine cuts into three pieces of under 20 s.
 */
class SherpaQwenEngineLockTest {
    private val engineThread: ExecutorCoroutineDispatcher = Executors.newSingleThreadExecutor().asCoroutineDispatcher()
    private val hookScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    @After
    fun tearDown() {
        hookScope.cancel()
        engineThread.close()
    }

    /** What the fake runtimes saw. [onWindow] and [onDecode] run on the engine thread, inside the call. */
    private class Script {
        val loads = AtomicInteger()
        val windows = AtomicInteger()
        val decodes = AtomicInteger()
        val vadResets = AtomicInteger()
        val runtimes: MutableList<FakeRuntime> = Collections.synchronizedList(ArrayList())
        @Volatile var onWindow: (Int) -> Unit = {}
        @Volatile var onDecode: (Int) -> Unit = {}

        fun resident(): Int = synchronized(runtimes) { runtimes.count { !it.released } }
    }

    private class FakeRuntime(override val model: TranscriptionModelId, private val script: Script) : QwenRuntime {
        @Volatile var released = false
        private var fed = 0L
        private var pending: Pair<Long, Int>? = null

        override fun resetVad() {
            script.vadResets.incrementAndGet()
            fed = 0
            pending = null
        }

        override fun acceptWindow(samples: FloatArray) {
            script.onWindow(script.windows.getAndIncrement())
            fed += samples.size
        }

        /** The whole note is one speech segment. */
        override fun flushVad() {
            pending = 0L to fed.toInt()
        }

        override fun popSegment(): Pair<Long, Int>? = pending.also { pending = null }

        override fun decode(samples: FloatArray, language: String?): String {
            val index = script.decodes.getAndIncrement()
            script.onDecode(index)
            return "word$index"
        }

        override fun release() {
            released = true
        }
    }

    private class InstalledFiles : QwenModelFiles {
        override fun isInstalled(id: TranscriptionModelId) = true
        override fun directory(id: TranscriptionModelId) = File("unused")
        override fun vadFile() = File("unused")
        override suspend fun install(id: TranscriptionModelId, progress: (Double) -> Unit) = error("never downloads")
    }

    private inner class Rig(id: String = SherpaQwenEngine.ENGINE_ID) {
        val script = Script()
        val engine = SherpaQwenEngine(
            InstalledFiles(), engineThread, id,
            downloadsMissingModel = false,
            loadFailure = TranscriptionEngineError.FAILED,
            loader = { model ->
                script.loads.incrementAndGet()
                FakeRuntime(model, script).also { script.runtimes += it }
            },
        )
        val session = TranscriptionSession.forApp(engine, FakeSharedPreferences(), StorageSeal(), lock = engine.lockState)
        val state = SealedLocalState().also { it.unlock(SealedTestKey.bytes()) }
        val trimListeners = mutableListOf<(Int) -> Unit>()

        init {
            ModelReleaseHooks.forAppEngine(state, { trimListeners += it }, engine, session, hookScope)
        }

        fun trim() = trimListeners.forEach { it(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) }
    }

    private val note = FloatArray(50 * 16_000)
    private val request = TranscriptionRequest.voiceNote()

    private suspend fun failure(block: suspend () -> Unit): Throwable {
        try {
            block()
        } catch (e: Throwable) {
            return e
        }
        fail("expected the run to fail")
        error("unreachable")
    }

    private fun assertLockedOut(e: Throwable) {
        assertTrue("got $e", e is TranscriptionEngineError.Failed)
        assertEquals(TranscriptionEngineError.FAILED, e.message)
    }

    private fun Result<*>.failed(): Throwable = exceptionOrNull() ?: throw AssertionError("expected the run to fail")

    private suspend fun drainHooks() = hookScope.coroutineContext.job.children.toList().joinAll()

    @Test
    fun aLockDuringADecodeStopsBeforeTheNextPieceFailsAndFreesTheModel() = runBlocking {
        val rig = Rig()
        rig.script.onDecode = { index -> if (index == 0) rig.state.lock() }
        assertLockedOut(failure { rig.session.transcribe(note, request) })
        assertEquals("the piece in the native call finishes, no further piece starts", 1, rig.script.decodes.get())
        assertEquals("freed by the aborted run itself, before any hook release", 0, rig.script.resident())
        assertTrue(rig.engine.lockState.isLocked)
    }

    @Test
    fun aLockDuringTheVadPassStopsBeforeAnyDecodeAndResetsTheVad() = runBlocking {
        val rig = Rig()
        rig.script.onWindow = { index -> if (index == 5) rig.engine.abortForLock() }
        assertLockedOut(failure { rig.session.transcribe(note, request) })
        assertEquals(0, rig.script.decodes.get())
        // About one second of audio is fed between checks, never the whole 50 s note.
        assertTrue(rig.script.windows.get() <= 5 + 32)
        assertEquals("reset before and after the pass", 2, rig.script.vadResets.get())
        assertEquals(0, rig.script.resident())
    }

    @Test
    fun aRunQueuedBehindTheLockedRunNeitherLoadsNorDecodes() = runBlocking {
        val rig = Rig()
        val inDecode = CountDownLatch(1)
        val go = CountDownLatch(1)
        rig.script.onDecode = { index ->
            if (index == 0) {
                inDecode.countDown()
                go.await(5, TimeUnit.SECONDS)
            }
        }
        val first = async(Dispatchers.Default) { runCatching { rig.session.transcribe(note, request) } }
        assertTrue(inDecode.await(5, TimeUnit.SECONDS))
        // Requested before the lock; it waits for the queue the first run holds.
        val second = async(start = CoroutineStart.UNDISPATCHED) { runCatching { rig.session.transcribe(note, request) } }
        rig.state.lock()
        go.countDown()
        assertLockedOut(first.await().failed())
        assertLockedOut(second.await().failed())
        drainHooks()
        assertEquals("only the first run loaded the model", 1, rig.script.loads.get())
        assertEquals(1, rig.script.decodes.get())
        assertEquals(0, rig.script.resident())
    }

    @Test
    fun afterTheUnlockANewRunLoadsAndSucceeds() = runBlocking {
        val rig = Rig()
        rig.script.onDecode = { index -> if (index == 0) rig.state.lock() }
        failure { rig.session.transcribe(note, request) }
        rig.script.onDecode = {}
        rig.state.unlock(SealedTestKey.bytes())
        assertFalse(rig.engine.lockState.isLocked)
        val output = rig.session.transcribe(note, request)
        assertEquals("word1 word2 word3", output.text)
        assertEquals(2, rig.script.loads.get())
    }

    @Test
    fun aRunRequestedDuringTheLockDoesNotClearItNorRunAfterTheUnlock() = runBlocking {
        val rig = Rig()
        rig.state.lock()
        val duringLock = rig.session.admission()
        assertLockedOut(failure { rig.session.transcribe(note, request, duringLock) })
        assertLockedOut(failure { rig.engine.transcribe(note, request) })
        assertLockedOut(failure { rig.engine.prepare(TranscriptionModelId.Qwen3_0_6B) })
        assertTrue("a request does not clear the lock", rig.engine.lockState.isLocked)
        assertEquals("nothing loaded while locked", 0, rig.script.loads.get())
        rig.state.unlock(SealedTestKey.bytes())
        assertLockedOut(failure { rig.session.transcribe(note, request, duringLock) })
        assertEquals(0, rig.script.loads.get())
        assertEquals("word0 word1 word2", rig.session.transcribe(note, request).text)
    }

    @Test
    fun theTestPathEngineStopsOnTheLockTheSameWay() = runBlocking {
        val rig = Rig(SherpaQwenEngine.TEST_ENGINE_ID)
        val state = SealedLocalState().also { it.unlock(SealedTestKey.bytes()) }
        ModelReleaseHooks.forTestEngine(state, rig.engine)
        rig.engine.prepare(TranscriptionModelId.Qwen3_1_7B)
        rig.script.onDecode = { index -> if (index == 0) state.lock() }
        assertLockedOut(failure { rig.engine.transcribe(note, request) })
        assertEquals(1, rig.script.decodes.get())
        assertLockedOut(failure { rig.engine.transcribe(note, request) })
        assertEquals(1, rig.script.loads.get())
        state.unlock(SealedTestKey.bytes())
        rig.script.onDecode = {}
        assertEquals("word1 word2 word3", rig.engine.transcribe(note, request).text)
    }

    @Test
    fun aTrimLetsTheRunningDecodeFinishAndLeavesNoModelOnceTheQueueDrains() = runBlocking {
        val rig = Rig()
        val inDecode = CountDownLatch(1)
        val go = CountDownLatch(1)
        rig.script.onDecode = { index ->
            if (index == 0) {
                inDecode.countDown()
                go.await(5, TimeUnit.SECONDS)
            }
        }
        val first = async(Dispatchers.Default) { rig.session.transcribe(note, request) }
        assertTrue(inDecode.await(5, TimeUnit.SECONDS))
        val second = async(start = CoroutineStart.UNDISPATCHED) { rig.session.transcribe(note, request) }
        rig.trim()
        go.countDown()
        assertEquals("the trimmed decode still finishes", "word0 word1 word2", first.await().text)
        assertEquals("a queued note is still transcribed", "word3 word4 word5", second.await().text)
        drainHooks()
        assertEquals("no model left resident after the queue drained", 0, rig.script.resident())
    }

    @Test
    fun aTrimWithNothingRunningFreesTheModelAndTheNextRunKeepsIt() = runBlocking {
        val rig = Rig()
        rig.session.transcribe(note, request)
        rig.trim()
        drainHooks()
        assertEquals(0, rig.script.resident())
        // Back in the foreground: a trim with no work in flight does not free the next run's model.
        rig.session.transcribe(note, request)
        assertEquals(1, rig.script.resident())
    }
}
