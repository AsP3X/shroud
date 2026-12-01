package de.corespace.shroud.ui.conversation

import androidx.compose.ui.geometry.Rect
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.ui.conversation.ConversationFixtures.message
import de.corespace.shroud.ui.theme.Motion
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID
import kotlin.math.PI
import kotlin.math.pow

/**
 * The send morph's choreography as pure functions (`docs/design/motion/send-morph-mock.html`, Spec
 * panel; iOS `SendMorphTiming`), the compact-versus-wrapping choice, and the flight's binding to
 * the row by content.
 */
class SendMorphTimingTest {
    private val eps = 0.0001f

    // ---- Windows ----

    @Test
    fun colourTurnsThroughTheMiddleOfTheFlight() {
        assertEquals(0f, SendMorphTiming.colour(0f), eps)
        assertEquals(0f, SendMorphTiming.colour(0.18f), eps)
        assertEquals(0.5f, SendMorphTiming.colour(0.33f), eps)
        assertEquals(1f, SendMorphTiming.colour(0.48f), eps)
        assertEquals(1f, SendMorphTiming.colour(1f), eps)
    }

    @Test
    fun timeAndTicksArriveLate() {
        assertEquals(0f, SendMorphTiming.meta(0.55f), eps)
        assertEquals(0.5f, SendMorphTiming.meta(0.675f), eps)
        assertEquals(1f, SendMorphTiming.meta(0.80f), eps)
        assertEquals(1f, SendMorphTiming.meta(1f), eps)
    }

    @Test
    fun theSmileyIsGoneByEighteenPercent() {
        assertEquals(1f, SendMorphTiming.smiley(0f), eps)
        assertEquals(0.5f, SendMorphTiming.smiley(0.09f), eps)
        assertEquals(0f, SendMorphTiming.smiley(0.18f), eps)
        assertEquals(0f, SendMorphTiming.smiley(1f), eps)
    }

    @Test
    fun theFieldsPlaceholderComesBackOnceTheCopyHasLeft() {
        assertEquals(0f, SendMorphTiming.placeholder(0.25f), eps)
        assertEquals(1f, SendMorphTiming.placeholder(0.55f), eps)
    }

    @Test
    fun easingIsSmoothstepAndClamped() {
        assertEquals(0f, SendMorphTiming.eased(-1f, 0f..1f), eps)
        assertEquals(0.5f, SendMorphTiming.eased(0.5f, 0f..1f), eps)
        assertEquals(1f, SendMorphTiming.eased(2f, 0f..1f), eps)
        // Smoothstep: flat at both ends.
        assertEquals(0.028f, SendMorphTiming.eased(0.1f, 0f..1f), 0.001f)
        assertEquals(0.972f, SendMorphTiming.eased(0.9f, 0f..1f), 0.001f)
    }

    // ---- Path ----

    @Test
    fun theLiftBowsTenDpAtTheMiddleAndNothingAtTheEnds() {
        assertEquals(0f, SendMorphTiming.lift(0f), eps)
        assertEquals(-10f, SendMorphTiming.lift(0.5f), eps)
        assertEquals(0f, SendMorphTiming.lift(1f), eps)
        assertEquals(0f, SendMorphTiming.lift(1.5f), eps)
    }

    @Test
    fun theFrameKeepsItsRightEdgeOnTheStraightPath() {
        val from = Rect(60f, 700f, 300f, 740f)
        val to = Rect(200f, 600f, 360f, 631f)
        assertEquals(from, SendMorphTiming.frame(from, to, 0f))
        assertEquals(to, SendMorphTiming.frame(from, to, 1f))
        val mid = SendMorphTiming.frame(from, to, 0.5f)
        assertEquals(330f, mid.right, eps)
        assertEquals(200f, mid.width, eps)
        assertEquals(130f, mid.left, eps)
        assertEquals(650f, mid.top, eps)
        assertEquals(35.5f, mid.height, eps)
        assertEquals(to, SendMorphTiming.frame(from, to, 2f))
    }

    @Test
    fun cornersRunFromTheCapsuleToTheBubbleWithItsTail() {
        assertEquals(SendMorphTiming.Corners(20f, 20f), SendMorphTiming.corners(0f))
        assertEquals(SendMorphTiming.Corners(17.5f, 5f), SendMorphTiming.corners(1f))
        val mid = SendMorphTiming.corners(0.5f)
        assertEquals(18.75f, mid.body, eps)
        assertEquals(12.5f, mid.tail, eps)
    }

    // ---- Layout choice (`PlainCore`) ----

    @Test
    fun compactWhenTextAndMetaFitTheBudgetElseWrapping() {
        // 11 + 200 + 7 + 48 + 10 = 276.
        assertEquals(SendMorphLayout.Compact, SendMorphTiming.layout(false, 200, 48, 276, 11, 7, 10))
        assertEquals(SendMorphLayout.Wrapping, SendMorphTiming.layout(false, 200, 48, 275, 11, 7, 10))
        assertEquals(SendMorphLayout.Wrapping, SendMorphTiming.layout(true, 10, 48, 1000, 11, 7, 10))
    }

    // ---- Scroll ----

