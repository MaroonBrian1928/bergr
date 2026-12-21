import XCTest

/// Terminals an agent started, under it on the Agents screen and in its chat, light and dark
/// (TEST_RUNNER_BERGR_SHOTS=<folder>).
final class HelperShotsTests: XCTestCase {
    @MainActor
    func testHelpersUnderParent() throws {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                    "-appearance", appearance]
            app.launch()
            let helper = app.descendants(matching: .any)["helper-t2"].firstMatch
            XCTAssertTrue(helper.waitForExistence(timeout: 15), "the helper shows under its agent")
            sleep(1)
            shot(app, "helpers-agents-\(appearance)")
            app.descendants(matching: .any)[demoRowID("t1")].firstMatch.tap()
            XCTAssertTrue(app.descendants(matching: .any)["helper-t2"].firstMatch.waitForExistence(timeout: 15),
                          "the helper shows in the parent's chat")
            sleep(2)
            shot(app, "helpers-chat-\(appearance)")
            app.terminate()
        }
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let screenshot = app.screenshot()
        if let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
            try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
    }
}
