package de.corespace.shroud.core.transcription.test

import de.corespace.shroud.core.storage.StorageSeal
import de.corespace.shroud.core.transcription.SherpaQwenEngine
import de.corespace.shroud.core.transcription.SlotOwner
import de.corespace.shroud.core.transcription.TranscriptionEngine
import de.corespace.shroud.core.transcription.TranscriptionEngineError
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.TranscriptionModelSlot
import de.corespace.shroud.core.transcription.TranscriptionOutput
import de.corespace.shroud.core.transcription.TranscriptionRequest
import de.corespace.shroud.core.transcription.TranscriptionSession
import de.corespace.shroud.testing.FakeSharedPreferences
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** The test-transcription coordinator, against fake engines. Nothing here touches a store, sharing or language history. */
@OptIn(ExperimentalCoroutinesApi::class)
class TestTranscriptionTest {
    private class FakeEngine(override val id: String, val events: MutableList<String>, val clock: Clock) : TranscriptionEngine {
        var text = "  hello world  "
        var language: String? = "en"
        var prepareNanos = 0L
        var transcribeNanos = 0L
        var gate: CompletableDeferred<Unit>? = null
        var failure: Throwable? = null
        var lastRequest: TranscriptionRequest? = null
        var releases = 0
        var prepares = 0

        /** [prepares] at each [retryFailedLoad], so a test can see the retry came before the load. */
        val retriesBeforePrepare = mutableListOf<Int>()

        /** Thrown by [prepare] after it is counted, as a model that is installed but will not load. */
        var prepareFailure: Throwable? = null

        /** Thrown by [release] after it is counted. */
        var releaseFailure: Throwable? = null

        /** Runs once at the end of the next [prepare], inside its slot turn. */
        var afterPrepare: (() -> Unit)? = null

        /** When true the gate wait ignores cancellation, so the job resumes after a cancel and tries to write. */
        var ignoreCancel = false

        /** Returns the request's language as the output's, as the Qwen engine does for a language it supports. */
        var echoRequestLanguage = false

        /** Parks [prepare] the same way, so a run can be caught while loading a cold model. */
        var prepareGate: CompletableDeferred<Unit>? = null

        override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) {
            events += "$id prepare ${model.raw}"
            prepares += 1
            prepareGate?.let { withContext(NonCancellable) { it.await() } }
            clock.now += prepareNanos
            prepareFailure?.let { throw it }
            afterPrepare?.also { afterPrepare = null }?.invoke()
        }

        override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput {
            events += "$id transcribe"
            lastRequest = request
            gate?.let { if (ignoreCancel) withContext(NonCancellable) { it.await() } else it.await() }
            events += "$id transcribe end"
            failure?.let { throw it }
            clock.now += transcribeNanos
            return TranscriptionOutput(text, if (echoRequestLanguage) request.language else language, 0.0, null)
        }

        override suspend fun retryFailedLoad() {
            retriesBeforePrepare += prepares
        }

