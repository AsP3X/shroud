package de.corespace.shroud.ui.conversation.bubble

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import de.corespace.shroud.BuildConfig
import de.corespace.shroud.core.transcription.test.TestTranscriptState
import de.corespace.shroud.core.transcription.test.TestTranscription
import de.corespace.shroud.ui.components.Haptic
import de.corespace.shroud.ui.components.ShroudIcon
import de.corespace.shroud.ui.components.ShroudText
import de.corespace.shroud.ui.components.Toast
import de.corespace.shroud.ui.components.pressable
import de.corespace.shroud.ui.conversation.ConversationViewModel
import de.corespace.shroud.ui.theme.ShroudIcons
import de.corespace.shroud.ui.theme.ShroudTheme
import de.corespace.shroud.ui.theme.inter
import java.util.UUID

/**
 * What the test panel shows for one run: the [header] (`Test · <model name>`), the [body] (a status
 * line, the failure sentence or the transcript), a [detail] line and the [copyText]. Only a finished
 * run has a [detail] and [copyText].
 */
data class TestPanelLines(val header: String, val body: String, val detail: String?, val copyText: String?)

/**
 * The panel's text for [state]. [selectedModelName] names the model in the header while it loads,
 * decodes or failed; a finished run carries its own name. Pure.
 */
fun testPanelLines(state: TestTranscriptState, selectedModelName: String): TestPanelLines = when (state) {
    TestTranscriptState.LoadingModel -> TestPanelLines(header(selectedModelName), TestPanelCopy.LOADING, null, null)
    TestTranscriptState.Transcribing -> TestPanelLines(header(selectedModelName), TestPanelCopy.TRANSCRIBING, null, null)
    is TestTranscriptState.Failed -> TestPanelLines(header(selectedModelName), state.message, null, null)
    is TestTranscriptState.Done -> TestPanelLines(
        header = header(state.result.modelName),
        body = state.result.text,
        detail = state.result.summaryLine,
        copyText = state.result.text + "\n" + state.result.summaryLine,
    )
}

private fun header(modelName: String) = "${TestPanelCopy.HEADER} · $modelName"

/** The test panel's fixed copy. */
object TestPanelCopy {
    const val HEADER = "Test"
    const val LOADING = "Loading model…"
    const val TRANSCRIBING = "Transcribing…"
    const val COPY = "Copy"
    const val COPY_DESCRIPTION = "Copy test transcript"
    const val DISMISS_DESCRIPTION = "Dismiss test transcript"
}

/**
 * Debug builds only: the result of "Transcribe with test model" for [messageId], under the voice
 * bubble and below its normal transcript. Draws nothing in a release build, without a test
 * coordinator, or while this note has no run. The text is held in the coordinator's memory only;
 * nothing here stores, shares or annotates it. Not selectable, like the normal transcript.
 *
 * The close button calls [TestTranscription.cancel], which stops a run in progress and removes the panel.
 */
@Composable
internal fun TestTranscriptPanel(
    messageId: UUID,
    services: BubbleServices,
    modifier: Modifier = Modifier,
    sdkInt: Int = Build.VERSION.SDK_INT,
) {
    val test = services.testTranscription
    if (!BuildConfig.DEBUG || test == null) return
    val key = messageId.toString()
    val states = test.states.collectAsState()
    // Only this note's entry is read, so another note's run does not redraw this bubble.
    val state by remember(test, key) { derivedStateOf { states.value[key] } }
    val shown = state ?: return
    val selected by test.selectedModel.collectAsState()
    val lines = testPanelLines(shown, selected?.let(TestTranscription::modelName).orEmpty())
    val colors = ShroudTheme.colors
    val context = LocalContext.current
    val toaster = LocalBubbleToaster.current
    Column(
        modifier
            .padding(top = 4.dp)
            .clip(RoundedCornerShape(14.dp))
            .background(colors.bubbleIncoming)
            .padding(start = 12.dp, end = 4.dp, top = 2.dp, bottom = 6.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            ShroudText(lines.header, inter(12f, FontWeight.Medium), colors.textSecondary, Modifier.weight(1f))
            Box(
                Modifier
                    .size(TOUCH_TARGET)
                    .pressable(haptic = Haptic.Light, role = Role.Button, onClick = { test.cancel(key) })
                    .clearAndSetSemantics {
                        contentDescription = TestPanelCopy.DISMISS_DESCRIPTION
                        role = Role.Button
                    },
                contentAlignment = Alignment.Center,
            ) {
                ShroudIcon(ShroudIcons.X, colors.textSecondary, size = 12.dp)
            }
        }
        Column(Modifier.padding(end = 8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            ShroudText(lines.body, inter(15f, lineSpacing = 2f), colors.textPrimary)
            if (lines.detail != null) ShroudText(lines.detail, inter(12f), colors.textSecondary)
        }
        if (lines.copyText != null) {
            Box(
                Modifier
                    .align(Alignment.End)
                    .defaultMinSize(minWidth = TOUCH_TARGET, minHeight = TOUCH_TARGET)
                    .pressable(
                        haptic = Haptic.Light,
                        role = Role.Button,
                        onClick = {
                            copySensitive(context, lines.copyText)
                            // The conversation's own copy: a "Copied" toast where the system does not confirm.
                            if (!clipboardConfirmsCopy(sdkInt)) toaster(Toast.success(ConversationViewModel.COPIED))
                        },
                    )
                    .clearAndSetSemantics {
                        contentDescription = TestPanelCopy.COPY_DESCRIPTION
                        role = Role.Button
                    }
                    .padding(horizontal = 12.dp),
                contentAlignment = Alignment.Center,
            ) {
                ShroudText(TestPanelCopy.COPY, inter(15f, FontWeight.Medium), colors.accent)
            }
        }
    }
}

/** The smallest touch target the panel's buttons offer. */
private val TOUCH_TARGET = 48.dp

/**
 * Whether the system shows its own "copied" confirmation (Android 13+), so a toast would say it
 * twice. The same rule as `ConversationViewModel`'s copy (D8).
 */
internal fun clipboardConfirmsCopy(sdkInt: Int): Boolean = sdkInt >= Build.VERSION_CODES.TIRAMISU

/**
 * Puts [text] on the clipboard, marked sensitive so the system keeps it out of the clipboard preview
 * (the test text is a private voice note's words). No label: some keyboards' clipboard strips show it.
 */
private fun copySensitive(context: Context, text: String) {
    val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return
    val clip = ClipData.newPlainText("", text)
    // The flag exists from Android 13; earlier systems have no clipboard preview to hide it from.
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        clip.description.extras = PersistableBundle().apply { putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true) }
    }
    clipboard.setPrimaryClip(clip)
}
