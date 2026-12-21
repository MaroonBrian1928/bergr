import XCTest

/// Opening a chat (and opening it again) lands on the latest message, and stays there while the
/// snapshot, the helper's re-read and late-growing rows settle.
final class ChatOpensAtLatestTests: XCTestCase {
    @MainActor
    func testChatOpensAtLatest() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-bergr.demo", "YES", "-bergr.demoChat", "YES"]
        app.launch()
        let jump = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'jump to latest'")).firstMatch
        for round in 1...2 {
            let row = app.descendants(matching: .any)[demoRowID("t1")].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            sleep(1)
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.descendants(matching: .any)["reply-field"].firstMatch.waitForExistence(timeout: 10))
            sleep(1)
            XCTAssertFalse(jump.exists, "round \(round): opens at the latest message")
            sleep(4)
            XCTAssertFalse(jump.exists, "round \(round): still at the latest after settling")
            if app.buttons["Hide Keyboard"].exists { app.buttons["Hide Keyboard"].tap() }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if app.buttons["BackButton"].exists { app.buttons["BackButton"].tap() } else if back.exists { back.tap() }
            sleep(1)
        }
    }
}
