import SwiftUI
import UIKit

/// Live presence indicator — a solid dot that emits a slow halo while the peer is online.
///
/// Human: The halo is the only always-running animation in chat chrome; it is deliberately
/// slow and low-contrast so it reads as "connected", not as a distraction. While the peer types
/// or records a voice note, `TypingLabel` takes its place.
/// Agent: Pure view state; no controller reads. The halo is a Core Animation loop
/// (`PresenceHalo`), never a SwiftUI animation. Halo is dropped under Reduce Motion.
struct PresenceDot: View {
    var size: CGFloat = 7

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var color: Color {
        Theme.online
    }

    private var pulses: Bool {
        !reduceMotion
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .background {
                if pulses {
                    PresenceHalo(color: color)
                        .frame(width: size, height: size)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityHidden(true)
    }
}

/// The halo behind the online dot: swells to `peakScale` while fading out, rests unseen, repeats.
///
/// Human: This used to be a SwiftUI `phaseAnimator`. That drives the view graph on the main
/// thread every frame for as long as the dot is on screen, which is the whole time a chat with an
/// online contact is open, and it kept the iPhone busy enough that everything else on screen
/// lagged. A Core Animation loop on the halo's layer is run by the render server alone: the app
/// does no work per frame.
/// Agent: WRITES a `CAAnimationGroup` (`loop()`) to its own layer once per window attach; RETURNS
/// nothing to SwiftUI. Re-adds the loop if the window changes and the animation is gone. The colour
/// is re-resolved on light/dark changes, since a `CGColor` does not adapt by itself.
struct PresenceHalo: UIViewRepresentable {
    let color: Color

    /// How long the halo takes to swell and fade out.
    static let swell: CFTimeInterval = 1.6
    /// How long it waits, fully faded, before the next swell starts.
    static let rest: CFTimeInterval = 0.5
    /// How far it grows, relative to the dot.
    static let peakScale: CGFloat = 2.6
    /// How visible it is at the start of a swell.
    static let startOpacity: Float = 0.45
    /// The key the loop is added under, so it is never added twice.
    static let animationKey = "presence.halo"

    /// One cycle: swell and fade (ease out), then hold at the faded end for the rest.
    static func loop() -> CAAnimationGroup {
        let cycle = swell + rest
        let swellEnd = NSNumber(value: swell / cycle)
        let keyTimes: [NSNumber] = [0, swellEnd, 1]
        let timing = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear)]

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [CGFloat(1), peakScale, peakScale]
        scale.keyTimes = keyTimes
        scale.timingFunctions = timing

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [startOpacity, Float(0), Float(0)]
        opacity.keyTimes = keyTimes
        opacity.timingFunctions = timing

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = cycle
        group.repeatCount = .infinity
        // Kept through backgrounding and window changes; the view removes it itself.
        group.isRemovedOnCompletion = false
        return group
    }

    func makeUIView(context: Context) -> HaloView {
        HaloView(color: UIColor(color))
    }

    func updateUIView(_ uiView: HaloView, context: Context) {
        uiView.color = UIColor(color)
    }

    /// A round layer that carries the loop. Never interactive.
    final class HaloView: UIView {
        var color: UIColor {
            didSet { applyColor() }
        }

        init(color: UIColor) {
            self.color = color
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            layer.opacity = 0
            applyColor()
            // Human: The halo's colour is a CGColor, which keeps whatever light/dark value it was
            // resolved with; resolve it again when the appearance changes.
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: HaloView, _) in
                view.applyColor()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.cornerRadius = min(bounds.width, bounds.height) / 2
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                layer.removeAnimation(forKey: PresenceHalo.animationKey)
                return
            }
            if layer.animation(forKey: PresenceHalo.animationKey) == nil {
                layer.add(PresenceHalo.loop(), forKey: PresenceHalo.animationKey)
            }
        }

        private func applyColor() {
            layer.backgroundColor = color.resolvedColor(with: traitCollection).cgColor
        }
    }
}

#Preview {
    HStack(spacing: 20) {
        PresenceDot()
        PresenceDot(size: 12)
    }
    .padding(40)
}
