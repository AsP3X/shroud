import SwiftUI
import UIKit

/// The sent draft on its way from the composer field to the bubble it becomes.
///
/// Human: Sending does not make the text vanish from the field and pop up in the thread. The
/// field capsule itself (a copy of it, carrying the draft) lifts off and travels to the slot the
/// new bubble takes, and on the way its frame, corners, glass and text colour turn into the
/// bubble's. The real row is laid out hidden underneath, reports where it sits, and takes over
/// in one frame once the copy has settled on it. Tuned in `docs/design/motion/send-morph-mock.html`.
/// Agent: The host (`ConversationView`) owns the state: creates it on send with the field's
/// global frame, adopts the optimistic message's id when it appears, sets `to` from
/// `MessageBubbleFrameKey` (re-aiming while the thread scrolls under it), animates `landed`
/// with `Motion.sendMorph`, and clears it after `Motion.sendMorphDuration` without animation.
/// Plain text only: replies, link previews and media keep the ordinary bubble transition.
struct SendMorph: Identifiable, Equatable {
    let id = UUID()
    /// The draft as sent (trimmed).
    let text: String
    /// Time label the bubble will show; refreshed from the message once it exists.
    var time: String
    /// Ticks the bubble shows; follows the message (sending → sent) so the two agree at hand-off.
    var receipt: MessageReceiptStatus
    /// Compact (one line, meta beside it) or wrapping (meta on the last line), decided up front
    /// the way `MessageBubbleView` decides it, so the copy ends in the bubble's own layout.
    let layout: SendMorphLayout
    /// Global frame of the field capsule at the moment of sending.
    let from: CGRect
    /// The optimistic message this flight becomes, once the thread shows it.
    var messageID: UUID?
    /// Global frame of the real bubble, once laid out.
    var to: CGRect?
    var landed = false
}

/// Which of `MessageBubbleView`'s text layouts the bubble will use.
enum SendMorphLayout: Equatable {
    /// `Hi          12:30 ✓✓` on one row.
    case compact
    /// Multi-line body; time and ticks on the last line.
    case wrapping
}

/// The choreography, as pure functions of the spring's progress (0 = still the field, 1 = the
/// bubble), so the pieces can be tested and the numbers read against the design mock.
enum SendMorphTiming {
    /// How far the copy bows above the straight path, so it reads as thrown rather than slid.
    static let lift: CGFloat = 10
    /// Glass turns into the accent fill, and the text to white, through this window.
    static let colourWindow: ClosedRange<CGFloat> = 0.18 ... 0.48
    /// Time and ticks fade in and rise into place through this window.
    static let metaWindow: ClosedRange<CGFloat> = 0.55 ... 0.80
    /// The field's smiley is gone by the end of this window.
    static let smileyWindow: ClosedRange<CGFloat> = 0 ... 0.18

    // The field's geometry (`ChatComposerView.textField`), which the copy starts from.
    static let fieldFontSize: CGFloat = 15
    static let fieldHorizontalPad: CGFloat = 14
    static let fieldVerticalPad: CGFloat = 8
    /// The smiley and its gap, which the field's text wraps short of.
    static let fieldSmileyRoom: CGFloat = 18 + 8
    static let fieldSmileySize: CGFloat = 18

