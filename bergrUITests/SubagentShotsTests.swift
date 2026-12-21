import XCTest

/// Sub-agents of a followed chat: under the agent on the Agents screen and their own thread, light
/// and dark (TEST_RUNNER_BERGR_SHOTS=<folder>). The demo's sub-agents finish within a minute or so,
/// so each launch goes straight to what it checks.
final class SubagentShotsTests: XCTestCase {
    @MainActor
    private func launch(_ appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                "-appearance", appearance]
        app.launch()
        return app
    }

    @MainActor
    private func openUpgradeChat(_ app: XCUIApplication) -> XCUIElement {
        let row = app.descendants(matching: .any)[demoRowID("t11")].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let line = app.descendants(matching: .any)["subagent-line-demo-c-s1"].firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 15), "the sub-agent shows in the chat")
        return line
    }

    @MainActor
    private func expectThread(_ app: XCUIApplication, _ why: String) {
        XCTAssertTrue(app.descendants(matching: .any)["subagent-thread"].firstMatch.waitForExistence(timeout: 10), why)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "extensions against version 18"))
            .firstMatch.waitForExistence(timeout: 5), "its own task shows")
    }

    @MainActor
    func testSubagentRowsAndThread() throws {
        for appearance in ["light", "dark"] {
            let app = launch(appearance)
            _ = openUpgradeChat(app)
            // Back at once: following the chat is what lists its sub-agents.
            app.navigationBars.buttons.firstMatch.tap()
            let sub = app.descendants(matching: .any)["subagent-demo-c-s1"].firstMatch
            XCTAssertTrue(sub.waitForExistence(timeout: 10), "the followed chat's sub-agent shows under its agent")
            app.swipeUp()  // clear of the search bar
            sleep(1)
            shot(app, "subagent-agents-\(appearance)")
            sub.tap()
            expectThread(app, "the overview row opens its thread")
            sleep(1)
            shot(app, "subagent-thread-\(appearance)")
            app.terminate()
        }
    }

    @MainActor
    func testChatSubagentLineOpensThread() throws {
        let app = launch("light")
        let line = openUpgradeChat(app)
        sleep(2)  // the chat settles at its latest message
        line.tap()
        expectThread(app, "the chat's sub-agent line opens its thread")
        app.terminate()
    }

    /// The chat's working block with its helper and running sub-agents, light and dark.
    @MainActor
    func testChatWorkingBlockShots() throws {
        for appearance in ["light", "dark"] {
            let app = launch(appearance)
            _ = openUpgradeChat(app)
            sleep(2)  // the chat settles at its latest message
            shot(app, "subagent-chat-working-\(appearance)")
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
