import XCTest

/// The real chat over the demo machine's fake agent: open it, keyboard up, send, wait for the
/// answer. Run while recording the simulator to see how things move.
final class DemoChatTests: XCTestCase {
    @MainActor
    func testSendAndReceive() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-bergr.demo", "YES", "-bergr.demoChat", "YES"]
        app.launch()
        let row = app.descendants(matching: .any)[demoRowID("t1")].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        let field = app.descendants(matching: .any)["reply-field"].firstMatch
        // The list still re-sorts as the demo's agents connect (rows glide to new places): a tap
        // in that moment can miss the row and the chat never opens. Tap again until it does.
        for _ in 0..<3 where !field.exists {
            row.tap()
            _ = field.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the chat's reply box shows")
        sleep(3)
        field.tap()
        sleep(4) // keyboard up, nothing touched: the list must hold still
        field.typeText("check the deploy")
        app.buttons["send-button"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'roll gamma forward now'")).firstMatch
            .waitForExistence(timeout: 15), "the fake agent answers")
        sleep(6) // after the answer, still nothing touched
    }
}
