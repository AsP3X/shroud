package de.corespace.shroud.ui.conversation

import android.text.format.DateFormat
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.vector.rememberVectorPainter
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasurePolicy
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.LineBreak
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import de.corespace.shroud.core.messaging.ChatListFormatting
import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.model.presentedKind
import de.corespace.shroud.core.net.wire.WireText
import de.corespace.shroud.ui.conversation.bubble.BubbleMetaRow
import de.corespace.shroud.ui.conversation.bubble.LocalChatRowWidth
import de.corespace.shroud.ui.conversation.bubble.MessageBubbleMetrics
import de.corespace.shroud.ui.conversation.bubble.PlainBubbleMath
import de.corespace.shroud.ui.conversation.composer.ComposerMetrics
import de.corespace.shroud.ui.conversation.composer.SentDraft
import de.corespace.shroud.ui.theme.Motion
import de.corespace.shroud.ui.theme.ShroudColors
import de.corespace.shroud.ui.theme.ShroudIcons
import de.corespace.shroud.ui.theme.ShroudTheme
import de.corespace.shroud.ui.theme.inter
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.time.Instant
import java.time.ZoneId
import java.util.UUID
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sin

// Human: Sending does not make the text vanish from the field and pop up in the thread. The field
// capsule itself (a copy of it, carrying the draft) lifts off and travels to the slot the new bubble
// takes, and on the way its frame, corners, glass and text colour turn into the bubble's. The real
// row is laid out hidden underneath, reports where it sits, and takes over in one frame once the
// copy has settled on it. Tuned in `docs/design/motion/send-morph-mock.html`; the iOS
// implementation (`SendMorph.swift`, `ConversationView.swift` "Send morph") is the reference.
// Agent: [SendMorphState] (owned by `ConversationViewModel`) holds the flight; the composer reports
// the field's frame and the send ([SentDraft]); [rememberSendMorphStarter] begins the flight;
// `ConversationViewModel.reportBubbleBounds` aims it at the real bubble; [SendMorphLayer] (in the
// conversation's root) draws the copy and drives the spring; `ThreadList` hides the target row and
// gives it no entrance. Plain text only: replies, link previews, media and Reduce Motion keep the
// ordinary bubble entrance.

/** Which of the plain text bubble's two layouts the flight ends in (`PlainCore`, `TextBubble.kt`). */
enum class SendMorphLayout {
    /** `Hi          12:30 ✓✓` on one row. */
    Compact,

    /** Multi-line body; time and ticks on the last line. */
    Wrapping,
}

/**
 * The choreography as pure functions of the spring's progress (0 = still the field, 1 = the
 * bubble), so the pieces are unit-tested and the numbers read against the design mock
 * (`docs/design/motion/send-morph-mock.html`, Spec panel) and iOS `SendMorphTiming`.
 */
object SendMorphTiming {
    /** How far (dp) the copy bows above the straight path, so it reads as thrown rather than slid. */
    const val LIFT_DP = 10f

    /** Glass turns into the accent fill, and the text to white, through this window. */
    val COLOUR_WINDOW: ClosedFloatingPointRange<Float> = 0.18f..0.48f

    /** Time and ticks fade in and rise into place through this window. */
    val META_WINDOW: ClosedFloatingPointRange<Float> = 0.55f..0.80f

    /** The field's smiley is gone by the end of this window. */
    val SMILEY_WINDOW: ClosedFloatingPointRange<Float> = 0f..0.18f

    /** The emptied field's "Message" and smiley come back only once the copy has left (the mock's `placeholderIn`). */
    val PLACEHOLDER_WINDOW: ClosedFloatingPointRange<Float> = 0.25f..0.55f

    /** Time and ticks rise this far (dp) as they fade in. */
    const val META_RISE_DP = 4f

    /** No row claimed the flight within this (the send was refused before the optimistic row): the copy fades out where it is. */
    const val CLAIM_TIMEOUT_MS = 600L

