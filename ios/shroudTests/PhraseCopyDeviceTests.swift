import UIKit
import XCTest
@testable import shroud

/// The device check of security audit L15: a copied phrase pastes in other apps on this iPhone, and
/// does not reach the user's other devices through Universal Clipboard.
///
/// Human: Off unless the run asks for it (`TEST_RUNNER_SHROUD_COPY_CHECK=control` or `=phrase` on the
/// `xcodebuild test` command line), because it replaces what is on the phone's clipboard. Run
/// `control` first: its ordinary text must arrive on the Mac, or a phrase that stays away proves
/// nothing. Then run `phrase`, and within 60 seconds paste it into Notes on the phone and look for it
/// on the Mac. Run it in the second app (`SHROUD_ID_SUFFIX`, ios/README.md).
/// Agent: WRITES fixed, made-up text to UIPasteboard.general. Never touches a real phrase.
@MainActor
final class PhraseCopyDeviceTests: XCTestCase {
    static let controlText = "shroud clipboard control"
    static let madeUpPhrase = "ember copper lyric marble frost anchor velvet orbit prism delta canyon harbor"

    private var mode: String? { ProcessInfo.processInfo.environment["SHROUD_COPY_CHECK"] }

    func testControlTextIsCopied() throws {
        try XCTSkipUnless(mode == "control", "Set TEST_RUNNER_SHROUD_COPY_CHECK=control to copy the control text.")
        UIPasteboard.general.string = Self.controlText
        XCTAssertEqual(UIPasteboard.general.string, Self.controlText)
        print("COPY CHECK: control copied")
    }

    func testMadeUpPhraseIsCopied() throws {
        try XCTSkipUnless(mode == "phrase", "Set TEST_RUNNER_SHROUD_COPY_CHECK=phrase to copy the made-up phrase.")
        XCTAssertTrue(EncryptionPhrasePasteboard.copy(Self.madeUpPhrase))
        print("COPY CHECK: phrase copied")
    }
}
