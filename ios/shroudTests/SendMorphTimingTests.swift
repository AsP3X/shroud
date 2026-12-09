import CoreGraphics
import SwiftUI
import Testing
@testable import shroud

/// The sent draft's flight from the field to its bubble is one spring; these pin down what each
/// part of the copy does along it, so a retune of the mock's numbers shows up here first.
@MainActor
struct SendMorphTimingTests {
    @Test func theGlassBecomesTheBubbleThroughItsWindow() {
        #expect(SendMorphTiming.colour(at: 0) == 0)
        #expect(SendMorphTiming.colour(at: SendMorphTiming.colourWindow.lowerBound) == 0)
        let mid = SendMorphTiming.colour(at: 0.33)
        #expect(mid > 0 && mid < 1)
        #expect(SendMorphTiming.colour(at: SendMorphTiming.colourWindow.upperBound) == 1)
        #expect(SendMorphTiming.colour(at: 1) == 1)
    }

    @Test func theSmileyGoesFirstAndTheMetaComesLast() {
        #expect(SendMorphTiming.smiley(at: 0) == 1)
        #expect(SendMorphTiming.smiley(at: SendMorphTiming.smileyWindow.upperBound) == 0)
        #expect(SendMorphTiming.meta(at: SendMorphTiming.metaWindow.lowerBound) == 0)
        #expect(SendMorphTiming.meta(at: 1) == 1)
        // Never both the smiley and the meta on the copy at once.
        #expect(SendMorphTiming.smileyWindow.upperBound < SendMorphTiming.metaWindow.lowerBound)
    }

    @Test func theLiftBowsUpwardAndLandsFlat() {
        #expect(SendMorphTiming.lift(at: 0) == 0)
        #expect(abs(SendMorphTiming.lift(at: 1)) < 0.000_001)
        #expect(SendMorphTiming.lift(at: 0.5) == -SendMorphTiming.lift)
    }

    @Test func theCornersGoFromTheCapsuleToTheTail() {
        let start = SendMorphTiming.cornerRadii(at: 0)
        #expect(start.topLeading == ChatComposerView.fieldRadius)
        #expect(start.bottomTrailing == ChatComposerView.fieldRadius)
        let end = SendMorphTiming.cornerRadii(at: 1)
        #expect(end.topLeading == MessageBubbleMetrics.bodyRadius)
        #expect(end.bottomLeading == MessageBubbleMetrics.bodyRadius)
        #expect(end.topTrailing == MessageBubbleMetrics.bodyRadius)
        #expect(end.bottomTrailing == MessageBubbleMetrics.tailRadius)
    }

    @Test func theFrameRunsBetweenTheTwoSlots() {
        let from = CGRect(x: 60, y: 700, width: 270, height: 56)
        let to = CGRect(x: 120, y: 600, width: 210, height: 64)
        #expect(SendMorphTiming.frame(from: from, to: to, progress: 0) == from)
        #expect(SendMorphTiming.frame(from: from, to: to, progress: 1) == to)
        let half = SendMorphTiming.frame(from: from, to: to, progress: 0.5)
        #expect(half == CGRect(x: 90, y: 650, width: 240, height: 60))
    }

    @Test func progressOutsideTheSpringIsClamped() {
        #expect(SendMorphTiming.colour(at: 1.1) == 1)
        #expect(SendMorphTiming.meta(at: -0.2) == 0)
        #expect(SendMorphTiming.lift(at: 1.1) == SendMorphTiming.lift(at: 1))
        let to = CGRect(x: 0, y: 0, width: 10, height: 10)
        #expect(SendMorphTiming.frame(from: .zero, to: to, progress: 1.1) == to)
    }

    @Test func aShortMessageEndsCompactAndALongOneWraps() {
        let width = MessageBubbleMetrics.maxBubbleWidth(rowWidth: 390 - 32)
        #expect(SendMorphTiming.layout(text: "Got it.", time: "09:21", showsReceipt: true, maxBubbleWidth: width) == .compact)
        #expect(
            SendMorphTiming.layout(
                text: "Sounds good. 15:00 works for me, I'll bring the audit notes.",
                time: "09:21",
                showsReceipt: true,
                maxBubbleWidth: width
            ) == .wrapping
        )
    }

    @Test func anExplicitLineBreakAlwaysWraps() {
        let width = MessageBubbleMetrics.maxBubbleWidth(rowWidth: 390 - 32)
        #expect(SendMorphTiming.layout(text: "Hi\nthere", time: "09:21", showsReceipt: true, maxBubbleWidth: width) == .wrapping)
    }
}
