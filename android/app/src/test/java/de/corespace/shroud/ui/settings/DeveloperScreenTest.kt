package de.corespace.shroud.ui.settings

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.test.core.app.ApplicationProvider
import de.corespace.shroud.ShroudApplication
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.ui.LocalAppContainer
import de.corespace.shroud.ui.components.ComposeHarness
import de.corespace.shroud.ui.components.OverlayHost
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * Settings › Developer on the real container (debug build, nothing downloaded): its rows and copy,
 * Off, and a Whisper row that is not on this phone staying unselectable. A Qwen row's download is
 * not tapped here: it would reach for the network.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DeveloperScreenTest {
    private val app = ApplicationProvider.getApplicationContext<ShroudApplication>()

    private fun host() = ComposeHarness {
        CompositionLocalProvider(LocalAppContainer provides app.container) { OverlayHost { DeveloperScreen(onBack = {}) } }
    }

    private fun ComposeHarness.texts(): List<String> =
        nodes().flatMap { it.config.getOrNull(SemanticsProperties.Text).orEmpty().map { text -> text.text } }

    private fun ComposeHarness.row(title: String): SemanticsNode =
        nodes().first { node -> node.config.getOrNull(SemanticsProperties.Text)?.any { it.text == title } == true && SemanticsActions.OnClick in node.config }

    @Test
    fun theScreenListsOffThenQwenThenWhisperWithTheirStates() {
        val ui = host()
        val texts = ui.texts()

        assertTrue(ui.describe(), "Test transcription model" in texts)
        val titles = listOf("Off", "Qwen3-ASR 0.6B", "Qwen3-ASR 1.7B", "Whisper Base", "Whisper Small")
        val at = titles.map { title -> texts.indexOf(title) }
        assertTrue("$titles in order: $at", at.all { it >= 0 } && at == at.sorted())
        assertTrue(texts.toString(), "0.99 GB · Download" in texts)
        assertTrue(texts.toString(), "2.4 GB · Download" in texts)
        assertTrue("Unofficial build. May not load on this phone." in texts)
        assertTrue(texts.toString(), "60 MB · Download in Settings › Transcription" in texts)
        assertTrue(texts.toString(), "Delete downloaded test models" in texts)
    }

    @Test
    fun offTurnsTheTestModelOffAndAnUndownloadedWhisperRowSelectsNothing() {
        val test = app.container.transcription.testTranscription!!
        test.select(null)
        val ui = host()

        ui.row("Whisper Small").config[SemanticsActions.OnClick].action?.invoke()
        ui.idle()
        assertNull("not downloaded here: stays unselectable", test.selectedModel.value)

        // A model that is selected first, so Off has something to turn off.
        test.select(TranscriptionModelId.Qwen3_0_6B)
        ui.idle()
        assertEquals(TranscriptionModelId.Qwen3_0_6B, test.selectedModel.value)

        ui.row("Off").config[SemanticsActions.OnClick].action!!.invoke()
        ui.idle()
        assertNull(test.selectedModel.value)
    }
}