    // The field's geometry (`MessageField`, `ChatComposer.kt`), which the copy starts from.
    const val FIELD_FONT_SIZE = 15f
    val fieldHorizontalPad: Dp = 14.dp
    val fieldVerticalPad: Dp = 8.dp
    val fieldSmileySize: Dp = 20.dp

    /** The smiley and its gap, which the field's text wraps short of. */
    val fieldSmileyRoom: Dp = fieldSmileySize + 8.dp
    val fieldMinHeight: Dp = ComposerMetrics.controlSize

    fun clamp01(value: Float): Float = value.coerceIn(0f, 1f)

    fun lerp(a: Float, b: Float, t: Float): Float = a + (b - a) * t

    /** 0 before [window], 1 after it, smoothstep in between. */
    fun eased(progress: Float, window: ClosedFloatingPointRange<Float>): Float {
        val span = max(window.endInclusive - window.start, 0.0001f)
        val t = clamp01((progress - window.start) / span)
        return t * t * (3 - 2 * t)
    }

    /** 0 = the field's glass, 1 = the bubble's fill and white text. */
    fun colour(progress: Float): Float = eased(progress, COLOUR_WINDOW)

    /** 0 = no time or ticks yet, 1 = in place. */
    fun meta(progress: Float): Float = eased(progress, META_WINDOW)

    /** 1 = the field's smiley as it was, 0 = gone. */
    fun smiley(progress: Float): Float = 1 - eased(progress, SMILEY_WINDOW)

    /** Alpha of the real field's placeholder and smiley: 0 under the copy, 1 once it has left. */
    fun placeholder(progress: Float): Float = eased(progress, PLACEHOLDER_WINDOW)

    /** Vertical offset (dp) of the copy above the straight path (negative = up), zero at both ends. */
    fun lift(progress: Float): Float = -LIFT_DP * sin(PI * clamp01(progress)).toFloat()

    /** Corner radii (dp) of the copy; the tail is the bottom corner on the speaker's side. */
    data class Corners(val body: Float, val tail: Float)

    /** From the field's capsule to the outgoing bubble's body radius with its small tail corner. */
    fun corners(progress: Float): Corners {
        val t = clamp01(progress)
        val field = ComposerMetrics.fieldRadius.value
        return Corners(
            body = lerp(field, MessageBubbleMetrics.CORNER_RADIUS, t),
            tail = lerp(field, MessageBubbleMetrics.TAIL_RADIUS, t),
        )
    }

    /**
     * The copy's frame between the two slots with its **right edge anchored**: the capsule gathers
     * itself toward the trailing side (the mock's `right = lerp(from.right, to.right)`), so the
     * frame narrows from the left while the right edge glides. [to] may move while in flight (the
     * thread scrolling the new row up); the frame follows it without a jump because each change is
     * small.
     */
    fun frame(from: Rect, to: Rect, progress: Float): Rect {
        val t = clamp01(progress)
        val width = lerp(from.width, to.width, t)
        val height = lerp(from.height, to.height, t)
        val right = lerp(from.right, to.right, t)
        val top = lerp(from.top, to.top, t)
        return Rect(right - width, top, right, top + height)
    }

    /**
     * Mirrors `PlainCore`'s choice (`TextBubble.kt`): an explicit line break wraps; otherwise the
     * compact row is used when leading pad + body + spacing + meta + trailing pad fit in the bubble
     * budget. All in one unit (px).
     *
     * Human: The bubble decides this in its own measure pass, which cannot be asked ahead of time,
     * so the same sum is computed here from the body measured in the bubble's font. A fit decided
     * within a pixel either way could still differ; the two layouts are then one pixel apart at
     * hand-off.
     */
    fun layout(multiline: Boolean, bodyWidth: Int, metaWidth: Int, maxBubbleWidth: Int, leading: Int, spacing: Int, trailing: Int): SendMorphLayout {
        if (multiline) return SendMorphLayout.Wrapping
        val compact = PlainBubbleMath.compactWidth(bodyWidth, metaWidth, leading, spacing, trailing)
        return if (compact <= maxBubbleWidth) SendMorphLayout.Compact else SendMorphLayout.Wrapping
    }

