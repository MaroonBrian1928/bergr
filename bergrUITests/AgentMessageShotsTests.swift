import XCTest

/// Messages between agents (hc) in a demo helper's chat, light and dark (TEST_RUNNER_BERGR_SHOTS=<folder>).
final class AgentMessageShotsTests: XCTestCase {
    @MainActor
    func testAgentMessageRows() throws {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                    "-appearance", appearance, "-bergr.demoAgentMessages", "YES"]
            app.launch()
            let helper = app.descendants(matching: .any)[demoRowID("t21")].firstMatch
            XCTAssertTrue(helper.waitForExistence(timeout: 15))
            helper.tap()
            XCTAssertTrue(app.descendants(matching: .any)["agent-msg-task"].firstMatch.waitForExistence(timeout: 15),
                          "the task row shows")
            XCTAssertTrue(app.descendants(matching: .any)["blocked-child-t9"].firstMatch.exists, "the blocked bar shows")
            sleep(2)
            if let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
                try? app.screenshot().pngRepresentation.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("agent-msg-\(appearance).png"))
            }
            app.terminate()
        }
    }
}
