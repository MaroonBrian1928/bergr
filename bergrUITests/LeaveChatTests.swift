import XCTest

/// Leaving a chat always lands on the list, however it's left: never on an emptied chat page.
final class LeaveChatTests: XCTestCase {
    @MainActor
    func testLeavingAChatLandsOnTheList() throws {
        continueAfterFailure = true
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] ?? ""
        let rounds = Int(ProcessInfo.processInfo.environment["BERGR_LEAVE_ROUNDS"] ?? "") ?? 2
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES"]
        app.launch()
        let field = app.descendants(matching: .any)["reply-field"].firstMatch
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 15))

        func edge(to x: CGFloat, velocity: XCUIGestureVelocity) {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.45))
            from.press(forDuration: 0.02, thenDragTo: to, withVelocity: velocity, thenHoldForDuration: 0)
        }
        let back = app.navigationBars.buttons.element(boundBy: 0)
        let ways: [(String, () -> Void)] = [
            ("back", { _ = field.waitForExistence(timeout: 5); back.tap() }),
            ("back-at-once", { back.tap() }),
            ("keyboard-back", { _ = field.waitForExistence(timeout: 5); field.tap(); back.tap() }),
            ("swipe", { _ = field.waitForExistence(timeout: 5); edge(to: 0.9, velocity: .fast) }),
            ("swipe-slow", { _ = field.waitForExistence(timeout: 5); edge(to: 0.8, velocity: .slow) }),
            ("half-swipe-then-back", { _ = field.waitForExistence(timeout: 5); edge(to: 0.25, velocity: .slow); back.tap() }),
            ("keyboard-swipe", { _ = field.waitForExistence(timeout: 5); field.tap(); edge(to: 0.9, velocity: .fast) }),
            ("sent-then-back", { _ = field.waitForExistence(timeout: 5); field.tap(); field.typeText("ok"); app.buttons["send-button"].tap(); back.tap() }),
        ]
        for round in 0..<rounds {
            for (name, leave) in ways {
                openDemoRow("t21", in: app)
                leave()
                let landed = settings.waitForExistence(timeout: 4) && settings.isHittable
                if !landed {
                    if !folder.isEmpty {
                        try app.screenshot().pngRepresentation.write(
                            to: URL(fileURLWithPath: folder).appendingPathComponent("leave-\(name)-\(round).png"))
                    }
                    XCTFail("\(name), round \(round): not on the list")
                    app.terminate()
                    app.launch()
                    _ = settings.waitForExistence(timeout: 15)
                }
            }
        }
    }
}