    /**
     * How far (px) the thread still scrolls before its newest row rests at the bottom, from the
     * bottom spacer's offset in the reversed list (negative while scrolled away; `ThreadScrollState.
     * animateToBottom`). Null — the spacer is not laid out — counts as nothing left: the row's
     * reported frame is then taken as it is.
     */
    fun remainingScroll(bottomSpacerOffset: Int?): Float = if (bottomSpacerOffset == null) 0f else max(0f, -bottomSpacerOffset.toFloat())

    /**
     * The copy's body text style at [progress]: the field's 15 sp with the font's own line height at
     * 0, the bubble's `wrappingBodyStyle` (16 sp, +2.5 line spacing, trimmed) at 1. At 1 it equals the
     * style `PlainCore` lays out with (colour aside), so the copy's text layout is the real bubble's.
     */
    fun bodyStyle(progress: Float): TextStyle {
        val t = clamp01(progress)
        return inter(lerp(FIELD_FONT_SIZE, MessageBubbleMetrics.BODY_FONT_SIZE, t), lineSpacing = lerp(0f, MessageBubbleMetrics.BODY_LINE_SPACING, t))
            .copy(lineHeightStyle = LineHeightStyle(LineHeightStyle.Alignment.Center, LineHeightStyle.Trim.Both), lineBreak = LineBreak.Simple)
    }
}

/**
 * One sent draft on its way from the field to the bubble it becomes.
 *
 * Agent: created by [SendMorphState.begin] with the field's frame; `messageId`, `time`, `receipt`
 * and `to` follow the optimistic row once it exists ([SendMorphState.onBubbleBounds]); `progress`
 * and `alpha` are driven by [SendMorphLayer]. Snapshot state, so the layer and the thread's rows
 * redraw together.
 */
@Stable
class SendMorphFlight internal constructor(
    val id: Long,
    /** The draft as sent (trimmed); the row is bound to it by content. */
    val text: String,
    /** The field capsule's frame in the root at the moment of sending. */
    val from: Rect,
    /** Compact or wrapping, decided up front the way `PlainCore` decides it. */
    val layout: SendMorphLayout,
    time: String,
    receipt: ReceiptStatus,
) {
    /** Time label the bubble will show; refreshed from the message once it exists. */
    var time: String by mutableStateOf(time)
        internal set

    /** Ticks the bubble shows; follows the message (sending → sent) so the two agree at hand-off. */
    var receipt: ReceiptStatus by mutableStateOf(receipt)
        internal set

    /** The optimistic message this flight becomes, once the thread shows it. */
    var messageId: UUID? by mutableStateOf(null)
        internal set

    /** Frame of the real bubble in the root, where it comes to rest, once laid out. */
    var to: Rect? by mutableStateOf(null)
        internal set

    /** 0 = the field, 1 = the bubble; on [Motion.sendMorph]. */
    val progress = Animatable(0f)

    /** Whole-copy opacity: 1, or fading out when no row ever claimed the flight. */
    val alpha = Animatable(1f)

    val display: String = MessageBubbleMetrics.normalizedForDisplay(text)
}

/**
 * The send morph's state for one conversation (iOS `ConversationView.sendMorph` and its
 * `beginSendMorph` / `adoptSendMorphMessage` / `landSendMorph`).
 *
 * Human: The server's reply re-keys the optimistic row to the server's id, and on a fast network that
 * lands mid-flight. The old row goes and a new one comes in under a new id, so the flight follows the
 * message by content, not by id: the newest own plain text with the sent draft's words is the target,
 * whatever id it carries right now ([targetId]). The copy aims at where the row comes to rest, not
 * where it is: the thread may still be scrolling it up ([remainingScroll]).
 *
 * Agent: main thread. WRITES [flight]; READS the thread's messages as the screen passes them. The
 * screen installs [remainingScroll] and [timeLabel]; the composer calls [fieldPositioned] and reads
 * [placeholderAlpha] / [isActive].
 */
