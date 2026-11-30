#if DEBUG
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Lines (pure)

/// What the test panel shows for one run: the `header` (`Test · <model name>`), the `body` (a
/// status line, the failure sentence or the transcript), a `detail` line and the `copyText`. Only a
/// finished run has a `detail` and a `copyText`.
struct TestPanelLines: Equatable {
    let header: String
    let body: String
    let detail: String?
    let copyText: String?
}

/// The panel's text for `state`. `selectedModelName` names the model in the header while it loads,
/// decodes or failed; a finished run carries its own name.
func testPanelLines(_ state: TestTranscriptState, selectedModelName: String) -> TestPanelLines {
    switch state {
    case .loadingModel:
        TestPanelLines(header: TestPanelCopy.header(selectedModelName), body: TestPanelCopy.loading, detail: nil, copyText: nil)
    case .transcribing:
        TestPanelLines(header: TestPanelCopy.header(selectedModelName), body: TestPanelCopy.transcribing, detail: nil, copyText: nil)
    case let .failed(sentence):
        TestPanelLines(header: TestPanelCopy.header(selectedModelName), body: sentence, detail: nil, copyText: nil)
    case let .done(result):
        TestPanelLines(
            header: TestPanelCopy.header(result.modelName),
            body: result.text,
            detail: result.summaryLine,
            copyText: result.text + "\n" + result.summaryLine
        )
    }
}

/// The test panel's fixed copy.
enum TestPanelCopy {
    static let loading = "Loading model…"
    static let transcribing = "Transcribing…"
    static let copy = "Copy"
    static let copyDescription = "Copy test transcript"
    static let dismissDescription = "Dismiss test transcript"
    static let copied = "Copied"

    static func header(_ modelName: String) -> String { "Test · \(modelName)" }
}

// MARK: - Copy feedback

/// What the conversation does after the test panel copied: its "Copied" toast and success haptic.
///
/// Human: Equal to every other value on purpose. The conversation sets it once and the action only
/// writes the conversation's own toast state, so a newer closure never behaves differently; comparing
/// as equal keeps every panel from redrawing whenever the conversation's body runs.
struct TestTranscriptCopiedAction: Equatable {
    let action: () -> Void

    func callAsFunction() { action() }

    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    /// Debug builds only: the conversation's copy confirmation for the test panel. Nil outside a
    /// conversation: the copy then confirms nothing.
    @Entry var testTranscriptCopied: TestTranscriptCopiedAction? = nil
}

// MARK: - Long-press claim

/// Lets the test panel tell the row's long press that the hold was on the panel, not the message.
///
/// Human: The row's long press is a `simultaneousGesture`, so no gesture inside the row can stop
/// it. The panel runs its own, shorter long press (`claimDuration`, below the row's 0.25 s); when it
/// ends it claims the hold, and the conversation's menu action checks the claim before opening.
/// Agent: WRITES a timestamp only; main-actor isolated, so no locking.
@MainActor
enum TestTranscriptPanelPress {
    /// Shorter than the row's 0.25 s hold, so the claim is in before the row's press ends.
    static let claimDuration: TimeInterval = 0.2
    private static var claimedAt: Date?
    /// How long a claim keeps the menu shut: past the row's 0.25 s, generously.
    private static let window: TimeInterval = 0.4

    static func claim() {
        claimedAt = Date()
    }

    /// True when a hold on the test panel just ended its claim press.
    static func isClaimed() -> Bool {
        guard let claimedAt else { return false }
        return Date().timeIntervalSince(claimedAt) < window
    }
}

// MARK: - Attachment

extension View {
    /// Debug builds only: puts the test transcript panel of `messageID` under this voice-note row,
    /// at the bubble's side and `bubbleWidth` wide. Adds nothing while the note has no test run.
    func testTranscriptPanel(messageID: UUID, isMine: Bool, bubbleWidth: CGFloat) -> some View {
        // Always the same structure, so the bubble keeps its identity (and state) when a panel
        // appears or goes; with no run the panel draws nothing and the stack is the row alone.
        VStack(alignment: isMine ? .trailing : .leading, spacing: 0) {
            self
            TestTranscriptPanel(messageID: messageID, isMine: isMine, width: bubbleWidth)
        }
    }
}

