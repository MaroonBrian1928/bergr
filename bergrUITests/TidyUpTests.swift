import XCTest

/// Closes idle demo chats, keeps one, and opens a closed one again (TEST_RUNNER_BERGR_SHOTS=<folder>).
final class TidyUpTests: XCTestCase {
    @MainActor
    func testCloseAndReopen() throws {
        continueAfterFailure = false
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            func shot(_ name: String) throws {
                guard let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] else { return }
                try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(folder)/tidy-\(name)-\(appearance).png"))
            }
            app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                   "-appearance", appearance, "-bergr.demoTidy", "YES"]
            app.launch()
            app.buttons["Settings"].firstMatch.tap()
            let tidy = app.buttons["tidy-up"].firstMatch
            for _ in 0..<8 where !(tidy.exists && tidy.isHittable) { app.swipeUp() }
            try shot("settings")
            tidy.tap()
            let go = app.buttons["tidy-go"]
            XCTAssertTrue(app.buttons["tidy-row"].firstMatch.waitForExistence(timeout: 10))
            XCTAssertEqual(go.label, "Close 4 Chats")
            sleep(1)
            try shot("sheet")
            app.buttons.matching(identifier: "tidy-row").element(boundBy: 1).tap()
            XCTAssertEqual(go.label, "Close 3 Chats")
            app.switches["tidy-automatic"].switches.firstMatch.tap()
            try shot("picked")
            go.tap()
            XCTAssertTrue(app.staticTexts["Closed chats are at the end of the Agents list. Tap one to open it again."].waitForExistence(timeout: 10))
            try shot("done")
            go.tap()
            XCTAssertTrue(go.waitForNonExistence(timeout: 5))
            let doneButton = app.buttons["Done"].firstMatch
            if doneButton.exists { doneButton.tap() } else { app.navigationBars.buttons.firstMatch.tap() }
            let closed = app.buttons["show-closed"].firstMatch
            for _ in 0..<8 where !(closed.exists && closed.isHittable) { app.swipeUp() }
            XCTAssertEqual(closed.label, "Show 3 closed")
            closed.tap()
            app.swipeUp()
            sleep(1)
            try shot("list")
            app.buttons["closed-chat"].firstMatch.tap()
            XCTAssertTrue(app.descendants(matching: .any)["reply-field"].firstMatch.waitForExistence(timeout: 10))
            app.terminate()
        }
    }
}