@Stable
class SendMorphState {
    var flight: SendMorphFlight? by mutableStateOf(null)
        private set

    /** The field capsule's last frame in the root (plain: read once, at send). */
    var fieldBounds: Rect = Rect.Zero
        private set

    /** How far (px) the thread still scrolls before the newest row rests; installed by the screen. */
    var remainingScroll: () -> Float = { 0f }

    /** The bubble's clock label for a message time; installed by the screen. */
    var timeLabel: (Instant) -> String = { "" }

    private var nextId = 0L

    val isActive: Boolean get() = flight != null

    /** The composer's field laid out: remembered as where the next flight lifts off from. */
    fun fieldPositioned(boundsInRoot: Rect) {
        fieldBounds = boundsInRoot
    }

    /** Alpha of the real field's placeholder and smiley: hidden under the copy, back once it has left. */
    fun placeholderAlpha(): Float {
        val flight = flight ?: return 1f
        return SendMorphTiming.placeholder(flight.progress.value)
    }

    /**
     * Starts a flight from the field as it was just typed in. Null when the field was never measured
     * (nothing to lift off from) or a flight is already up.
     */
    fun begin(text: String, time: String, receipt: ReceiptStatus, layout: SendMorphLayout): SendMorphFlight? {
        if (fieldBounds.isEmpty || flight != null) return null
        val started = SendMorphFlight(++nextId, text, fieldBounds, layout, time, receipt)
        flight = started
        return started
    }

    /**
     * The row the flying draft becomes: the id adopted once it appeared, or the newest message when it
     * is our own plain text just sent (iOS `morphingMessageID`). Decided from the thread so that row
     * never shows its usual entrance for a frame before the flight could bind to it.
     */
    fun targetId(messages: List<ChatMessage>): UUID? {
        val flight = flight ?: return null
        flight.messageId?.let { id -> if (messages.any { it.id == id }) return id }
        val last = messages.lastOrNull() ?: return null
        val plain = last.isMine && !last.deleted && last.presentedKind == ChatMessageKind.Text &&
            last.replyTo == null && last.linkPreview == null
        return if (plain && last.text == flight.text) last.id else null
    }

    /**
     * A bubble reported where it sits (`BubbleContext.reportBubbleBounds`). For the flight's row: bind
     * to it — with the time and receipt it draws, so the copy and the row agree at hand-off — and aim
     * at where it comes to rest. A changed target re-aims without a jump: the copy's frame is
     * interpolated toward the live target.
     */
    fun onBubbleBounds(messageId: UUID, boundsInRoot: Rect, messages: List<ChatMessage>, isNotes: Boolean) {
        val flight = flight ?: return
        val target = targetId(messages) ?: return
        if (messageId != target) return
        if (flight.messageId != target) {
            flight.messageId = target
            messages.firstOrNull { it.id == target }?.let { message ->
                flight.time = timeLabel(message.createdAt)
                // Saved Messages draws its own text bubbles as sent (`TextMessageBubble`).
                flight.receipt = if (isNotes) ReceiptStatus.Sent else message.receipt
            }
        }
        val aimed = boundsInRoot.translate(0f, -remainingScroll())
        if (flight.to != aimed) flight.to = aimed
    }

    /** The flight is over: the copy goes and the row shows, in the same frame. */
    fun finish(id: Long) {
        if (flight?.id == id) flight = null
    }
}

/**
 * Begins the flight for a plain text send ([SentDraft]), measuring up front which bubble layout it
 * ends in (iOS `beginSendMorph`). A reply, a link preview or Reduce Motion keep the ordinary bubble
 * entrance: the copy is the plain text bubble, nothing else.
 *
 * Agent: READS `LocalChatRowWidth` (the bubble budget), the clock settings; WRITES
 * [SendMorphState.timeLabel] and, through [SendMorphState.begin], the flight.
 */
