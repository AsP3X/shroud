package de.corespace.shroud.ui.conversation

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.storage.StorageSeal
import de.corespace.shroud.core.transcription.SlotOwner
import de.corespace.shroud.core.transcription.TranscriptionEngine
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.TranscriptionModelSlot
import de.corespace.shroud.core.transcription.TranscriptionOutput
import de.corespace.shroud.core.transcription.TranscriptionRequest
import de.corespace.shroud.core.transcription.TranscriptionSession
import de.corespace.shroud.core.transcription.test.TestTranscriptState
import de.corespace.shroud.core.transcription.test.TestTranscription
import de.corespace.shroud.testing.FakeSharedPreferences
import de.corespace.shroud.ui.conversation.ConversationFixtures.PEER
import de.corespace.shroud.ui.conversation.ConversationFixtures.message
import de.corespace.shroud.ui.conversation.menu.MessageMenuAction
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * "Transcribe with test model" on the conversation: the audio goes to the test coordinator and
 * nowhere else; no model, no run; leaving the chat clears the in-memory results.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class TestTranscriptionMenuTest {
    private class FakeEngine(val requests: MutableList<TranscriptionRequest> = ArrayList()) : TranscriptionEngine {
        override val id = "sherpa-qwen3-test"
        override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) = Unit
        override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput {
            requests += request
            return TranscriptionOutput("test words", "en", 0.0, null)
        }
    }

    private class Rig(val test: TestScope) {
        val prefs = FakeSharedPreferences()
        val backend = FakeConversationBackend()
        val slot = TranscriptionModelSlot()
        val decoded = ArrayList<ByteArray>()
        val qwenRequests = ArrayList<TranscriptionRequest>()
        val coordinator = TestTranscription(
            prefs = prefs,
            seal = StorageSeal(),
            newSession = { engine -> TranscriptionSession(engine, prefs, StorageSeal(), TestTranscription.MODEL_KEY, slot, SlotOwner.Test) },
            qwenEngine = { FakeEngine(qwenRequests) },
            whisperTestEngine = { FakeEngine() },
            qwenInstalled = { true },
            whisperInstalled = { true },
            decode = { bytes -> decoded += bytes; FloatArray(16_000) },
            clean = { it.trim() },
            pinnedLanguage = { null },
            peakMemoryBytes = { 1L },
            clock = { 0L },
            scope = test,
            slot = slot,
        ).also { backend.testTranscription = it }
        val job = Job()
        val scope = CoroutineScope(UnconfinedTestDispatcher(test.testScheduler) + job)
        val vm = ConversationViewModel(peer = PEER, username = "ana", backend = backend, scope = scope)
        val note: ChatMessage = message(0, kind = ChatMessageKind.Voice).copy(hasFullMedia = true).also {
            backend.audioById[it.id] = byteArrayOf(1, 2, 3)
        }

        fun close() {
            vm.close()
            scope.cancel()
        }
    }

    @Test
    fun theActionRunsTheCoordinatorOnTheNotesAudioAndShowsItsResult() = runTest {
        val r = Rig(this)
        r.coordinator.select(TranscriptionModelId.Qwen3_0_6B)

        r.vm.handleMenu(MessageMenuAction.TranscribeWithTestModel, r.note)
        runCurrent()

        assertEquals(listOf(listOf<Byte>(1, 2, 3)), r.decoded.map { it.toList() })
        val state = r.coordinator.states.value[r.note.id.toString()]
        assertTrue("$state", state is TestTranscriptState.Done)
        assertEquals("test words", (state as TestTranscriptState.Done).result.text)
        // The result is memory-only: the backend saw nothing but the audio read.
        assertEquals(listOf("voiceAudio"), r.backend.log)
        r.close()
    }

    @Test
    fun theRunTellsTheModelTheHintTheBackendGivesForTheNotesChat() = runTest {
        val r = Rig(this)
        r.backend.languageHint = "de"
        r.coordinator.select(TranscriptionModelId.Qwen3_0_6B)

        r.vm.handleMenu(MessageMenuAction.TranscribeWithTestModel, r.note)
        runCurrent()

        assertEquals(listOf(r.note.peerUserId), r.backend.languageHintAsked)
        assertEquals(listOf("de"), r.qwenRequests.map { it.language })
        r.close()
    }

    @Test
    fun withNoTestModelChosenTheActionDoesNothing() = runTest {
        val r = Rig(this)

        r.vm.handleMenu(MessageMenuAction.TranscribeWithTestModel, r.note)
        runCurrent()

        assertTrue(r.coordinator.states.value.isEmpty())
        assertTrue("the audio is not even read", r.backend.log.isEmpty())
        r.close()
    }

    @Test
    fun withoutACoordinatorNothingIsOfferedOrRun() = runTest {
        val r = Rig(this)
        r.backend.testTranscription = null

        assertNull(r.vm.testModel)
        assertFalse(r.vm.rowActionLabels(r.note).contains(MessageMenuAction.TranscribeWithTestModel.title))
        r.vm.handleMenu(MessageMenuAction.TranscribeWithTestModel, r.note)
        runCurrent()

        assertTrue(r.backend.log.isEmpty())
        r.close()
    }

    @Test
    fun talkBackOffersTheActionOnlyWhileATestModelIsChosen() = runTest {
        val r = Rig(this)
        assertFalse(r.vm.rowActionLabels(r.note).contains("Transcribe with test model"))

        r.coordinator.select(TranscriptionModelId.Qwen3_1_7B)

        assertTrue(r.vm.rowActionLabels(r.note).contains("Transcribe with test model"))
        r.close()
    }

    @Test
    fun leavingTheChatClearsTheTestResults() = runTest {
        val r = Rig(this)
        r.coordinator.select(TranscriptionModelId.Qwen3_0_6B)
        r.vm.handleMenu(MessageMenuAction.TranscribeWithTestModel, r.note)
        runCurrent()
        assertNotNull(r.coordinator.states.value[r.note.id.toString()])

        r.vm.close()

        assertTrue(r.coordinator.states.value.isEmpty())
        r.scope.cancel()
    }
}
