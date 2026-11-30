package de.corespace.shroud.core.transcription.test

import de.corespace.shroud.core.storage.StorageSeal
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
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

@OptIn(ExperimentalCoroutinesApi::class)
/** The test-transcription coordinator, against fake engines. Nothing here touches a store, sharing or language history. */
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

        override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) {
            events += "$id prepare ${model.raw}"
            clock.now += prepareNanos
        }

        override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput {
            events += "$id transcribe"
            lastRequest = request
            gate?.await()
            failure?.let { throw it }
            clock.now += transcribeNanos
            return TranscriptionOutput(text, language, 0.0, null)
        }

        override suspend fun release() {
            releases += 1
        }
    }

    private class Clock { var now = 0L }

    private class Rig(val scope: TestScope) {
        val events = mutableListOf<String>()
        val clock = Clock()
        val prefs = FakeSharedPreferences()
        val slot = TranscriptionModelSlot()
        val qwen = FakeEngine("sherpa-qwen3", events, clock)
        val whisper = FakeEngine("whispercpp-test", events, clock)
        var qwenInstalled = true
        var pin: String? = null
        var decodes = 0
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
            decode = { bytes ->
                decodes += 1
                events += "decode"
                FloatArray(bytes.size * 1600)
            },
            clean = { it.trim() },
            pinnedLanguage = { pin },
            peakMemoryBytes = { 777L },
            clock = { clock.now },
            scope = scope,
        )

        init {
            slot.register(SlotOwner.Normal) { normalEvictions += "normal" }
            slot.register(SlotOwner.Test) { test.release() }
        }
    }

    @Test
    fun aRunEndsInDoneWithCleanedTextAndTheModelName() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.clock.now = 0
        rig.qwen.transcribeNanos = 2_000_000_000
        rig.test.run("m1", ByteArray(10))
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
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        assertEquals(TestTranscriptState.Failed("No speech found"), rig.test.states.value["m1"])
    }

    @Test
    fun aMissingModelFailsWithTheDownloadSentence() = runTest {
        val rig = Rig(this)
        rig.qwenInstalled = false
        rig.test.select(TranscriptionModelId.Qwen3_1_7B)
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        assertEquals(TestTranscriptState.Failed("This test model is not downloaded."), rig.test.states.value["m1"])
        assertEquals(0, rig.decodes)
    }

    @Test
    fun anEngineErrorShowsItsOwnSentenceAndOtherErrorsAGenericOne() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.qwen.failure = TranscriptionEngineError.Failed("It broke.")
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        assertEquals(TestTranscriptState.Failed("It broke."), rig.test.states.value["m1"])
        rig.qwen.failure = IllegalStateException("/data/secret/path hello")
        rig.test.run("m2", ByteArray(10))
        runCurrent()
        assertEquals(TestTranscriptState.Failed("The test model could not transcribe this note."), rig.test.states.value["m2"])
    }

    @Test
    fun aRunNeverTouchesStoreSharingOrLanguageHistory() = runTest {
        // Part 2: the only observable outputs are the states map and the calls on the injected fakes.
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        assertEquals(
            listOf("decode", "sherpa-qwen3 prepare qwen3-0.6b", "sherpa-qwen3 transcribe"),
            rig.events,
        )
        assertEquals(1, rig.decodes)
        assertEquals(setOf("m1"), rig.test.states.value.keys)
        assertEquals(setOf("transcription.test.model", "transcription.sherpa-qwen3.ready"), rig.prefs.all.keys)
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
        rig.test.run("q", ByteArray(10))
        runCurrent()
        rig.test.select(TranscriptionModelId.Base)
        rig.test.run("w", ByteArray(10))
        runCurrent()
        assertTrue(rig.events.contains("sherpa-qwen3 transcribe"))
        assertTrue(rig.events.contains("whispercpp-test prepare base"))
        assertTrue(rig.events.contains("whispercpp-test transcribe"))
        assertEquals("Whisper Base", (rig.test.states.value["w"] as TestTranscriptState.Done).result.modelName)
        assertEquals(1, rig.qwen.releases)
    }

    @Test
    fun theGlobalPinIsPassedAsTheRequestLanguage() = runTest {
        val rig = Rig(this)
        rig.pin = "de"
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        assertEquals("de", rig.qwen.lastRequest?.language)
        rig.pin = null
        rig.test.run("m2", ByteArray(10))
        runCurrent()
        assertNull(rig.qwen.lastRequest?.language)
    }

    @Test
    fun cancelStopsTheRunRemovesItsStateAndFreesTheSlot() = runTest {
        val rig = Rig(this)
        rig.qwen.gate = CompletableDeferred()
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10))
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
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        assertEquals(1, rig.decodes)
        rig.qwen.gate!!.complete(Unit)
        runCurrent()
        assertTrue(rig.test.states.value["m1"] is TestTranscriptState.Done)
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        assertEquals(2, rig.decodes)
    }

    @Test
    fun clearCancelsEverythingAndEmptiesStates() = runTest {
        val rig = Rig(this)
        rig.qwen.gate = CompletableDeferred()
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10))
        rig.test.run("b", ByteArray(10))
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
        rig.test.run("a", ByteArray(10))
        runCurrent()
        assertEquals(TranscriptionModelId.Qwen3_0_6B, rig.test.selectedModel.value)
        rig.test.select(null)
        runCurrent()
        assertNull(rig.test.selectedModel.value)
        assertFalse(rig.prefs.contains("transcription.test.model"))
        assertTrue(rig.test.states.value.isEmpty())
        assertEquals(1, rig.qwen.releases)
        rig.test.run("b", ByteArray(10))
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
        whisperTestEngine = { rig.whisper }, qwenInstalled = { true }, decode = { FloatArray(0) }, clean = { it },
        pinnedLanguage = { null }, peakMemoryBytes = { 0 }, clock = { 0 }, scope = scope,
    )

    @Test
    fun anAbsentQwenEngineFailsWithTheDownloadSentence() = runTest {
        val rig = Rig(this)
        val noQwen = coordinatorOn(rig, this)
        noQwen.select(TranscriptionModelId.Qwen3_0_6B)
        noQwen.run("m", ByteArray(1))
        runCurrent()
        assertEquals(TestTranscriptState.Failed("This test model is not downloaded."), noQwen.states.value["m"])
    }

    @Test
    fun decodeTimeExcludesModelLoad() = runTest {
        val rig = Rig(this)
        rig.qwen.prepareNanos = 5_000_000_000
        rig.qwen.transcribeNanos = 2_000_000_000
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("m1", ByteArray(10))
        runCurrent()
        val done = rig.test.states.value["m1"] as TestTranscriptState.Done
        assertEquals(2.0, done.result.decodeSeconds, 0.0001)
    }

    @Test
    fun theLoadingStateShowsOnlyWhenTheModelIsNotYetPrepared() = runTest {
        val rig = Rig(this)
        rig.test.select(TranscriptionModelId.Qwen3_0_6B)
        rig.test.run("a", ByteArray(10))
        assertEquals(TestTranscriptState.LoadingModel, rig.test.states.value["a"])
        runCurrent()
        rig.qwen.gate = CompletableDeferred()
        rig.test.run("b", ByteArray(10))
        assertEquals(TestTranscriptState.Transcribing, rig.test.states.value["b"])
        rig.qwen.gate!!.complete(Unit)
        runCurrent()
    }
}