@Composable
internal fun rememberSendMorphStarter(vm: ConversationViewModel): (SentDraft) -> Unit {
    val state = vm.sendMorph
    val isNotes = vm.isNotes
    val reduceMotion = ShroudTheme.reduceMotion
    val rowWidth = LocalChatRowWidth.current
    val density = LocalDensity.current
    val measurer = rememberTextMeasurer()
    val context = LocalContext.current
    val is24 = DateFormat.is24HourFormat(context)
    val locale = LocalConfiguration.current.locales[0]
    val timeLabel: (Instant) -> String = remember(is24, locale) {
        { instant -> ChatListFormatting.clockTimeLabel(instant, ZoneId.systemDefault(), locale, is24) }
    }
    state.timeLabel = timeLabel
    return remember(state, isNotes, reduceMotion, rowWidth, density, measurer, timeLabel) {
        { sent ->
            if (!reduceMotion && sent.isPlain) {
                val text = WireText.trimWhitespacesAndNewlines(sent.text)
                if (text.isNotEmpty()) {
                    val time = timeLabel(Instant.now())
                    val maxBubble = with(density) { Dp(MessageBubbleMetrics.maxBubbleWidth(rowWidth.value)).roundToPx() }
                    val layout = SendMorphMeasure.layout(measurer, density, MessageBubbleMetrics.normalizedForDisplay(text), time, maxBubble)
                    state.begin(text, time, if (isNotes) ReceiptStatus.Sent else ReceiptStatus.Sending, layout)
                }
            }
        }
    }
}

/** The measurements behind [SendMorphTiming.layout], in the bubble's fonts. */
internal object SendMorphMeasure {
    /** Compact or wrapping for [display] beside [time] in a bubble at most [maxBubbleWidth] px wide. */
    fun layout(measurer: TextMeasurer, density: Density, display: String, time: String, maxBubbleWidth: Int): SendMorphLayout = with(density) {
        if (MessageBubbleMetrics.isMultiline(display)) return SendMorphLayout.Wrapping
        val body = ceil(measurer.measure(AnnotatedString(display), SendMorphTiming.bodyStyle(1f), softWrap = false, density = density).multiParagraph.maxIntrinsicWidth).toInt()
        SendMorphTiming.layout(
            multiline = false,
            bodyWidth = body,
            metaWidth = metaWidth(measurer, density, time),
            maxBubbleWidth = maxBubbleWidth,
            leading = MessageBubbleMetrics.textLeadingPad.roundToPx(),
            spacing = MessageBubbleMetrics.compactMetaSpacing.roundToPx(),
            trailing = MessageBubbleMetrics.metaTrailingPad.roundToPx(),
        )
    }

    /** The width (px) `BubbleMetaRow` takes: the time's text, the 3 dp gap, the 14 dp tick block. */
    fun metaWidth(measurer: TextMeasurer, density: Density, time: String): Int = with(density) {
        val timeWidth = measurer.measure(AnnotatedString(time), MessageBubbleMetrics.metaStyle, softWrap = false, density = density).size.width
        timeWidth + MessageBubbleMetrics.metaSpacing.roundToPx() + MessageBubbleMetrics.tickWidth.roundToPx()
    }
}

/**
 * Draws the flying copy above the thread and the composer, and drives it: the spring once the row
 * is aimed at, the hand-off when it has settled, the fade-out when no row ever claims it. Never
 * takes touches, says nothing to TalkBack.
 *
 * Human: The hand-off is a single frame — the copy goes and the row shows in the same composition.
 * A cross-fade would leave two half-transparent layers over the thread for a few frames, which
 * dips and reads as a blink.
 * Agent: CALLS [SendMorphFlight.progress] `animateTo(1, Motion.sendMorph)` when `to` is set, then
 * waits for the spring and [Motion.SEND_MORPH_MS], whichever is later, and [SendMorphState.finish].
 */