    static func clamp01(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1)
    }

    static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    /// 0 before `range`, 1 after it, eased in between.
    static func eased(_ progress: CGFloat, through range: ClosedRange<CGFloat>) -> CGFloat {
        let span = max(range.upperBound - range.lowerBound, 0.0001)
        let t = clamp01((progress - range.lowerBound) / span)
        return t * t * (3 - 2 * t)
    }

    /// 0 = the field's glass, 1 = the bubble's fill and white text.
    static func colour(at progress: CGFloat) -> CGFloat {
        eased(progress, through: colourWindow)
    }

    /// 0 = no time or ticks yet, 1 = in place.
    static func meta(at progress: CGFloat) -> CGFloat {
        eased(progress, through: metaWindow)
    }

    /// 1 = the field's smiley as it was, 0 = gone.
    static func smiley(at progress: CGFloat) -> CGFloat {
        1 - eased(progress, through: smileyWindow)
    }

    /// Vertical offset of the copy above the straight path (negative = up), zero at both ends.
    static func lift(at progress: CGFloat) -> CGFloat {
        -lift * sin(.pi * clamp01(progress))
    }

    /// From the field's capsule to the outgoing bubble's body radius with its tail corner.
    static func cornerRadii(at progress: CGFloat) -> RectangleCornerRadii {
        let t = clamp01(progress)
        let body = lerp(ChatComposerView.fieldRadius, MessageBubbleMetrics.bodyRadius, t)
        return RectangleCornerRadii(
            topLeading: body,
            bottomLeading: body,
            bottomTrailing: lerp(ChatComposerView.fieldRadius, MessageBubbleMetrics.tailRadius, t),
            topTrailing: body
        )
    }

    /// The copy's frame between the two slots. `to` may move while in flight (the thread
    /// scrolling the new row up); the position follows it without a jump because each change
    /// is small.
    static func frame(from: CGRect, to: CGRect, progress: CGFloat) -> CGRect {
        let t = clamp01(progress)
        return CGRect(
            x: lerp(from.minX, to.minX, t),
            y: lerp(from.minY, to.minY, t),
            width: lerp(from.width, to.width, t),
            height: lerp(from.height, to.height, t)
        )
    }

    /// Mirrors `MessageBubbleView`'s choice: an explicit line break wraps; otherwise the compact
    /// row is used when body, gap and meta fit inside the bubble's width budget.
    ///
    /// Human: The bubble decides with `ViewThatFits`, which cannot be asked ahead of time, so the
    /// same sum is measured here in the font the bubble draws with. A fit decided within a point
    /// either way could still differ; the two layouts are then one point apart at hand-off.
    static func layout(text: String, time: String, showsReceipt: Bool, maxBubbleWidth: CGFloat) -> SendMorphLayout {
        let display = MessageBubbleMetrics.normalizedForDisplay(text)
        if display.contains(where: \.isNewline) { return .wrapping }
        let bodyFont = UIFont.systemFont(ofSize: MessageBubbleMetrics.bodyFontSize)
        let bodyWidth = (display as NSString).size(withAttributes: [.font: bodyFont]).width.rounded(.up)
        let compactWidth = MessageBubbleMetrics.textLeadingPad
            + bodyWidth
            + MessageBubbleMetrics.compactMetaSpacing
            + MessageBubbleMetrics.metaWidth(time: time, showsReceipt: showsReceipt)
            + MessageBubbleMetrics.metaTrailingPad
        return compactWidth <= maxBubbleWidth ? .compact : .wrapping
    }
}

/// Draws the flying copy above the thread and the composer; never takes touches.
struct SendMorphLayer: View {
    let morph: SendMorph?