    @Test
    fun remainingScrollIsTheSpacersDistanceBelowTheBottom() {
        assertEquals(0f, SendMorphTiming.remainingScroll(null), eps)
        assertEquals(0f, SendMorphTiming.remainingScroll(0), eps)
        assertEquals(0f, SendMorphTiming.remainingScroll(12), eps)
        assertEquals(84f, SendMorphTiming.remainingScroll(-84), eps)
    }

    // ---- Spring ----

    @Test
    fun theSpringMatchesTheMocksComposeMapping() {
        // The mock prints Compose: spring(dampingRatio = 0.84, stiffness = (6.2 / damping / 0.52 s)²) ≈ 202;
        // iOS response 0.44 s → (2π / 0.44)² ≈ 204. Within a few percent of each other.
        val mock = (6.2 / 0.84 / 0.52).pow(2)
        val ours = Motion.swiftStiffness(0.44f).toDouble()
        assertTrue("mock $mock vs ours $ours", kotlin.math.abs(mock - ours) / mock < 0.03)
        assertEquals((2 * PI / 0.44).pow(2).toFloat(), Motion.swiftStiffness(0.44f), 0.01f)
        assertEquals(520L, Motion.SEND_MORPH_MS)
    }

    // ---- Binding to the row ----

    private fun state(text: String = "hello"): Pair<SendMorphState, SendMorphFlight> {
        val state = SendMorphState()
        state.fieldPositioned(Rect(60f, 700f, 300f, 740f))
        val flight = state.begin(text, "09:21", ReceiptStatus.Sending, SendMorphLayout.Compact)!!
        return state to flight
    }

    @Test
    fun aFlightNeedsAMeasuredFieldAndRunsOneAtATime() {
        val none = SendMorphState()
        assertNull(none.begin("hi", "09:21", ReceiptStatus.Sending, SendMorphLayout.Compact))
        val (state, _) = state()
        assertNull("one flight at a time", state.begin("again", "09:21", ReceiptStatus.Sending, SendMorphLayout.Compact))
        assertTrue(state.isActive)
    }

    @Test
    fun theTargetIsTheNewestOwnPlainTextWithTheSentWords() {
        val (state, _) = state("hello")
        val theirs = message(1, mine = false, text = "hello")
        val mine = message(2, mine = true, text = "hello", receipt = ReceiptStatus.Sending)
        assertNull("nothing sent yet", state.targetId(listOf(theirs)))
        assertEquals(mine.id, state.targetId(listOf(theirs, mine)))
        assertNull("a different text", state.targetId(listOf(mine, message(3, mine = true, text = "other"))))
        assertNull("not plain text", state.targetId(listOf(message(4, mine = true, text = "hello", kind = ChatMessageKind.Image))))
        assertNull("not ours", state.targetId(listOf(message(5, mine = false, text = "hello"))))
    }

    @Test
    fun theFlightFollowsTheRowThroughAReKeyAndAimsWhereItRests() {
        val (state, flight) = state("hello")
        state.remainingScroll = { 40f }
        state.timeLabel = { "10:00" }
        val optimistic = message(2, mine = true, text = "hello", receipt = ReceiptStatus.Sending)
        val messages = listOf(message(1), optimistic)
        // A different row's bounds are ignored.
        state.onBubbleBounds(messages[0].id, Rect(0f, 0f, 10f, 10f), messages, isNotes = false)
        assertNull(flight.to)
        state.onBubbleBounds(optimistic.id, Rect(200f, 640f, 360f, 671f), messages, isNotes = false)
        assertEquals(optimistic.id, flight.messageId)
        assertEquals("10:00", flight.time)
        assertEquals(ReceiptStatus.Sending, flight.receipt)
        assertEquals(Rect(200f, 600f, 360f, 631f), flight.to)

        // The server acknowledged: the same words under a new id, now sent. The flight re-adopts.
        val acknowledged = optimistic.copy(id = UUID.randomUUID(), receipt = ReceiptStatus.Sent)
        val rekeyed = listOf(messages[0], acknowledged)
        assertEquals(acknowledged.id, state.targetId(rekeyed))
        state.remainingScroll = { 0f }
        state.onBubbleBounds(acknowledged.id, Rect(200f, 600f, 360f, 631f), rekeyed, isNotes = false)
        assertEquals(acknowledged.id, flight.messageId)
        assertEquals(ReceiptStatus.Sent, flight.receipt)
        assertEquals(Rect(200f, 600f, 360f, 631f), flight.to)
    }

    @Test
    fun notesDrawTheCopyAsSent() {
        val (state, flight) = state("note")
        val note = message(2, mine = true, text = "note", receipt = ReceiptStatus.Sending)
        state.onBubbleBounds(note.id, Rect(0f, 0f, 100f, 30f), listOf(note), isNotes = true)
        assertEquals(ReceiptStatus.Sent, flight.receipt)
    }

    @Test
    fun finishingClearsOnlyTheFlightItWasAskedAbout() {
        val (state, flight) = state()
        state.finish(flight.id + 1)
        assertNotNull(state.flight)
        state.finish(flight.id)
        assertNull(state.flight)
        assertEquals(1f, state.placeholderAlpha(), eps)
    }
}