// MARK: - Panel

/// Debug builds only: the result of "Transcribe with test model" for one voice note, under its
/// bubble. Draws nothing while the note has no run. The text is held in the coordinator's memory
/// only; nothing here stores, shares or annotates it. Not selectable, like the normal transcript.
///
/// Human: As wide as the bubble and in its side's colours (the outgoing bubble's accent with white
/// text, or the incoming bubble's surface), so it reads as part of that note. Outside the bubble's
/// combined accessibility element, so VoiceOver reaches its text, Copy and dismiss on their own.
/// Copy puts the text on the pasteboard for this device only (`.localOnly`, out of Universal
/// Clipboard) and confirms through the conversation's own "Copied" toast.
/// Agent: READS `TestTranscription.shared.states[id]` and `selectedModel`; CALLS
/// `TestTranscription.shared.cancel(messageID:)` (dismiss); WRITES `UIPasteboard.general` items with
/// `.localOnly` (Copy); CALLS the `testTranscriptCopied` environment action; claims long presses.
struct TestTranscriptPanel: View {
    let messageID: UUID
    let isMine: Bool
    let width: CGFloat

    @State private var test = TestTranscription.shared
    @Environment(\.testTranscriptCopied) private var onCopied

    /// The smallest touch target the panel's buttons offer.
    private static let touchTarget: CGFloat = 44

    private var key: String { messageID.uuidString }

    private var ink: Color { isMine ? Color.white : Theme.textPrimary }
    private var secondaryInk: Color { isMine ? Color.white.opacity(0.7) : Theme.textSecondary }
    private var actionInk: Color { isMine ? Color.white : Theme.accentText }

    var body: some View {
        // `@Observable` tracks the whole `states` property, so any note's state change re-evaluates
        // this body; only this note's entry is shown.
        if let state = test.states[key] {
            panel(testPanelLines(state, selectedModelName: test.selectedModel.map(TestTranscription.modelName) ?? ""))
                .padding(.top, 4)
        }
    }

    private func panel(_ lines: TestPanelLines) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Text(lines.header)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(secondaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                Button {
                    test.cancel(messageID: key)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(secondaryInk)
                        .frame(width: Self.touchTarget, height: Self.touchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TestPanelCopy.dismissDescription)
                .accessibilityAddTraits(.isButton)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(lines.body)
                    .font(.system(size: 15))
                    .foregroundStyle(ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = lines.detail {
                    // Wraps under Dynamic Type rather than truncating.
                    Text(detail)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 8)
            if let copyText = lines.copyText {
                Button {
                    copy(copyText)
                } label: {
                    Text(TestPanelCopy.copy)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(actionInk)
                        .padding(.horizontal, 12)
                        .frame(minWidth: Self.touchTarget, minHeight: Self.touchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel(TestPanelCopy.copyDescription)
                .accessibilityAddTraits(.isButton)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.top, 2)
        .padding(.bottom, lines.copyText == nil ? 10 : 2)
        .frame(width: width, alignment: .leading)
        .background(isMine ? Theme.bubbleOutgoing : Theme.bubbleIncoming)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: Color.black.opacity(isMine ? 0 : 0.04), radius: 3, y: 1)
        // A hold on the panel claims the press before the row's long press would open the menu.
        .simultaneousGesture(
            LongPressGesture(minimumDuration: TestTranscriptPanelPress.claimDuration)
                .onEnded { _ in TestTranscriptPanelPress.claim() }
        )
        .accessibilityElement(children: .contain)
    }

    /// Puts `text` on the pasteboard for this device only, then confirms the way the
    /// conversation's own Copy does.
    private func copy(_ text: String) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: text]],
            options: [.localOnly: true]
        )
        onCopied?()
    }
}
#endif
