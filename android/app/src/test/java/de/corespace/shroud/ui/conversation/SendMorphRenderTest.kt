package de.corespace.shroud.ui.conversation

import android.app.Application
import android.text.format.DateFormat
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect as AndroidRect
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import de.corespace.shroud.core.messaging.ChatListFormatting
import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.net.wire.Icu4jTextUnitsRule
import de.corespace.shroud.ui.conversation.bubble.BubbleRenderFixtures
import de.corespace.shroud.ui.conversation.bubble.LocalBubbleServices
import de.corespace.shroud.ui.conversation.bubble.LocalChatRowWidth
import de.corespace.shroud.ui.conversation.bubble.MessageBubble
import de.corespace.shroud.ui.conversation.bubble.RenderBubbleServices
import de.corespace.shroud.ui.conversation.composer.ComposeController
import de.corespace.shroud.ui.conversation.composer.ComposerTestHost
import de.corespace.shroud.ui.conversation.composer.ConversationComposeHost
import de.corespace.shroud.ui.conversation.composer.FakeComposeServices
import de.corespace.shroud.ui.conversation.composer.StageComposeHost
import de.corespace.shroud.ui.theme.ShroudTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File
import java.time.ZoneId
import java.util.Locale
import java.util.UUID

/**
 * The send morph's flying copy, frame by frame (`docs/design/motion/send-morph-mock.html`), rendered
 * over the real composer and the real bubble it lands on: a frame sheet per layout under
 * `android/app/build/outputs/c11-screens/send-morph-*.png` (not committed), and the hand-off check —
 * the copy at progress 1 and the real bubble differ in no more than a sliver of edge anti-aliasing,
 * so the single-frame swap is invisible.
 *
 * Software rendering (no backdrop blur) at 2× on the 412 × 915 dp frame; the composer reports its
 * field to the morph exactly as in the app, the bubble sits where the thread's newest row rests.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w412dp-h915dp-port-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SendMorphRenderTest {
    @get:Rule
    val textUnits = Icu4jTextUnitsRule()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val hosts = ArrayList<ComposerTestHost>()

    @After
    fun tearDown() {
        scope.cancel()
        hosts.forEach { it.close() }
    }

    /** The screen's bottom: the composer (reporting its field to [morph]), the real bubble, the copy. */
    private class Stage(text: String, receipt: ReceiptStatus) {
        val morph = SendMorphState()
        val message: ChatMessage = BubbleRenderFixtures.message(text, mine = true, receipt = receipt)
        var bubbleBounds: Rect? = null
        var composerHeight by mutableStateOf(0.dp)
        var showsReal by mutableStateOf(false)
        var showsCopy by mutableStateOf(true)
        var layerOrigin = Offset.Zero
    }

    @Composable
    private fun StageContent(stage: Stage, controller: ComposeController) {
        val colors = ShroudTheme.colors
        val rowWidth = ChatRowWidth.of(412.dp)
        Box(Modifier.fillMaxSize().background(colors.backgroundChat)) {
            val services = remember { RenderBubbleServices(RuntimeEnvironment.getApplication(), scope) }
            CompositionLocalProvider(LocalChatRowWidth provides rowWidth, LocalBubbleServices provides services) {
                // The newest row: 16 dp in from the sides, 12 dp of content padding and the 3 dp row gap above the composer.
                Box(
                    Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth()
                        .padding(start = ChatRowWidth.ThreadInset, end = ChatRowWidth.ThreadInset, bottom = stage.composerHeight + ThreadListCopy.ContentPadding + ThreadListCopy.RowGap)
                        .graphicsLayer { alpha = if (stage.showsReal) 1f else 0f },
                ) {
                    MessageBubble(BubbleRenderFixtures.row(stage.message), BoundsContext { stage.bubbleBounds = it })
                }
            }
            ConversationComposeHost(
                controller = controller,
                onComposerHeightChanged = { stage.composerHeight = it },
                modifier = Modifier.align(Alignment.BottomCenter),
                morph = stage.morph,
            )
            Box(Modifier.matchParentSize().onGloballyPositioned { stage.layerOrigin = it.boundsInRoot().topLeft }) {
                val flight = stage.morph.flight
                if (flight != null && stage.showsCopy) SendMorphBubble(flight, origin = { stage.layerOrigin }, Modifier.matchParentSize())
            }
        }
    }

    /** A screen that only records the bubble's frame. */
    private class BoundsContext(private val onBounds: (Rect) -> Unit) : BubbleContext {
        override val myUserId: UUID = BubbleRenderFixtures.ME
        override fun allowsInnerTaps(messageId: UUID): Boolean = true
        override fun claimTap(messageId: UUID) = Unit
        override fun onTapMedia(message: ChatMessage) = Unit
        override fun onCancelDownload(message: ChatMessage) = Unit
        override fun onRetry(message: ChatMessage) = Unit
        override fun onTapQuote(messageId: UUID) = Unit
        override fun onOpenLink(url: String) = Unit
        override fun onToggleReaction(emoji: String, message: ChatMessage) = Unit
        override fun onToggleTodo(message: ChatMessage) = Unit
        override fun onTranscriptToggled(message: ChatMessage, expanded: Boolean) = Unit
        override fun reportBubbleBounds(messageId: UUID, boundsInRoot: Rect) = onBounds(boundsInRoot)
        override fun reportChipBounds(messageId: UUID, chipId: String, boundsInRoot: Rect) = Unit
        override fun accessibilityActions(message: ChatMessage): List<CustomAccessibilityAction> = emptyList()
    }

    private class Flight(val stage: Stage, val ui: ComposerTestHost, val flight: SendMorphFlight)

    /**
     * Types [text], sends it the way the composer does, and starts the flight bound to the real
     * bubble's frame, as `ConversationViewModel.reportBubbleBounds` would.
     */
    private fun fly(text: String, layout: SendMorphLayout, receipt: ReceiptStatus = ReceiptStatus.Sent): Flight {
        val services = FakeComposeServices(scope)
        val stageHost = StageComposeHost()
        val controller = ComposeController(FakeComposeServices.PEER, false, services, scope, stageHost, "Jane Cooper")
        val stage = Stage(text, receipt)
        // The bubble's own clock label, so the copy and the row agree on the time at hand-off.
        val app = RuntimeEnvironment.getApplication()
        stage.morph.timeLabel = { ChatListFormatting.clockTimeLabel(it, ZoneId.systemDefault(), Locale.getDefault(), DateFormat.is24HourFormat(app)) }
        val ui = ComposerTestHost { StageContent(stage, controller) }
        hosts += ui
        ui.insets(navigationDp = 24f, statusDp = 52f)
        controller.draft.setTextAndPlaceCursorAtEnd(text)
        ui.settle()
        val sent = controller.sendDraft()
        assertNotNull(sent)
        val flight = stage.morph.begin(sent!!.text, "09:21", receipt, layout)
        assertNotNull("the field reported its frame", flight)
        ui.settle()
        val bounds = stage.bubbleBounds
        assertNotNull("the bubble reported its frame", bounds)
        stage.morph.onBubbleBounds(stage.message.id, bounds!!, listOf(stage.message), isNotes = false)
        assertEquals(bounds, flight!!.to)
        return Flight(stage, ui, flight)
    }

    private fun Flight.at(progress: Float): Bitmap {
        runBlocking { flight.progress.snapTo(progress) }
        ui.settle()
        return ui.render("send-morph-frame")
    }

    private fun sheet(name: String, frames: List<Bitmap>, cropTopPx: Int) {
        val scale = 0.5f
        val width = frames.first().width
        val height = frames.first().height - cropTopPx
        val sheet = Bitmap.createBitmap((frames.size * width * scale).toInt(), (height * scale).toInt(), Bitmap.Config.ARGB_8888)
        val canvas = Canvas(sheet)
        val paint = Paint(Paint.FILTER_BITMAP_FLAG)
        frames.forEachIndexed { index, frame ->
            val src = AndroidRect(0, cropTopPx, width, frame.height)
            val x = (index * width * scale).toInt()
            val dst = AndroidRect(x, 0, x + (width * scale).toInt(), (height * scale).toInt())
            canvas.drawBitmap(frame, src, dst, paint)
        }
        val dir = File("build/outputs/c11-screens").apply { mkdirs() }
        File(dir, "$name.png").outputStream().use { sheet.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    private val progressSteps = listOf(0f, 0.12f, 0.3f, 0.5f, 0.65f, 0.8f, 1f)

    @Test
    fun wrappingFlightFrameSheet() {
        val flight = fly("Sounds good. 15:00 works for me, I'll bring the audit notes.", SendMorphLayout.Wrapping)
        val frames = progressSteps.map { flight.at(it) }
        sheet("send-morph-wrapping", frames, cropTopPx = frames.first().height - 700)
        assertHandOffIsInvisible(flight)
    }

    @Test
    fun compactFlightFrameSheet() {
        val flight = fly("Got it.", SendMorphLayout.Compact)
        val frames = progressSteps.map { flight.at(it) }
        sheet("send-morph-compact", frames, cropTopPx = frames.first().height - 700)
        assertHandOffIsInvisible(flight)
    }

    /**
     * The copy at progress 1 against the real bubble, pixel by pixel inside the bubble's frame: the
     * two may differ only along the rounded edges (the shape is clipped one way and drawn the other).
     */
    private fun assertHandOffIsInvisible(flight: Flight) {
        val copy = flight.at(1f)
        flight.stage.showsCopy = false
        flight.stage.showsReal = true
        flight.ui.settle()
        val real = flight.ui.render("send-morph-real")
        val bounds = flight.flight.to!!
        var differing = 0
        var total = 0
        for (y in bounds.top.toInt() until bounds.bottom.toInt()) {
            for (x in bounds.left.toInt() until bounds.right.toInt()) {
                total++
                if (!close(copy.getPixel(x, y), real.getPixel(x, y))) differing++
            }
        }
        val fraction = differing.toFloat() / total
        println("send morph hand-off: $differing of $total bubble pixels differ (${"%.2f".format(fraction * 100)} %)")
        assertTrue("copy and bubble differ in $differing of $total pixels", fraction < 0.02f)
    }

    /** Within 8 of 255 on every channel. */
    private fun close(a: Int, b: Int): Boolean {
        for (shift in intArrayOf(0, 8, 16, 24)) {
            if (kotlin.math.abs(((a shr shift) and 0xFF) - ((b shr shift) and 0xFF)) > 8) return false
        }
        return true
    }
}