@Composable
internal fun SendMorphLayer(state: SendMorphState, modifier: Modifier = Modifier) {
    var origin by remember { mutableStateOf(Offset.Zero) }
    Box(modifier.onGloballyPositioned { origin = it.positionInRoot() }.clearAndSetSemantics { }) {
        val flight = state.flight
        if (flight != null) {
            key(flight.id) {
                LaunchedEffect(Unit) {
                    delay(SendMorphTiming.CLAIM_TIMEOUT_MS)
                    if (flight.to == null) {
                        flight.alpha.animateTo(0f, Motion.fade())
                        state.finish(flight.id)
                    }
                }
                val aimed = flight.to != null
                LaunchedEffect(aimed) {
                    if (!aimed) return@LaunchedEffect
                    coroutineScope {
                        launch { flight.progress.animateTo(1f, Motion.sendMorph()) }
                        delay(Motion.SEND_MORPH_MS)
                    }
                    state.finish(flight.id)
                }
                SendMorphBubble(flight, origin = { origin }, modifier = Modifier.fillMaxSize())
            }
        }
    }
}

/**
 * The copy itself: the field's text at progress 0, the outgoing bubble at progress 1, and one
 * continuous reflow in between — frame, corners, padding, font, colour, the smiley's room and the
 * meta's room all follow the same progress, so there is a single actor the whole way.
 *
 * Human: At 1 the layout repeats `PlainCore`'s compact or wrapping bubble to the pixel: the same
 * rounded paddings, spacing, line spacing, meta font and placement, so the hand-off to the real row
 * is invisible.
 * Agent: fills its parent (the layer) and places the copy inside at [SendMorphTiming.frame]; reads
 * the flight's `progress` in measure and draw only (no recomposition per frame). Two meta children:
 * the whole row (placed in the wrapping layout) and a copy clipped to the meta's grown width (the
 * compact layout, where the time grows into its room beside the text).
 */
@Composable
internal fun SendMorphBubble(flight: SendMorphFlight, origin: () -> Offset, modifier: Modifier = Modifier) {
    val colors = ShroudTheme.colors
    val measurer = rememberTextMeasurer()
    val smiley = rememberVectorPainter(ShroudIcons.Smile)
    val body = remember(flight.display) { AnnotatedString(flight.display) }
    val draw = remember(flight) { SendMorphDrawState() }
    val policy = remember(flight, measurer, body, draw) { SendMorphPolicy(flight, origin, measurer, body, draw) }
    val metaColor = Color.White.copy(alpha = 0.65f)
    val readColor = Color.White.copy(alpha = 0.95f)
    val path = remember { Path() }
    Layout(
        content = {
            BubbleMetaRow(flight.time, flight.receipt, metaColor, readColor)
            Box(
                Modifier
                    .clipToBounds()
                    .layout { measurable, constraints ->
                        val placeable = measurable.measure(constraints)
                        val shown = ceil(placeable.width * SendMorphTiming.meta(flight.progress.value)).toInt()
                        layout(shown, placeable.height) { placeable.place(0, 0) }
                    },
            ) {
                BubbleMetaRow(flight.time, flight.receipt, metaColor, readColor)
            }
        },
        modifier = modifier
            .graphicsLayer { alpha = flight.alpha.value }
            .drawBehind { draw.draw(this, colors, path, smiley) },
        measurePolicy = policy,
    )
}

/**
 * What the copy's measure pass decided, read by its draw pass.
 *
 * Agent: plain fields, plus [revision]: snapshot state the measure pass bumps and the draw pass
 * reads, so each new frame of the spring invalidates the drawing (a draw lambda is only re-run for
 * state it read; the fields alone would leave the glass and text where the first frame put them).
 */
