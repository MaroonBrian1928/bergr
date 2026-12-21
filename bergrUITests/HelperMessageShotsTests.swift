import XCTest

/// The "Message helper" sheet from a helper row's menu, light and dark (TEST_RUNNER_BERGR_SHOTS).
final class HelperMessageShotsTests: XCTestCase {
    @MainActor
    func testHelperMessageSheet() throws {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                    "-appearance", appearance, "-bergr.demoAgentHelper", "YES"]
            app.launch()
            let helper = app.descendants(matching: .any)["helper-t6"].firstMatch
            XCTAssertTrue(helper.waitForExistence(timeout: 15))
            helper.press(forDuration: 1.2)
            let message = app.buttons["Message"].firstMatch
            XCTAssertTrue(message.waitForExistence(timeout: 5))
            message.tap()
            XCTAssertTrue(app.descendants(matching: .any)["helper-message-field"].firstMatch.waitForExistence(timeout: 5))
            app.descendants(matching: .any)["helper-message-field"].firstMatch.typeText("Run the tests again")
            // An idle agent: ready to send.
            XCTAssertTrue(app.buttons["helper-message-send"].isEnabled)
            sleep(1)
            if let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
                try? app.screenshot().pngRepresentation.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("helper-message-\(appearance).png"))
            }
            app.terminate()
        }
    }
}
