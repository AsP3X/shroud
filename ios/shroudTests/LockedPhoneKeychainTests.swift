import UIKit
import XCTest
@testable import shroud

/// The device check of security audit M8: on a locked iPhone a pinned identity key must read as
/// "unavailable", never as "no pin", and a write must not remove or replace it.
///
/// Human: Off unless the run asks for it (`TEST_RUNNER_SHROUD_LOCKED_CHECK=1` on the `xcodebuild
/// test` command line). It needs a real iPhone with a passcode, because the Simulator never refuses
/// a Keychain read, and a person to lock the phone once and unlock it again when asked. Run it in
/// the second app (`SHROUD_ID_SUFFIX`, ios/README.md), so the installed Shroud is not replaced.
/// Agent: WRITES one random key under a Keychain service of its own and deletes it afterwards (the
/// phone is unlocked by then). Never touches a real pin, the account or the network.
@MainActor
final class LockedPhoneKeychainTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHROUD_LOCKED_CHECK"] == "1",
            "Set TEST_RUNNER_SHROUD_LOCKED_CHECK=1 to run the locked-phone check."
        )
    }

    func testALockedPhoneNeitherLosesNorReplacesAPin() async throws {
        let store = PeerIdentityStore(service: "com.shroud.peer-identity.locked-check." + UUID().uuidString)
        let peer = UUID()
        let key = Data((0 ..< 32).map { _ in UInt8.random(in: 0 ... 255) })
        store.save(userID: peer, publicKeyBase64: key.base64EncodedString())
        XCTAssertEqual(store.pin(for: peer), .pinned(key))

        // Keeps the app running for the moments after the lock.
        let task = UIApplication.shared.beginBackgroundTask(withName: "locked-check")
        defer { UIApplication.shared.endBackgroundTask(task) }

        print("LOCKED CHECK: lock the phone now")
        let locked = await wait(seconds: 120) { store.pin(for: peer) != .pinned(key) }
        XCTAssertTrue(locked, "The pin stayed readable: was the phone locked, and has it a passcode?")
        XCTAssertEqual(store.pin(for: peer), .unavailable)

        // What a malicious server would try: another key while the pin cannot be read.
        store.save(userID: peer, publicKeyBase64: Data(repeating: 9, count: 32).base64EncodedString())
        XCTAssertEqual(store.pin(for: peer), .unavailable)

        print("LOCKED CHECK: unlock the phone now")
        let unlocked = await wait(seconds: 120) { store.pin(for: peer) != .unavailable }
        XCTAssertTrue(unlocked, "The phone was not unlocked in time; run the check again.")
        XCTAssertEqual(store.pin(for: peer), .pinned(key))
        store.clear()
    }

    /// Polls `condition` four times a second; true as soon as it holds.
    private func wait(seconds: Double, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return condition()
    }
}
