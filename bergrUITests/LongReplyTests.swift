import XCTest

/// A long reply arriving while the chat follows its end: record the simulator to see where the
/// list lands and how the words come in.
final class LongReplyTests: XCTestCase {
    @MainActor
    func testLongReplyArrives() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-bergr.demo", "YES", "-bergr.demoChat", "YES"]
        app.launch()
        let row = app.staticTexts["Add a dark mode toggle"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let field = app.descendants(matching: .any)["reply-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        sleep(2)
        field.tap()
        field.typeText("check the deploy, long")
        app.buttons["send-button"].tap()
        if let dir = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
            for i in 1...4 {
                sleep(1)
                try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("working-\(i).png"))
            }
        }
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'roll `gamma` forward now' OR label CONTAINS 'roll gamma forward now'")).firstMatch
            .waitForExistence(timeout: 30), "the fake agent answers")
        sleep(2)
        if let dir = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("long-reply.png"))
        }
        sleep(3)
    }

    /// The same, but away from the app while the answer comes: it lands on coming back.
    @MainActor
    func testLongReplyWhileAway() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-bergr.demo", "YES", "-bergr.demoChat", "YES"]
        app.launch()
        let row = app.staticTexts["Add a dark mode toggle"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let field = app.descendants(matching: .any)["reply-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        sleep(2)
        field.tap()
        field.typeText("check the deploy, long")
        app.buttons["send-button"].tap()
        sleep(3)
        XCUIDevice.shared.press(.home)
        sleep(20)
        app.activate()
        sleep(4)
        let texts = app.staticTexts.allElementsBoundByIndex.prefix(60).map { "\($0.frame.minY.rounded()) \($0.label.prefix(40))" }
        print("PROBE texts:\n" + texts.joined(separator: "\n"))
        // Something of the conversation shows, not an empty list scrolled past its end.
        XCTAssertTrue(app.staticTexts["Plan"].firstMatch.isHittable || app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Dark mode toggle is ready'")).firstMatch.isHittable,
                      "the chat shows its latest messages after coming back")
    }
}
