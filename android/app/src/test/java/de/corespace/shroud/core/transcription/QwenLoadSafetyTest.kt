package de.corespace.shroud.core.transcription

import de.corespace.shroud.core.keys.SealedLocalState
import de.corespace.shroud.core.storage.StorageSeal
import de.corespace.shroud.testing.FakeSharedPreferences
import de.corespace.shroud.testing.SealedTestKey
import de.corespace.shroud.testing.TempDirRule
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.Locale

/**
 * What keeps a Qwen3-ASR load from losing a recording: the record-start prefetch only downloads,
 * a load is refused when the phone has too little memory, and a load that ended the process is
 * remembered until the user asks again. The model is a fake [QwenRuntime]; nothing native is built.
 */
class QwenLoadSafetyTest {
    @get:Rule val temp = TempDirRule()

    private class FakeFiles(var installed: Boolean) : QwenModelFiles {
        var installs = 0
        override fun isInstalled(id: TranscriptionModelId) = installed
        override fun directory(id: TranscriptionModelId) = File("unused")
        override fun vadFile() = File("unused")
        override suspend fun install(id: TranscriptionModelId, progress: (Double) -> Unit) {
            installs += 1
            progress(0.5)
            progress(1.0)
            installed = true
        }
    }

    /** A loaded model that hears no speech: a run ends with an empty text. */
    private class SilentRuntime(override val model: TranscriptionModelId) : QwenRuntime {
        var released = false
        override fun resetVad() = Unit
        override fun acceptWindow(samples: FloatArray) = Unit
        override fun flushVad() = Unit
        override fun popSegment(): Pair<Long, Int>? = null
        override fun decode(samples: FloatArray, language: String?) = ""
        override fun release() {
            released = true
        }
    }

    private class Rig(
        installed: Boolean,
        val prefs: FakeSharedPreferences = FakeSharedPreferences(),
        val seal: StorageSeal = StorageSeal(),
        var memory: MemoryReading? = PLENTY,
        val key: String = QwenLoadInFlight.APP_KEY,
    ) {
        val files = FakeFiles(installed)
        val runtimes = mutableListOf<SilentRuntime>()
        var loadFlagSeenByLoad: Boolean? = null
        var loadThrows: Throwable? = null
        val inFlight = QwenLoadInFlight(prefs, seal, key)
        val engine = SherpaQwenEngine(
            files, Dispatchers.Unconfined, SherpaQwenEngine.ENGINE_ID,
            downloadsMissingModel = true,
            loadFailure = TranscriptionEngineError.COULD_NOT_LOAD,
            loader = { model ->
                loadFlagSeenByLoad = prefs.getBoolean(key, false)
                loadThrows?.let { throw it }
                SilentRuntime(model).also { runtimes += it }
            },
            loadInFlight = inFlight,
            memory = { memory },
        )
        val loads get() = runtimes.size
        val resident get() = runtimes.count { !it.released }
        val flag get() = prefs.getBoolean(key, false)
    }

    private fun voice(engine: SherpaQwenEngine, prefs: FakeSharedPreferences): VoiceTranscriber {
        val state = SealedLocalState().also { it.unlock(SealedTestKey.bytes()) }
        val memory = TranscriptionLanguageMemory(temp.file("v-${System.nanoTime()}/stats.sealed"), state, StorageSeal())
        val language = TranscriptionLanguage(prefs, StorageSeal())
        language.preferredLanguageTagsOverride = listOf("en-US")
        language.currentLocaleOverride = Locale.US
        val session = TranscriptionSession.forApp(engine, prefs, StorageSeal(), lock = engine.lockState)
        return VoiceTranscriber(session, language, memory, { true }, { _, _ -> FloatArray(16_000) })
    }

    private suspend fun failure(block: suspend () -> Unit): Throwable {
        try {
            block()
        } catch (e: Throwable) {
            return e
        }
        fail("expected a failure")
        error("unreachable")
    }

    // P1 — the record-start prefetch only downloads.

    @Test
    fun thePrefetchDownloadsAMissingModelAndNeverLoadsIt() = runBlocking {
        val rig = Rig(installed = false)
        val voice = voice(rig.engine, rig.prefs)
        assertFalse(voice.modelIsInstalled())
        assertTrue(voice.prepareModel())
        assertEquals(1, rig.files.installs)
        assertEquals("the prefetch never loads the model", 0, rig.loads)
        assertTrue("installed once the files are there, with nothing loaded", voice.modelIsInstalled())
    }

    @Test
    fun aTranscriptionAfterThePrefetchLoadsTheModelThen() = runBlocking {
        val rig = Rig(installed = false)
        val voice = voice(rig.engine, rig.prefs)
        voice.prepareModel()
        assertEquals("", voice.transcribe(byteArrayOf(1), "audio/mp4"))
        assertEquals(1, rig.loads)
    }

    // P2 — the memory rule.

    @Test
    fun enoughMemoryAllowsTheLoad() {
        assertTrue(QwenLoadSafety.allowsLoad(reading(availMb = 4_000, thresholdMb = 200), TranscriptionModelId.Qwen3_0_6B))
    }