private class SendMorphDrawState {
    var revision: Int by mutableStateOf(0)
    var frame: Rect = Rect.Zero
    var lift: Float = 0f
    var corners: SendMorphTiming.Corners = SendMorphTiming.Corners(0f, 0f)
    var ltr: Boolean = true
    var colour: Float = 0f
    var smiley: Float = 1f
    var text: TextLayoutResult? = null
    var textOrigin: Offset = Offset.Zero
    var density: Float = 1f

    /**
     * Glass (accent-tinted, as while focused) giving way to the bubble's fill, the rim fading with
     * it, the text, and the field's smiley where the field keeps it: trailing, vertically centred.
     * No backdrop blur on the copy: the real field under it keeps its own for the first frames.
     */
    fun draw(scope: androidx.compose.ui.graphics.drawscope.DrawScope, colors: ShroudColors, path: Path, smileyPainter: androidx.compose.ui.graphics.painter.Painter) {
        // Read first: this is the dependency that redraws the copy on every measured frame.
        if (revision < 0) return
        val layout = text ?: return
        if (frame.isEmpty) return
        scope.drawCopy(layout, colors, path, smileyPainter)
    }

    private fun androidx.compose.ui.graphics.drawscope.DrawScope.drawCopy(layout: TextLayoutResult, colors: ShroudColors, path: Path, smileyPainter: androidx.compose.ui.graphics.painter.Painter) {
        val body = CornerRadius(corners.body * density)
        val tail = CornerRadius(corners.tail * density)
        val round = RoundRect(
            left = 0f,
            top = 0f,
            right = frame.width,
            bottom = frame.height,
            topLeftCornerRadius = body,
            topRightCornerRadius = body,
            bottomRightCornerRadius = if (ltr) tail else body,
            bottomLeftCornerRadius = if (ltr) body else tail,
        )
        path.reset()
        path.addRoundRect(round)
        val glass = 1f - colour
        translate(frame.left, frame.top + lift) {
            clipPath(path) {
                if (glass > 0f) {
                    drawPath(path, colors.glass, alpha = glass)
                    drawPath(path, colors.accent.copy(alpha = 0.12f), alpha = glass)
                }
                if (colour > 0f) drawPath(path, colors.bubbleOutgoing, alpha = colour)
                // The field's text colour turning white with the fill (iOS `textPrimary.mix(with: .white, by: colour)`).
                drawText(layout, color = lerp(colors.textPrimary, Color.White, colour), topLeft = textOrigin)
                if (smiley > 0f) {
                    val size = SendMorphTiming.fieldSmileySize.toPx()
                    val x = frame.width - SendMorphTiming.fieldHorizontalPad.toPx() - size
                    val y = (frame.height - size) / 2f
                    translate(x, y) {
                        scale(0.6f + 0.4f * smiley, pivot = Offset(size / 2f, size / 2f)) {
                            with(smileyPainter) { draw(Size(size, size), alpha = smiley, colorFilter = ColorFilter.tint(colors.accent)) }
                        }
                    }
                }
                // The field's 1 dp rim, inside the shape as `glassSurface`'s border draws it.
                if (glass > 0f) drawPath(path, colors.glassBarStroke, alpha = glass, style = Stroke(1.dp.toPx()))
            }
        }
    }
}

/**
 * Lays the copy out at its frame for the current progress and places the meta row (see
 * [SendMorphBubble]). Children: 0 = the whole meta row, 1 = the row clipped to its grown width.
 */
