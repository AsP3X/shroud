import os
import XCTest

/// Drives the everyday flows on a real, signed-in device so Instruments can record them without
/// anyone holding the phone: the chat list, the contact chat, Notes to me and every tab.
///
/// Human: Off unless the run asks for it (`TEST_RUNNER_SHROUD_LAG_WALKTHROUGH=1` on the
/// `xcodebuild test` command line), because it needs an unlocked phone with an account and at
/// least one contact chat. The contact chat is only scrolled, never typed in, so the contact sees
/// no "typing…" and gets no message; typing and sending happen in Notes to me.
/// Agent: READS the app's accessibility tree only. WRITES messages to Notes to me. Marks every step
/// as a Points of Interest signpost (subsystem `shroud.lagwalk`) so a trace can be cut by step.
final class LagWalkthroughUITests: XCTestCase {
    private let signposts = OSLog(subsystem: "shroud.lagwalk", category: .pointsOfInterest)

    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHROUD_LAG_WALKTHROUGH"] == "1",
            "Set TEST_RUNNER_SHROUD_LAG_WALKTHROUGH=1 to run the device walkthrough."
        )
        continueAfterFailure = true
    }

    @MainActor
    func testWalkthrough() throws {
        let app = XCUIApplication()
        // Human: A fresh launch opens on the lock screen, and Face ID needs a face. With
        // SHROUD_LAG_ATTACH=1 the run takes over the Shroud that is already open and unlocked
        // instead (bringing it to the front, never relaunching it).
        if ProcessInfo.processInfo.environment["SHROUD_LAG_ATTACH"] == "1" {
            app.activate()
        } else {
            app.launch()
        }
        try unlock(app)

        let rounds = Int(ProcessInfo.processInfo.environment["SHROUD_LAG_ROUNDS"] ?? "") ?? 3
        for round in 1...rounds {
            mark("round \(round)")
            chatList(app)
            contactChat(app)
            notes(app, round: round)
            tabs(app)
        }
        mark("done")
    }

    /// Scrolls the contact chat with and without Reduce Transparency, to tell the cost of the
    /// glass chrome and the scroll edge blur apart from the cost of the bubbles themselves.
    ///
    /// Human: Reduce Transparency turns Liquid Glass and the edge blur into flat fills and
    /// leaves the bubbles as they are. The test flips it in the Settings app and flips it back
    /// at the end. Labels are looked up in English and German.
    @MainActor
    func testTransparencyExperiment() throws {
        let app = XCUIApplication()
        app.launch()
        try unlock(app)
        defer {
            setReduceTransparency(false)
        }
        setReduceTransparency(false)
        app.activate()
        try unlock(app)
        scrollContactChat(app, label: "glass on")

        setReduceTransparency(true)
        app.activate()
        try unlock(app)
        scrollContactChat(app, label: "glass off")

        setReduceTransparency(false)
        app.activate()
        try unlock(app)
        scrollContactChat(app, label: "glass on again")
        mark("done")
    }

    // MARK: - Steps

    /// Opens the contact chat, scrolls it the same way every time, sits still, and goes back.
    @MainActor
    private func scrollContactChat(_ app: XCUIApplication, label: String) {
        tab(app, "Chats")
        guard let row = chatRow(app, where: "label CONTAINS ', ' AND NOT (label BEGINSWITH 'Notes to me')") else {
            XCTFail("No contact chat in the list\n\(app.debugDescription)")
            return
        }
        row.tap()
        guard app.buttons["Back"].waitForExistence(timeout: 5) else {
            XCTFail("The contact chat did not open")
            return
        }
        settle()
        mark("\(label): scroll")
        for _ in 0..<4 {
            app.swipeDown(velocity: .fast)
            app.swipeUp(velocity: .fast)
        }
        mark("\(label): idle")
        Thread.sleep(forTimeInterval: 3)
        mark("\(label): back")
        app.buttons["Back"].tap()
        settle()
    }

    /// Settings › Accessibility › Display & Text Size › Reduce Transparency, set to `on`.
    @MainActor
    private func setReduceTransparency(_ on: Bool) {
        mark("reduce transparency \(on ? "on" : "off")")
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        settings.launch()
        guard openCell(settings, labels: ["Accessibility", "Bedienungshilfen"]),
              openCell(settings, labels: ["Display & Text Size", "Anzeige & Textgröße"])
        else {
            XCTFail("Could not reach Display & Text Size\n\(settings.debugDescription)")
            return
        }
        let toggle = settings.switches.matching(
            NSPredicate(format: "label IN %@", ["Reduce Transparency", "Transparenz reduzieren"])
        ).firstMatch
        for _ in 0..<6 where !(toggle.exists && toggle.isHittable) {
            settings.swipeUp()
        }
        guard toggle.exists else {
            XCTFail("No Reduce Transparency switch\n\(settings.debugDescription)")
            return
        }
        let isOn = (toggle.value as? String) == "1"
        if isOn != on {
            // The switch's knob, not its label, takes the tap reliably.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        Thread.sleep(forTimeInterval: 1)
    }

    /// Taps the first cell or button whose label is one of `labels`, scrolling to find it.
    @MainActor
    private func openCell(_ app: XCUIApplication, labels: [String]) -> Bool {
        let predicate = NSPredicate(format: "label IN %@", labels)
        let target = app.descendants(matching: .any).matching(predicate).firstMatch
        for _ in 0..<8 where !(target.exists && target.isHittable) {
            app.swipeUp()
        }
        guard target.exists, target.isHittable else { return false }
        target.tap()
        Thread.sleep(forTimeInterval: 1)
        return true
    }

    /// Waits for the chats, unlocking the lock screen if it is up. Face ID may need a glance.
    @MainActor
    private func unlock(_ app: XCUIApplication) throws {
        mark("unlock")
        let chatsTab = app.buttons.matching(NSPredicate(format: "label == %@", "Chats")).firstMatch
        let deadline = Date().addingTimeInterval(180)
        var tapped = false
        while !chatsTab.exists, Date() < deadline {
            for id in ["lock.unlockBiometry", "lock.unlockPasscode"] where !tapped {
                let button = app.buttons[id]
                if button.exists, button.isHittable {
                    button.tap()
                    tapped = true
                }
            }
            _ = chatsTab.waitForExistence(timeout: 2)
        }
        guard chatsTab.exists else {
            throw XCTSkip("The chats never appeared; unlock the app and run again.")
        }
        settle()
    }

    @MainActor
    private func chatList(_ app: XCUIApplication) {
        mark("chat list")
        tab(app, "Chats")
        app.swipeUp(velocity: .default)
        app.swipeDown(velocity: .default)
        settle()
    }

    /// Opens the first chat that is not Notes to me and scrolls through its history.
    @MainActor
    private func contactChat(_ app: XCUIApplication) {
        mark("contact chat: open")
        guard let row = chatRow(app, where: "label CONTAINS ', ' AND NOT (label BEGINSWITH 'Notes to me')") else {
            XCTFail("No contact chat in the list\n\(app.debugDescription)")
            return
        }
        row.tap()
        guard app.buttons["Back"].waitForExistence(timeout: 5) else {
            XCTFail("The contact chat did not open after tapping \(row.debugDescription)\n\(app.debugDescription)")
            return
        }
        settle()
        mark("contact chat: scroll")
        for _ in 0..<3 { app.swipeDown(velocity: .fast) }
        for _ in 0..<3 { app.swipeUp(velocity: .fast) }
        settle()
        mark("contact chat: idle")
        // Sitting in the chat untouched: anything that animates on its own shows up here.
        Thread.sleep(forTimeInterval: 5)
        mark("contact chat: back")
        app.buttons["Back"].tap()
        settle()
    }

    /// Types and sends a note to self, the one chat nobody else sees.
    @MainActor
    private func notes(_ app: XCUIApplication, round: Int) {
        mark("notes: open")
        guard let row = chatRow(app, where: "label BEGINSWITH 'Notes to me'") else {
            XCTFail("Notes to me is not in the list\n\(app.debugDescription)")
            return
        }
        row.tap()
        let field = app.textFields["Message"].exists ? app.textFields["Message"] : app.textViews["Message"]
        guard field.waitForExistence(timeout: 5) else {
            XCTFail("No message field in Notes to me")
            return
        }
        mark("notes: keyboard")
        field.tap()
        settle()
        mark("notes: type")
        field.typeText("Lag walkthrough \(round): typing a line to see how the composer keeps up.")
        mark("notes: send")
        app.buttons["Send"].tap()
        settle()
        mark("notes: back")
        app.buttons["Back"].tap()
        settle()
    }

    @MainActor
    private func tabs(_ app: XCUIApplication) {
        for name in ["Contacts", "Calls", "Settings"] {
            mark("tab: \(name)")
            tab(app, name)
            app.swipeUp(velocity: .default)
            app.swipeDown(velocity: .default)
        }
        tab(app, "Chats")
    }

    // MARK: - Helpers

    /// A row of the chat list: a full-width button between the header and the tab bar. Icons in
    /// the bar have comma labels too ("Gear Shape, Filled"), so the label alone is not enough.
    @MainActor
    private func chatRow(_ app: XCUIApplication, where format: String) -> XCUIElement? {
        let matches = app.buttons.matching(NSPredicate(format: format))
        _ = matches.firstMatch.waitForExistence(timeout: 5)
        let screen = app.frame
        return matches.allElementsBoundByIndex.first { row in
            row.exists && row.isHittable && row.frame.width > screen.width * 0.6
                && row.frame.maxY < screen.maxY - 100
        }
    }

    /// Taps a tab in the floating bar. A tab's name can also label a heading button higher up, so
    /// of the matches it takes the lowest one on screen.
    @MainActor
    private func tab(_ app: XCUIApplication, _ name: String) {
        let matches = app.buttons.matching(NSPredicate(format: "label == %@", name))
        guard matches.firstMatch.waitForExistence(timeout: 5) else { return }
        let bar = matches.allElementsBoundByIndex
            .filter { $0.exists && $0.isHittable }
            .max { $0.frame.minY < $1.frame.minY }
        bar?.tap()
        settle()
    }

    /// Lets an animation finish before the next step, so steps don't blur together in the trace.
    private func settle() {
        Thread.sleep(forTimeInterval: 1)
    }

    private func mark(_ step: String) {
        os_signpost(.event, log: signposts, name: "step", "%{public}s", step)
    }
}
