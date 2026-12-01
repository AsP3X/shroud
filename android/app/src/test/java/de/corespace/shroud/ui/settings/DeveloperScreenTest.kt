package de.corespace.shroud.ui.settings

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.test.core.app.ApplicationProvider
import de.corespace.shroud.ShroudApplication
import de.corespace.shroud.core.transcription.TestLanguageHint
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
import java.util.Locale
import java.util.UUID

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
        assertTrue(texts.toString(), "60 MB · Not on this phone. Whisper models are no longer downloaded." in texts)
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

    @Test
    fun theLanguageSwitchIsOnByDefaultAndOffMeansNoHint() {
        val module = app.container.transcription
        val test = module.testTranscription!!
        val chat = UUID.randomUUID()
        val ui = host()
        val toggle = ui.nodes().first { it.config.getOrNull(SemanticsProperties.ContentDescription)?.contains("Tell the model the language") == true }
        assertEquals("On", toggle.config.getOrNull(SemanticsProperties.StateDescription))
        assertTrue(test.languageHintEnabled.value)

        toggle.config[SemanticsActions.OnClick].action!!.invoke()
        ui.idle()
        assertEquals(false, test.languageHintEnabled.value)
        assertNull("off: the model detects", module.testLanguageHint(chat))

        // Back on through the row, and settled, so no change is left pending for a later test's compositions.
        toggle.config[SemanticsActions.OnClick].action!!.invoke()
        ui.idle()
        assertTrue(test.languageHintEnabled.value)
        assertEquals(
            "on: the phone's language, with no pin and no chat history",
            TestLanguageHint.pick(pinned = null, chatHistory = emptyMap(), deviceLanguages = listOf(Locale.getDefault().language)),
            module.testLanguageHint(chat),
        )
    }
}