private class SendMorphPolicy(
    private val flight: SendMorphFlight,
    private val origin: () -> Offset,
    private val measurer: TextMeasurer,
    private val body: AnnotatedString,
    private val draw: SendMorphDrawState,
) : MeasurePolicy {
    override fun MeasureScope.measure(measurables: List<Measurable>, constraints: Constraints): MeasureResult {
        val p = SendMorphTiming.clamp01(flight.progress.value)
        val shift = origin()
        val from = flight.from.translate(-shift)
        val to = flight.to?.translate(-shift) ?: from
        val frame = SendMorphTiming.frame(from, to, p)
        val lift = SendMorphTiming.lift(p).dp.toPx()
        val colour = SendMorphTiming.colour(p)
        val metaP = SendMorphTiming.meta(p)
        val smileyP = SendMorphTiming.smiley(p)
        val compact = flight.layout == SendMorphLayout.Compact
        val ltr = layoutDirection == LayoutDirection.Ltr

        // Paddings run between the field's and the bubble's rounded values, so the end is exact.
        val fieldPad = SendMorphTiming.fieldHorizontalPad.roundToPx().toFloat()
        val padStart = SendMorphTiming.lerp(fieldPad, MessageBubbleMetrics.textLeadingPad.roundToPx().toFloat(), p)
        val bubbleEnd = (if (compact) MessageBubbleMetrics.metaTrailingPad else MessageBubbleMetrics.textTrailingPad).roundToPx().toFloat()
        val padEnd = SendMorphTiming.lerp(fieldPad, bubbleEnd, p)
        // The field's text stops short of its smiley; that room goes as the smiley does.
        val smileyRoom = SendMorphTiming.fieldSmileyRoom.toPx() * smileyP
        val textMax = if (compact) Constraints.Infinity else max(0f, frame.width - padStart - padEnd - smileyRoom).toInt()
        val layout = measurer.measure(body, SendMorphTiming.bodyStyle(p), softWrap = !compact, constraints = Constraints(maxWidth = textMax), density = this)

        val whole = measurables[0].measure(Constraints())
        val clipped = measurables[1].measure(Constraints())
        val textHeight = layout.size.height
        // The field centres its text in the capsule (one line) or pads it by 8 (more); both are the
        // middle of the capsule's height, which the frame is at progress 0.
        val centred = (frame.height - textHeight) / 2f
        val textTop: Float
        val metaX: Float
        val metaY: Float
        val meta: androidx.compose.ui.layout.Placeable
        if (compact) {
            val textWidth = ceil(layout.multiParagraph.maxIntrinsicWidth).toInt()
            val rows = PlainBubbleMath.compactRows(textHeight, layout.firstBaseline, whole.height, 1.dp.toPx())
            val vertical = MessageBubbleMetrics.compactVerticalPad.roundToPx()
            textTop = SendMorphTiming.lerp(centred, (vertical + rows.textTop).toFloat(), p)
            metaX = padStart + textWidth + SendMorphTiming.lerp(0f, MessageBubbleMetrics.compactMetaSpacing.roundToPx().toFloat(), metaP)
            metaY = textTop - rows.textTop + rows.metaTop
            meta = clipped
        } else {
            textTop = SendMorphTiming.lerp(centred, MessageBubbleMetrics.textTopPad.roundToPx().toFloat(), p)
            metaX = frame.width - MessageBubbleMetrics.metaTrailingPad.roundToPx() - whole.width
            metaY = frame.height - MessageBubbleMetrics.wrapMetaBottomPad.roundToPx() - whole.height
            meta = whole
        }
        val rise = SendMorphTiming.META_RISE_DP.dp.toPx() * (1f - metaP)
        val textX = if (ltr) padStart else frame.width - padStart - layout.size.width

        draw.frame = frame
        draw.lift = lift
        draw.corners = SendMorphTiming.corners(p)
        draw.ltr = ltr
        draw.colour = colour
        draw.smiley = smileyP
        draw.text = layout
        draw.textOrigin = Offset(textX, textTop)
        draw.density = density
        draw.revision++

        val x = (frame.left + if (ltr) metaX else frame.width - metaX - meta.width).roundToInt()
        val y = (frame.top + lift + metaY + rise).roundToInt()
        return layout(constraints.maxWidth, constraints.maxHeight) {
            meta.placeWithLayer(x, y) { alpha = metaP }
        }
    }
}