    var body: some View {
        GeometryReader { geo in
            if let morph {
                let origin = geo.frame(in: .global).origin
                SendMorphBubble(
                    progress: morph.landed ? 1 : 0,
                    text: morph.text,
                    time: morph.time,
                    receipt: morph.receipt,
                    layout: morph.layout
                )
                .modifier(
                    SendMorphPath(
                        progress: morph.landed ? 1 : 0,
                        from: morph.from.offsetBy(dx: -origin.x, dy: -origin.y),
                        to: morph.to?.offsetBy(dx: -origin.x, dy: -origin.y)
                    )
                )
                .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Places the copy: its frame runs from the field's slot to the bubble's, bowed upward a little.
private struct SendMorphPath: ViewModifier, Animatable {
    var progress: CGFloat
    let from: CGRect
    let to: CGRect?

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let rect = SendMorphTiming.frame(from: from, to: to ?? from, progress: progress)
        return content
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY + SendMorphTiming.lift(at: progress))
    }
}

/// The copy itself: the field's text at progress 0, the outgoing bubble at progress 1, and one
/// continuous reflow in between (font, padding, corners, colour and the meta's room all follow
/// the same progress), so there is a single actor the whole way.
///
/// Human: At 1 the layout repeats `MessageBubbleView`'s compact or wrapping bubble to the
/// point — the same padding, spacing, line spacing, meta font and last-line reservation — so the
/// hand-off to the real row is invisible.
/// Agent: `Animatable` on `progress`; the host animates it with `Motion.sendMorph`. Draws only.
struct SendMorphBubble: View, Animatable {
    var progress: CGFloat
    let text: String
    let time: String
    let receipt: MessageReceiptStatus
    let layout: SendMorphLayout

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private var displayText: String {
        MessageBubbleMetrics.normalizedForDisplay(text)
    }

    var body: some View {
        let p = SendMorphTiming.clamp01(progress)
        let colour = SendMorphTiming.colour(at: p)
        let meta = SendMorphTiming.meta(at: p)
        let smiley = SendMorphTiming.smiley(at: p)
        let shape = UnevenRoundedRectangle(cornerRadii: SendMorphTiming.cornerRadii(at: p), style: .continuous)
        let textColor = Theme.textPrimary.mix(with: .white, by: Double(colour))

        Group {
            switch layout {
            case .compact: compact(p, meta: meta, textColor: textColor)
            case .wrapping: wrapping(p, meta: meta, smiley: smiley, textColor: textColor)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        // The field's smiley, where the field keeps it: trailing, vertically centred.
        .overlay(alignment: .trailing) {
            Image(systemName: "face.smiling")
                .font(.system(size: SendMorphTiming.fieldSmileySize, weight: .regular))
                .foregroundStyle(Theme.accent)
                .opacity(smiley)
                .scaleEffect(0.6 + 0.4 * smiley)
                .padding(.trailing, SendMorphTiming.fieldHorizontalPad)
        }
        .background {
            ZStack {
                // The field's glass (accent-tinted, as while focused) gives way to the bubble's fill.
                Color.clear
                    .glassEffect(.regular.tint(Theme.accent.opacity(0.12)), in: shape)
                    .opacity(1 - colour)
                shape
                    .fill(Theme.bubbleOutgoing)
                    .opacity(colour)
            }
        }
        .clipShape(shape)
    }

    private func bodyText(_ p: CGFloat, color: Color) -> Text {
        Text(displayText)
            .font(.system(size: SendMorphTiming.lerp(SendMorphTiming.fieldFontSize, MessageBubbleMetrics.bodyFontSize, p)))
            .foregroundStyle(color)
    }

    private func metaRow(_ meta: CGFloat) -> some View {
        MessageMetaRow(
            time: time,
            receipt: receipt,
            showsReceipt: true,
            metaColor: Color.white.opacity(0.65),
            readColor: Color.white.opacity(0.95)
        )
        .opacity(meta)
    }

    /// `MessageBubbleView.compactBubble`, with the meta growing into its room beside the text.
    private func compact(_ p: CGFloat, meta: CGFloat, textColor: Color) -> some View {
        let metaWidth = MessageBubbleMetrics.metaWidth(time: time, showsReceipt: true)
        return HStack(alignment: .firstTextBaseline, spacing: SendMorphTiming.lerp(0, MessageBubbleMetrics.compactMetaSpacing, meta)) {
            bodyText(p, color: textColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)

            metaRow(meta)
                // Its natural width at the end, so the last point matches the real row exactly.
                .frame(width: (meta >= 1 ? nil : metaWidth * meta) as CGFloat?, alignment: .leading)
                .clipped()
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 1 }
        }
        .padding(.leading, SendMorphTiming.lerp(SendMorphTiming.fieldHorizontalPad, MessageBubbleMetrics.textLeadingPad, p))
        .padding(.trailing, SendMorphTiming.lerp(SendMorphTiming.fieldHorizontalPad, MessageBubbleMetrics.metaTrailingPad, p))
        .padding(.vertical, SendMorphTiming.lerp(SendMorphTiming.fieldVerticalPad, 6, p))
    }

    /// `MessageBubbleView.wrappingBubble`: the last-line reservation grows from nothing to the
    /// meta's width (its clear glyphs scale with the meta), so the text wraps as the field did at
    /// the start and as the bubble does at the end.
    private func wrapping(_ p: CGFloat, meta: CGFloat, smiley: CGFloat, textColor: Color) -> some View {
        let reservation = Text(verbatim: MessageBubbleMetrics.metaReservation(time: time, showsReceipt: true))
            .font(.system(size: max(0.5, MessageBubbleMetrics.metaFontSize * meta), weight: .regular).monospacedDigit())
            .foregroundStyle(Color.clear)
        return ZStack(alignment: .bottomTrailing) {
            Text("\(bodyText(p, color: textColor))\(reservation)")
                .multilineTextAlignment(.leading)
                .lineSpacing(SendMorphTiming.lerp(0, 2.5, p))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, SendMorphTiming.lerp(SendMorphTiming.fieldHorizontalPad, MessageBubbleMetrics.textLeadingPad, p))
                // The field's text stops short of its smiley; that room goes as the smiley does.
                .padding(
                    .trailing,
                    SendMorphTiming.lerp(SendMorphTiming.fieldHorizontalPad, MessageBubbleMetrics.textTrailingPad, p)
                        + SendMorphTiming.fieldSmileyRoom * smiley
                )
                .padding(.top, SendMorphTiming.lerp(SendMorphTiming.fieldVerticalPad, 7, p))
                .padding(.bottom, SendMorphTiming.lerp(SendMorphTiming.fieldVerticalPad, 6, p))

            metaRow(meta)
                .padding(.trailing, MessageBubbleMetrics.metaTrailingPad)
                .padding(.bottom, 5)
                .offset(y: 4 * (1 - meta))
        }
    }
}

#Preview("Send morph, four points of the flight") {
    ZStack {
        Theme.backgroundChat.ignoresSafeArea()
        VStack(alignment: .trailing, spacing: 16) {
            ForEach([0, 0.3, 0.65, 1] as [CGFloat], id: \.self) { progress in
                SendMorphBubble(
                    progress: progress,
                    text: "Sounds good. 15:00 works for me, I'll bring the audit notes.",
                    time: "09:21",
                    receipt: .sending,
                    layout: .wrapping
                )
                .frame(width: SendMorphTiming.lerp(300, 262, progress))
                .fixedSize(horizontal: false, vertical: true)
            }
            SendMorphBubble(progress: 1, text: "Got it.", time: "09:21", receipt: .sent, layout: .compact)
                .fixedSize()
        }
        .padding(24)
    }
}