    @Test
    fun lowMemoryRefusesTheLoad() {
        assertFalse(QwenLoadSafety.allowsLoad(reading(availMb = 8_000, thresholdMb = 200, low = true), TranscriptionModelId.Qwen3_0_6B))
    }

    @Test
    fun lessThanTheNeedAboveTheThresholdRefusesTheLoad() {
        // 2 400 MB available, 200 MB of it the system's threshold: 2 200 MB < 2 300 MB.
        assertFalse(QwenLoadSafety.allowsLoad(reading(availMb = 2_400, thresholdMb = 200), TranscriptionModelId.Qwen3_0_6B))
        assertTrue(QwenLoadSafety.allowsLoad(reading(availMb = 2_500, thresholdMb = 200), TranscriptionModelId.Qwen3_0_6B))
    }

    @Test
    fun anUnknownReadingAllowsTheLoad() {
        assertTrue(QwenLoadSafety.allowsLoad(null, TranscriptionModelId.Qwen3_0_6B))
        assertTrue(QwenLoadSafety.allowsLoad(MemoryReading(availableBytes = 0, thresholdBytes = 0, lowMemory = false), TranscriptionModelId.Qwen3_0_6B))
        assertTrue(QwenLoadSafety.allowsLoad(MemoryReading(availableBytes = -1, thresholdBytes = -1, lowMemory = false), TranscriptionModelId.Qwen3_1_7B))
    }

    @Test
    fun theTestModelNeedsMoreThanTheAppModel() {
        assertEquals(2_300L * MB, QwenLoadSafety.needBytes(TranscriptionModelId.Qwen3_0_6B))
        assertEquals(3_400L * MB, QwenLoadSafety.needBytes(TranscriptionModelId.Qwen3_1_7B))
        val threeGb = reading(availMb = 3_000, thresholdMb = 0)
        assertTrue(QwenLoadSafety.allowsLoad(threeGb, TranscriptionModelId.Qwen3_0_6B))
        assertFalse(QwenLoadSafety.allowsLoad(threeGb, TranscriptionModelId.Qwen3_1_7B))
    }

    @Test
    fun aRefusedLoadNeverReachesTheRuntimeLoadsNothingAndSaysSo() = runBlocking {
        val rig = Rig(installed = true, memory = reading(availMb = 8_000, thresholdMb = 200, low = true))
        val e = failure { rig.engine.prepare(TranscriptionModelId.Qwen3_0_6B) }
        assertTrue("got $e", e is TranscriptionEngineError.Failed)
        assertEquals("The speech model could not be loaded on this phone.", e.message)
        assertEquals(0, rig.loads)
        assertEquals(0, rig.resident)
        assertFalse("a refused load leaves no in-flight flag", rig.flag)
    }

    @Test
    fun theBubbleShowsTheLoadSentenceWhenAnAutomaticRunIsRefusedForMemory() = runBlocking {
        val prefs = FakeSharedPreferences()
        val files = FakeFiles(installed = true)
        // The app's own instance: refused before sherpa-onnx is touched, so no native code runs here.
        val engine = SherpaQwenEngine.forApp(
            files,
            QwenLoadInFlight(prefs, StorageSeal(), QwenLoadInFlight.APP_KEY),
            memory = { reading(availMb = 1_500, thresholdMb = 200) },
        )
        val e = failure { voice(engine, prefs).transcribe(byteArrayOf(1), "audio/mp4") }
        assertTrue("got $e", e is TranscribeException)
        assertEquals("The speech model could not be loaded on this phone.", e.message)
    }

    @Test
    fun aRunTheUserAskedForLoadsEvenWhenTheMemoryRuleWouldRefuse() = runBlocking {
        val rig = Rig(installed = true, memory = reading(availMb = 1_500, thresholdMb = 200))
        val voice = voice(rig.engine, rig.prefs)
        failure { voice.transcribe(byteArrayOf(1), "audio/mp4") }
        assertEquals("the automatic run is refused", 0, rig.loads)
        assertEquals("", voice.transcribe(byteArrayOf(1), "audio/mp4", userAsked = true))
        assertEquals("the tap loads", 1, rig.loads)
        assertEquals("with the in-flight flag set during the load", true, rig.loadFlagSeenByLoad)
    }

    @Test
    fun theUsersGoAheadCoversOneRunOnly() = runBlocking {
        val rig = Rig(installed = true, memory = reading(availMb = 1_500, thresholdMb = 200))
        val voice = voice(rig.engine, rig.prefs)
        voice.transcribe(byteArrayOf(1), "audio/mp4", userAsked = true)
        rig.engine.release()
        failure { voice.transcribe(byteArrayOf(1), "audio/mp4") }
        assertEquals("the automatic run after it is checked again", 1, rig.loads)
    }

    // P3 — a load that ended the process is remembered.