        override suspend fun release() {
            events += "$id release"
            releases += 1
            releaseFailure?.let { throw it }
        }
    }

    private companion object {
        const val FAILING_AUDIO = 99
    }

    private class Clock { var now = 0L }

    private class Rig(val scope: TestScope) {
        val events = mutableListOf<String>()
        val clock = Clock()
        val prefs = FakeSharedPreferences()
        val slot = TranscriptionModelSlot()
        val qwen = FakeEngine("sherpa-qwen3-test", events, clock)
        val whisper = FakeEngine("whispercpp-test", events, clock)
        var qwenInstalled = true
        var whisperInstalled = true
        var decodeNanos = 0L
        var pin: String? = null
        var decodes = 0
        var peakResets = 0
        val normalEvictions = mutableListOf<String>()
        val test = TestTranscription(
            prefs = prefs,
            seal = StorageSeal(),
            newSession = { engine ->
                TranscriptionSession(engine, prefs, StorageSeal(), TestTranscription.MODEL_KEY, slot, SlotOwner.Test)
            },
            qwenEngine = { qwen },
            whisperTestEngine = { whisper },
            qwenInstalled = { qwenInstalled },
            whisperInstalled = { whisperInstalled },
            decode = { bytes ->
                if (bytes.size == FAILING_AUDIO) throw OutOfMemoryError("decode")
                decodes += 1
                clock.now += decodeNanos
                events += "decode"
                FloatArray(bytes.size * 1600)
            },
            clean = { it.trim() },
            pinnedLanguage = { pin },
            peakMemoryBytes = { 777L },
            resetPeakMemory = {
                peakResets += 1
                events += "reset peak"
            },
            clock = { clock.now },
            scope = scope,
            slot = slot,
        )

        init {
            slot.register(SlotOwner.Normal) { normalEvictions += "normal" }
            slot.register(SlotOwner.Test) { test.evict() }
        }
    }

    @Test
    fun aRunEndsInDoneWithCleanedTextAndTheModelName() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.clock.now = 0
        rig.qwen.transcribeNanos = 2_000_000_000
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        val done = rig.test.states.value["m1"] as TestTranscriptState.Done
        assertEquals("hello world", done.result.text)
        assertEquals("Qwen3-ASR 0.6B", done.result.modelName)
        assertEquals("en", done.result.language)
        assertEquals(1.0, done.result.audioSeconds, 0.0001)
        assertEquals(777L, done.result.peakMemoryBytes)
    }

    @Test
    fun emptyTextBecomesNoSpeechFound() = runTest {
        val rig = Rig(this)
        rig.qwen.text = "   "
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Failed("No speech found"), rig.test.states.value["m1"])
    }

    @Test
    fun aMissingModelFailsWithTheDownloadSentence() = runTest {
        val rig = Rig(this)
        rig.qwenInstalled = false
        rig.test.select(TranscriptionModelId.Qwen3_1_7B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Failed("This test model is not downloaded."), rig.test.states.value["m1"])
        assertEquals(0, rig.decodes)
    }

    @Test
    fun anEngineErrorShowsItsOwnSentenceAndOtherErrorsAGenericOne() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.qwen.failure = TranscriptionEngineError.Failed("It broke.")
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Failed("It broke."), rig.test.states.value["m1"])
        rig.qwen.failure = IllegalStateException("/data/secret/path hello")
        rig.test.run("m2", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Failed("The test model could not transcribe this note."), rig.test.states.value["m2"])
    }

    @Test
    fun aRunNeverTouchesStoreSharingOrLanguageHistory() = runTest {
        // Part 2: the only observable outputs are the states map and the calls on the injected fakes.
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(
            listOf("reset peak", "decode", "sherpa-qwen3-test prepare qwen3-0.6b", "sherpa-qwen3-test transcribe", "sherpa-qwen3-test transcribe end"),
            rig.events,
        )
        assertEquals(1, rig.decodes)
        assertEquals(setOf("m1"), rig.test.states.value.keys)
        assertEquals(setOf("transcription.test.model", "transcription.sherpa-qwen3-test.ready"), rig.prefs.all.keys)
    }

    @Test
    fun theCoordinatorSourceNamesNoStoreSharingOrLanguageHistoryAndWritesNoFiles() {
        // Part 1: structural. The coordinator cannot reach what it never names.
        val forbidden = listOf(
            "AnnotationSender", "SendPipeline", "MessageStore", "LocalMessageStore", "TranscriptionLanguageMemory",
            "shareTranscript", "applyOwnVoiceTranscript", "Log.", "println", "createTempFile", "cacheDir",
        )
        val folder = File("src/main/java/de/corespace/shroud/core/transcription/test")
        for (name in listOf("TestTranscription.kt", "TestTranscriptResult.kt")) {
            val file = File(folder, name)
            assertTrue("${file.absolutePath} must exist", file.isFile)
            val text = file.readText()
            for (token in forbidden) assertFalse("$name mentions $token", text.contains(token))
        }
    }

    @Test
    fun aQwenModelUsesTheQwenEngineAndAWhisperModelTheTestWhisperEngine() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("q", ByteArray(10), null)
        runCurrent()
        rig.test.select(TranscriptionModelId.Base)
        rig.test.run("w", ByteArray(10), null)
        runCurrent()
        assertTrue(rig.events.contains("sherpa-qwen3-test transcribe"))
        assertTrue(rig.events.contains("whispercpp-test prepare base"))
        assertTrue(rig.events.contains("whispercpp-test transcribe"))
        assertEquals("Whisper Base", (rig.test.states.value["w"] as TestTranscriptState.Done).result.modelName)
        assertEquals(1, rig.qwen.releases)
    }

    @Test
    fun aWhisperTestModelGetsTheGlobalPinAndIgnoresTheHint() = runTest {
        val rig = Rig(this)
        rig.pin = "de"
        rig.test.select(TranscriptionModelId.Base)
        rig.test.run("m1", ByteArray(10), "fr")
        runCurrent()
        assertEquals("de", rig.whisper.lastRequest?.language)
        rig.pin = null
        rig.test.run("m2", ByteArray(10), "fr")
        runCurrent()
        assertNull(rig.whisper.lastRequest?.language)
    }

    @Test
    fun aQwenTestModelGetsTheCallersHintAndNotItsOwnPinRead() = runTest {
        val rig = Rig(this)
        rig.pin = "fr"
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), "de")
        runCurrent()
        assertEquals("de", rig.qwen.lastRequest?.language)
        rig.test.run("m2", ByteArray(10), null)
        runCurrent()
        assertNull("no hint: the model detects, pin or not", rig.qwen.lastRequest?.language)
    }

    @Test
    fun aQwenResultNamesTheLanguageTheModelWasTold() = runTest {
        val rig = Rig(this)
        rig.qwen.echoRequestLanguage = true
        rig.test.select(TranscriptionModelId.Qwen3_1_7B)
        rig.test.run("m1", ByteArray(10), "de")
        runCurrent()
        assertEquals("de", (rig.test.states.value["m1"] as TestTranscriptState.Done).result.language)
    }

    @Test
    fun theLanguageHintSwitchIsOnByDefaultAndKeepsRunsAndResults() = runTest {
        val rig = Rig(this)
        assertTrue(rig.test.languageHintEnabled.value)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), "de")
        runCurrent()
        rig.qwen.gate = CompletableDeferred()
        rig.test.run("m2", ByteArray(10), "de")
        runCurrent()

        rig.test.setLanguageHintEnabled(false)

        assertFalse(rig.test.languageHintEnabled.value)
        assertEquals(false, rig.prefs.getBoolean(TestTranscription.LANGUAGE_HINT_KEY, true))
        assertTrue(rig.test.states.value["m1"] is TestTranscriptState.Done)
        assertEquals(TestTranscriptState.Transcribing, rig.test.states.value["m2"])
        rig.qwen.gate?.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value["m2"] is TestTranscriptState.Done)

        rig.test.setLanguageHintEnabled(true)
        assertTrue(rig.test.languageHintEnabled.value)
        assertEquals(true, rig.prefs.getBoolean(TestTranscription.LANGUAGE_HINT_KEY, false))
    }

    @Test
    fun cancelStopsTheRunRemovesItsStateAndFreesTheSlot() = runTest {
        val rig = Rig(this)
        rig.qwen.gate = CompletableDeferred()
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Transcribing, rig.test.states.value["m1"])
        rig.test.cancel("m1")
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
        val normal = async { rig.slot.run(SlotOwner.Normal) { 1 } }
        runCurrent()
        assertTrue(normal.isCompleted)
    }

    @Test
    fun aRunInProgressIsNotStartedTwiceButAFinishedOneRunsAgain() = runTest {
        val rig = Rig(this)
        rig.qwen.gate = CompletableDeferred()
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(1, rig.decodes)
        rig.qwen.gate!!.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value["m1"] is TestTranscriptState.Done)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(2, rig.decodes)
    }

    @Test
    fun clearCancelsEverythingAndEmptiesStates() = runTest {
        val rig = Rig(this)
        rig.qwen.gate = CompletableDeferred()
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        rig.test.run("b", ByteArray(10), null)
        runCurrent()
        rig.test.clear()
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
        rig.qwen.gate!!.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun selectingOffReleasesTheTestEngineAndForgetsTheChoice() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        assertEquals(TranscriptionModelId.Qwen3_0_6B, rig.test.selectedModel.value)
        rig.test.select(null)
        runCurrent()
        assertNull(rig.test.selectedModel.value)
        assertFalse(rig.prefs.contains("transcription.test.model"))
        assertTrue(rig.test.states.value.isEmpty())
        assertEquals(1, rig.qwen.releases)
        rig.test.run("b", ByteArray(10), null)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun theStoredChoiceIsReadBackAndAnUnknownOneMeansOff() = runTest {
        val rig = Rig(this)
        rig.prefs.edit().putString("transcription.test.model", "qwen3-1.7b").commit()
        assertEquals(TranscriptionModelId.Qwen3_1_7B, coordinatorOn(rig, this).selectedModel.value)
        rig.prefs.edit().putString("transcription.test.model", "bogus").commit()
        assertNull(coordinatorOn(rig, this).selectedModel.value)
    }

    private fun coordinatorOn(rig: Rig, scope: TestScope) = TestTranscription(
        prefs = rig.prefs, seal = StorageSeal(), newSession = { error("unused") }, qwenEngine = { null },
        whisperTestEngine = { rig.whisper }, qwenInstalled = { true }, whisperInstalled = { true }, decode = { FloatArray(0) }, clean = { it },
        pinnedLanguage = { null }, peakMemoryBytes = { 0 }, clock = { 0 }, scope = scope,
    )

    @Test
    fun anAbsentQwenEngineFailsWithTheDownloadSentence() = runTest {
        val rig = Rig(this)
        val noQwen = coordinatorOn(rig, this)
        noQwen.select(TranscriptionModelId.Qwen3_0_6B)
        noQwen.run("m", ByteArray(1), null)
        runCurrent()
        assertEquals(TestTranscriptState.Failed("This test model is not downloaded."), noQwen.states.value["m"])
    }

    @Test
    fun decodeTimeExcludesModelLoad() = runTest {
        // Only the engine's own transcribe is timed: not the audio decode (7 s), not the load (5 s).
        val rig = Rig(this)
        rig.qwen.prepareNanos = 5_000_000_000
        rig.qwen.transcribeNanos = 2_000_000_000
        rig.decodeNanos = 7_000_000_000
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        val done = rig.test.states.value["m1"] as TestTranscriptState.Done
        assertEquals(2.0, done.result.decodeSeconds, 0.0001)
    }

    @Test
    fun aRunAfterAnEvictionLoadsAgainShowsLoadingAndExcludesTheLoadFromDecodeTime() = runTest {
        val rig = Rig(this)
        rig.qwen.prepareNanos = 5_000_000_000
        rig.qwen.transcribeNanos = 2_000_000_000
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        assertEquals(1, rig.qwen.prepares)
        rig.slot.run(SlotOwner.Normal) { }
        assertEquals(1, rig.qwen.releases)
        rig.test.run("a", ByteArray(10), null)
        assertEquals(TestTranscriptState.LoadingModel, rig.test.states.value["a"])
        runCurrent()
        assertEquals(2, rig.qwen.prepares)
        val done = rig.test.states.value["a"] as TestTranscriptState.Done
        assertEquals(2.0, done.result.decodeSeconds, 0.0001)
    }

    @Test
    fun aRunAfterLockLoadsAgainAndShowsLoading() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        rig.test.onAppLocked()
        runCurrent()
        rig.test.run("b", ByteArray(10), null)
        assertEquals(TestTranscriptState.LoadingModel, rig.test.states.value["b"])
        runCurrent()
        assertEquals(2, rig.qwen.prepares)
    }

    @Test
    fun decodeTimeExcludesTheWaitForTheSlot() = runTest {
        // Between this run's prepare and its transcribe a normal job takes the slot and holds it for
        // 100 s (and evicts the test model, so transcribe loads it again for 5 s). Only the engine's
        // own 2 s transcribe counts.
        val rig = Rig(this)
        rig.qwen.prepareNanos = 5_000_000_000
        rig.qwen.transcribeNanos = 2_000_000_000
        val normalGate = CompletableDeferred<Unit>()
        rig.qwen.afterPrepare = {
            // Undispatched, so it queues for the slot while this prepare still holds it.
            launch(start = CoroutineStart.UNDISPATCHED) { rig.slot.run(SlotOwner.Normal) { normalGate.await() } }
        }
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Transcribing, rig.test.states.value["m1"])
        assertFalse(rig.events.contains("sherpa-qwen3-test transcribe"))
        rig.clock.now += 100_000_000_000
        normalGate.complete(Unit)
        runCurrent()
        val done = rig.test.states.value["m1"] as TestTranscriptState.Done
        assertEquals(2.0, done.result.decodeSeconds, 0.0001)
    }

    @Test
    fun anInstalledModelThatCannotLoadSaysSo() = runTest {
        val rig = Rig(this)
        rig.qwen.prepareFailure = TranscriptionEngineError.Failed(TestTranscription.COULD_NOT_LOAD)
        rig.test.select(TranscriptionModelId.Qwen3_1_7B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(
            TestTranscriptState.Failed("The test model could not be loaded on this phone."),
            rig.test.states.value["m1"],
        )
        // Nothing was marked warm: the next run shows the load again.
        rig.qwen.prepareFailure = null
        rig.test.run("m2", ByteArray(10), null)
        assertEquals(TestTranscriptState.LoadingModel, rig.test.states.value["m2"])
        runCurrent()
    }

    /** A run from the menu is the user asking again: the test engine may retry a load that once ended the process. */
    @Test
    fun eachRunFromTheMenuCountsAsTheUsersRetryBeforeItLoads() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_1_7B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        rig.test.run("b", ByteArray(10), null)
        runCurrent()
        // The first retry comes before the only load; the second run finds the model loaded.
        assertEquals(listOf(0, 1), rig.qwen.retriesBeforePrepare)
        assertEquals(1, rig.qwen.prepares)
    }

    @Test
    fun eachRunResetsThePeakMemoryBeforeItStarts() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        rig.test.run("b", ByteArray(10), null)
        runCurrent()
        assertEquals(2, rig.peakResets)
        assertTrue(rig.events.indexOf("reset peak") < rig.events.indexOf("decode"))
    }

    @Test
    fun aThrowingTestEvictorDoesNotFailANormalRun() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        rig.qwen.releaseFailure = IllegalStateException("native free failed")
        assertEquals(42, rig.slot.run(SlotOwner.Normal) { 42 })
        assertEquals(1, rig.qwen.releases)
        // The model may still be loaded, so the next run prepares again.
        rig.qwen.releaseFailure = null
        rig.test.run("b", ByteArray(10), null)
        assertEquals(TestTranscriptState.LoadingModel, rig.test.states.value["b"])
        runCurrent()
    }

    @Test
    fun theLoadingStateShowsOnlyWhenTheModelIsNotYetPrepared() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        assertEquals(TestTranscriptState.LoadingModel, rig.test.states.value["a"])
        runCurrent()
        rig.qwen.gate = CompletableDeferred()
        rig.test.run("b", ByteArray(10), null)
        assertEquals(TestTranscriptState.Transcribing, rig.test.states.value["b"])
        rig.qwen.gate!!.complete(Unit)
        runCurrent()
    }

    private suspend fun TestScope.parkedRun(rig: Rig, id: String = "m1"): CompletableDeferred<Unit> {
        val gate = CompletableDeferred<Unit>()
        rig.qwen.gate = gate
        rig.qwen.ignoreCancel = true
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run(id, ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Transcribing, rig.test.states.value[id])
        return gate
    }

    @Test
    fun aLateWriteAfterCancelDoesNotBringTheStateBack() = runTest {
        val rig = Rig(this)
        val gate = parkedRun(rig)
        rig.test.cancel("m1")
        gate.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun aLateWriteAfterClearDoesNotBringTheStateBack() = runTest {
        val rig = Rig(this)
        val gate = parkedRun(rig)
        rig.test.clear()
        gate.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun aLateWriteAfterSelectingOffDoesNotBringTheStateBack() = runTest {
        val rig = Rig(this)
        val gate = parkedRun(rig)
        rig.test.select(null)
        gate.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun aStaleJobsLateWriteDoesNotOverwriteTheNewRun() = runTest {
        val rig = Rig(this)
        val first = parkedRun(rig)
        rig.test.cancel("m1")
        val second = CompletableDeferred<Unit>()
        rig.qwen.gate = second
        rig.qwen.ignoreCancel = false
        rig.qwen.text = "stale"
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        first.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value["m1"] !is TestTranscriptState.Done)
        rig.qwen.text = "fresh"
        second.complete(Unit)
        runCurrent()
        assertEquals("fresh", (rig.test.states.value["m1"] as TestTranscriptState.Done).result.text)
    }

    @Test
    fun anErrorFailsTheRunWithTheGenericSentenceAndFreesTheEngine() = runTest {
        val rig = Rig(this)
        rig.qwen.failure = OutOfMemoryError("oom /data/x")
        rig.test.select(TranscriptionModelId.Qwen3_1_7B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Failed("The test model could not transcribe this note."), rig.test.states.value["m1"])
        assertEquals(1, rig.qwen.releases)
    }

    @Test
    fun lockingTheAppClearsResultsAndFreesTheEngine() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        assertTrue(rig.test.states.value["a"] is TestTranscriptState.Done)
        rig.test.onAppLocked()
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
        assertEquals(1, rig.qwen.releases)
    }

    @Test
    fun anUndownloadedWhisperModelFailsBeforeAnyDecode() = runTest {
        val rig = Rig(this)
        rig.whisperInstalled = false
        rig.test.select(TranscriptionModelId.Base)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.Failed("This test model is not downloaded."), rig.test.states.value["m1"])
        assertEquals(0, rig.decodes)
        assertTrue(rig.events.isEmpty())
    }

    @Test
    fun theWhisperTestPathUsesItsOwnReadyMarkerOnly() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Base)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertEquals(setOf("transcription.test.model", "transcription.whispercpp-test.ready"), rig.prefs.all.keys)
    }

    /** The app's Qwen engine is `sherpa-qwen3`; a test run, even with the 1.7B, must not touch its ready marker. */
    @Test
    fun aQwenTestRunLeavesTheAppsReadyMarkerAlone() = runTest {
        val rig = Rig(this)
        val appMarker = TranscriptionSession.readyKey(SherpaQwenEngine.ENGINE_ID)
        rig.prefs.edit().putString(appMarker, TranscriptionModelId.Qwen3_0_6B.raw).commit()
        rig.test.select(TranscriptionModelId.Qwen3_1_7B)
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        assertTrue(rig.test.states.value["m1"] is TestTranscriptState.Done)
        assertEquals(SherpaQwenEngine.TEST_ENGINE_ID, rig.qwen.id)
        assertEquals("qwen3-0.6b", rig.prefs.getString(appMarker, null))
        assertEquals("qwen3-1.7b", rig.prefs.getString("transcription.sherpa-qwen3-test.ready", null))
    }

    @Test
    fun theNormalPathAndTheTestPathEvictEachOther() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        rig.slot.run(SlotOwner.Normal) { }
        assertEquals(1, rig.qwen.releases)
        assertTrue(rig.normalEvictions.isEmpty())
        rig.test.run("a", ByteArray(10), null)
        runCurrent()
        assertEquals(listOf("normal"), rig.normalEvictions)
    }

    /** Parks a run in `prepare` of a cold model, past the point where cancellation can reach it. */
    private suspend fun TestScope.parkedLoad(rig: Rig, id: String = "m1"): CompletableDeferred<Unit> {
        val gate = CompletableDeferred<Unit>()
        rig.qwen.prepareGate = gate
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run(id, ByteArray(10), null)
        runCurrent()
        assertEquals(TestTranscriptState.LoadingModel, rig.test.states.value[id])
        assertTrue(rig.events.contains("sherpa-qwen3-test prepare qwen3-0.6b"))
        return gate
    }

    @Test
    fun aRunParkedInLoadingLeavesNoStateAfterCancel() = runTest {
        val rig = Rig(this)
        val gate = parkedLoad(rig)
        rig.test.cancel("m1")
        gate.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun aRunParkedInLoadingLeavesNoStateAfterClear() = runTest {
        val rig = Rig(this)
        val gate = parkedLoad(rig)
        rig.test.clear()
        gate.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun aRunParkedInLoadingLeavesNoStateAfterSelectingOff() = runTest {
        val rig = Rig(this)
        val gate = parkedLoad(rig)
        rig.test.select(null)
        gate.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value.isEmpty())
    }

    @Test
    fun aStaleJobFinishingItsLoadDoesNotOverwriteTheNewRun() = runTest {
        val rig = Rig(this)
        val first = parkedLoad(rig)
        rig.test.cancel("m1")
        // The new run ends at once, without touching the engine.
        rig.qwenInstalled = false
        rig.test.run("m1", ByteArray(10), null)
        runCurrent()
        val failed = TestTranscriptState.Failed("This test model is not downloaded.")
        assertEquals(failed, rig.test.states.value["m1"])
        first.complete(Unit)
        runCurrent()
        // The first job's late Transcribing must not replace the new run's result.
        assertEquals(failed, rig.test.states.value["m1"])
    }

    @Test
    fun aFailureElsewhereDoesNotReleaseTheEngineUnderARunningDecode() = runTest {
        val rig = Rig(this)
        val gate = parkedRun(rig, "b")
        rig.test.run("a", ByteArray(FAILING_AUDIO), null)
        runCurrent()
        assertTrue(rig.test.states.value["a"] is TestTranscriptState.Failed)
        assertFalse(rig.events.contains("sherpa-qwen3-test release"))
        gate.complete(Unit)
        runCurrent()
        val end = rig.events.indexOf("sherpa-qwen3-test transcribe end")
        val release = rig.events.indexOf("sherpa-qwen3-test release")
        assertTrue(end >= 0 && release > end)
        assertTrue(rig.test.states.value["b"] is TestTranscriptState.Done)
    }

    @Test
    fun selectingOffDoesNotReleaseTheEngineUnderARunningDecode() = runTest {
        val rig = Rig(this)
        val gate = parkedRun(rig, "b")
        rig.test.select(null)
        runCurrent()
        assertFalse(rig.events.contains("sherpa-qwen3-test release"))
        gate.complete(Unit)
        runCurrent()
        assertTrue(rig.events.indexOf("sherpa-qwen3-test release") > rig.events.indexOf("sherpa-qwen3-test transcribe end"))
    }
}
