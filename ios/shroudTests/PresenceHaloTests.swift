import QuartzCore
import Testing
@testable import shroud

/// The online dot's halo is the one animation that runs for as long as a chat with an online
/// contact is open. It used to be a SwiftUI `phaseAnimator`, which updated the view graph on the
/// main thread every frame and kept the app busy (and the iPhone laggy) for the whole time the chat
/// was on screen. These pin it to a Core Animation loop the render server runs by itself, with the
/// look the phase animator had.
@MainActor
struct PresenceHaloTests {
    @Test func theLoopRunsForeverInTheRenderServer() {
        let loop = PresenceHalo.loop()
        #expect(loop.repeatCount == .infinity)
        // A loop that is removed when it "completes" or when the app goes to the background would
        // leave a still halo behind.
        #expect(loop.isRemovedOnCompletion == false)
        #expect(loop.animations?.count == 2)
    }

    @Test func oneCycleIsTheSwellThenTheInvisibleRest() {
        let loop = PresenceHalo.loop()
        #expect(abs(loop.duration - (PresenceHalo.swell + PresenceHalo.rest)) < 0.0001)
        #expect(PresenceHalo.swell == 1.6)
        #expect(PresenceHalo.rest == 0.5)
    }

    @Test func theHaloSwellsAndFadesOutThenWaitsUnseen() {
        let loop = PresenceHalo.loop()
        let parts = loop.animations?.compactMap { $0 as? CAKeyframeAnimation } ?? []
        let scale = parts.first { $0.keyPath == "transform.scale" }
        let opacity = parts.first { $0.keyPath == "opacity" }
        #expect(scale?.values as? [CGFloat] == [1, PresenceHalo.peakScale, PresenceHalo.peakScale])
        #expect(opacity?.values as? [Float] == [PresenceHalo.startOpacity, 0, 0])
        // Both reach their end at the same moment: the end of the swell.
        let swellEnd = NSNumber(value: PresenceHalo.swell / (PresenceHalo.swell + PresenceHalo.rest))
        #expect(scale?.keyTimes == [0, swellEnd, 1])
        #expect(opacity?.keyTimes == [0, swellEnd, 1])
    }
}