    @Test
    fun theFlagIsSetDuringTheLoadAndClearedAfterIt() = runBlocking {
        val rig = Rig(installed = true)
        rig.engine.prepare(TranscriptionModelId.Qwen3_0_6B)
        assertEquals("set before the native load starts", true, rig.loadFlagSeenByLoad)
        assertFalse("cleared once the load returned", rig.flag)
        assertEquals(1, rig.loads)
    }

    @Test
    fun theFlagIsClearedAfterALoadThatThrows() = runBlocking {
        val rig = Rig(installed = true)
        rig.loadThrows = IllegalStateException("native refused")
        failure { rig.engine.prepare(TranscriptionModelId.Qwen3_0_6B) }
        assertEquals(true, rig.loadFlagSeenByLoad)
        assertFalse(rig.flag)
    }

    @Test
    fun aFlagLeftByAKilledProcessRefusesAnAutomaticRunAndStays() = runBlocking {
        val prefs = FakeSharedPreferences(mapOf(QwenLoadInFlight.APP_KEY to true))
        val rig = Rig(installed = true, prefs = prefs)
        val e = failure { voice(rig.engine, prefs).transcribe(byteArrayOf(1), "audio/mp4") }
        assertEquals("The speech model could not be loaded on this phone.", e.message)
        assertEquals("nothing loaded", 0, rig.loads)
        assertTrue("an automatic run does not clear it", rig.flag)
        // Again in the same process: still refused, still nothing loaded.
        failure { voice(rig.engine, prefs).transcribe(byteArrayOf(1), "audio/mp4") }
        assertEquals(0, rig.loads)
        assertTrue(rig.flag)
    }

    @Test
    fun aRunTheUserAskedForClearsTheFlagAndLoads() = runBlocking {
        val prefs = FakeSharedPreferences(mapOf(QwenLoadInFlight.APP_KEY to true))
        val rig = Rig(installed = true, prefs = prefs)
        val voice = voice(rig.engine, prefs)
        failure { voice.transcribe(byteArrayOf(1), "audio/mp4") }
        assertEquals("", voice.transcribe(byteArrayOf(1), "audio/mp4", userAsked = true))
        assertEquals(1, rig.loads)
        assertEquals("the retried load set it again", true, rig.loadFlagSeenByLoad)
        assertFalse("and cleared it when it returned", rig.flag)
    }

    @Test
    fun thePrefetchNeverClearsTheFlag() = runBlocking {
        val prefs = FakeSharedPreferences(mapOf(QwenLoadInFlight.APP_KEY to true))
        val rig = Rig(installed = false, prefs = prefs)
        assertTrue(voice(rig.engine, prefs).prepareModel())
        assertEquals(1, rig.files.installs)
        assertEquals(0, rig.loads)
        assertTrue(rig.flag)
    }

    @Test
    fun aUserRetryOnAPhoneShortOfMemoryLoadsAndLeavesNoFlag() = runBlocking {
        val prefs = FakeSharedPreferences(mapOf(QwenLoadInFlight.APP_KEY to true))
        val rig = Rig(installed = true, prefs = prefs, memory = reading(availMb = 100, thresholdMb = 50))
        voice(rig.engine, prefs).transcribe(byteArrayOf(1), "audio/mp4", userAsked = true)
        assertEquals("the tap skips the memory check", 1, rig.loads)
        assertFalse("the load returned, so its flag is cleared", rig.flag)
    }

    @Test
    fun whileSealedTheFlagIsNeitherWrittenNorRead() = runBlocking {
        val seal = StorageSeal().also { it.seal() }
        val prefs = FakeSharedPreferences(mapOf(QwenLoadInFlight.APP_KEY to true))
        val rig = Rig(installed = true, prefs = prefs, seal = seal)
        rig.engine.prepare(TranscriptionModelId.Qwen3_0_6B)
        assertEquals("treated as not set: the load ran", 1, rig.loads)
        assertTrue("and nothing was written", rig.flag)
    }

    @Test
    fun theTestEngineKeepsItsOwnFlag() = runBlocking {
        assertEquals("transcription.qwen.loadInFlight", QwenLoadInFlight.APP_KEY)
        assertEquals("transcription.qwen-test.loadInFlight", QwenLoadInFlight.TEST_KEY)
        val prefs = FakeSharedPreferences(mapOf(QwenLoadInFlight.APP_KEY to true))
        val rig = Rig(installed = true, prefs = prefs, key = QwenLoadInFlight.TEST_KEY)
        rig.engine.prepare(TranscriptionModelId.Qwen3_1_7B)
        assertEquals("the app's flag does not stop the test engine", 1, rig.loads)
        assertTrue(prefs.getBoolean(QwenLoadInFlight.APP_KEY, false))
    }

    private companion object {
        const val MB = 1024L * 1024L
        val PLENTY = MemoryReading(availableBytes = 8_000L * MB, thresholdBytes = 200L * MB, lowMemory = false)

        fun reading(availMb: Long, thresholdMb: Long, low: Boolean = false) =
            MemoryReading(availableBytes = availMb * MB, thresholdBytes = thresholdMb * MB, lowMemory = low)
    }
}
