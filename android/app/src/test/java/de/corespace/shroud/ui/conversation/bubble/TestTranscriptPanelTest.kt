package de.corespace.shroud.ui.conversation.bubble

import android.app.Application
import android.content.ClipboardManager
import android.content.Context
import android.view.ViewGroup
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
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
import de.corespace.shroud.ui.components.ComposeHarness
import de.corespace.shroud.ui.components.Toast
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.util.UUID

/**
 * The voice bubble's test panel as TalkBack and a finger meet it: its text per state, a Copy that puts
 * the text and the summary line on the clipboard, a dismiss that cancels the note's run.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w412dp-h900dp-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class TestTranscriptPanelTest {
    private class Engine : TranscriptionEngine {
        override val id = "sherpa-qwen3-test"
        override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) = Unit
        override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest) = TranscriptionOutput("Kannst du mir bitte helfen?", "de", 0.0, null)
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
    private val hosts = ArrayList<ComposeHarness>()
    private val prefs = FakeSharedPreferences()
    private val slot = TranscriptionModelSlot()
    private val coordinator = TestTranscription(
        prefs = prefs,
        seal = StorageSeal(),
        newSession = { engine -> TranscriptionSession(engine, prefs, StorageSeal(), TestTranscription.MODEL_KEY, slot, SlotOwner.Test) },
        qwenEngine = { Engine() },
        whisperTestEngine = { Engine() },
        qwenInstalled = { true },
        whisperInstalled = { true },
        decode = { FloatArray(32_000) },
        clean = { it.trim() },
        pinnedLanguage = { null },
        peakMemoryBytes = { 1_500_000_000L },
        clock = System::nanoTime,
        scope = scope,
        slot = slot,
    )
    private val messageId = UUID.randomUUID()

    @After
    fun tearDown() {
        scope.cancel()
        hosts.forEach { host ->
            host.activity.findViewById<ViewGroup>(android.R.id.content).removeAllViews()
            host.idle()
        }
    }

    private val toasts = ArrayList<Toast>()

    private fun show(withCoordinator: Boolean = true, sdkInt: Int = 35): ComposeHarness {
        val services = object : BubbleServices by RenderBubbleServices(RuntimeEnvironment.getApplication(), scope) {
            override val testTranscription: TestTranscription? = if (withCoordinator) coordinator else null
        }
        return ComposeHarness {
            CompositionLocalProvider(LocalBubbleServices provides services, LocalBubbleToaster provides { toasts += it }) {
                TestTranscriptPanel(messageId, services, sdkInt = sdkInt)
            }
        }.also { hosts += it }
    }

    private fun ComposeHarness.texts(): List<String> =
        nodes().flatMap { it.config.getOrNull(SemanticsProperties.Text).orEmpty().map { text -> text.text } }

    private fun ComposeHarness.button(description: String): SemanticsNode = node(description)

    private fun SemanticsNode.click() = config[SemanticsActions.OnClick].action!!.invoke()

    private fun finish() {
        coordinator.select(TranscriptionModelId.Qwen3_0_6B)
        coordinator.run(messageId.toString(), ByteArray(4), null)
        assertTrue(coordinator.states.value[messageId.toString()] is TestTranscriptState.Done)
    }

    @Test
    fun aNoteWithoutARunDrawsNothing() {
        val host = show()
        host.idle()
        assertTrue(host.describe(), host.nodes().none { it.config.getOrNull(SemanticsProperties.Text) != null || it.config.getOrNull(SemanticsProperties.ContentDescription) != null })
    }

    @Test
    fun withoutACoordinatorNothingIsDrawnEvenWithAState() {
        finish()
        val host = show(withCoordinator = false)
        host.idle()
        assertTrue(host.describe(), host.nodes().none { it.config.getOrNull(SemanticsProperties.Text) != null || it.config.getOrNull(SemanticsProperties.ContentDescription) != null })
    }

    @Test
    fun aFinishedRunShowsHeaderTextAndSummary() {
        finish()
        val host = show()
        host.idle()

        val texts = host.texts()
        assertTrue(host.describe(), "Test · Qwen3-ASR 0.6B" in texts)
        assertTrue("Kannst du mir bitte helfen?" in texts)
        assertTrue(texts.toString(), texts.any { it.contains("s audio") && it.contains("RTF") })
        // The buttons speak through their descriptions, so TalkBack hears what they do.
        host.button("Copy test transcript")
        host.button("Dismiss test transcript")
    }

    @Test
    fun copyPutsTheTextAndTheSummaryOnTheClipboard() {
        finish()
        val host = show()
        host.idle()
        val summary = (coordinator.states.value[messageId.toString()] as TestTranscriptState.Done).result.summaryLine

        host.button("Copy test transcript").click()
        host.idle()

        val clipboard = RuntimeEnvironment.getApplication().getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val copied = clipboard.primaryClip!!.getItemAt(0).text.toString()
        assertEquals("Kannst du mir bitte helfen?\n$summary", copied)
    }

    @Test
    fun dismissCancelsTheNotesRunAndRemovesThePanel() {
        finish()
        val host = show()
        host.idle()

        host.button("Dismiss test transcript").click()
        host.idle()

        assertNull(coordinator.states.value[messageId.toString()])
        assertTrue(host.describe(), host.nodes().none { it.config.getOrNull(SemanticsProperties.Text) != null || it.config.getOrNull(SemanticsProperties.ContentDescription) != null })
    }

    @Test
    fun copyShowsACopiedToastWhereTheSystemDoesNotConfirm() {
        finish()
        val older = show(sdkInt = 32)
        older.idle()
        older.button("Copy test transcript").click()
        older.idle()
        assertEquals(listOf("Copied"), toasts.map { it.message })
    }

    @Test
    fun copyShowsNoToastWhereTheSystemConfirmsItself() {
        finish()
        val host = show(sdkInt = 33)
        host.idle()
        host.button("Copy test transcript").click()
        host.idle()
        assertTrue(toasts.isEmpty())
    }

    @Test
    fun dismissAndCopyAreButtonsWithAtLeast48dpTouchTargets() {
        finish()
        val host = show()
        host.idle()
        val density = RuntimeEnvironment.getApplication().resources.displayMetrics.density
        listOf("Copy test transcript", "Dismiss test transcript").forEach { description ->
            val node = host.button(description)
            assertEquals(description, Role.Button, node.config.getOrNull(SemanticsProperties.Role))
            assertTrue("$description ${node.size}", node.size.width >= 48 * density && node.size.height >= 48 * density)
        }
    }
}
