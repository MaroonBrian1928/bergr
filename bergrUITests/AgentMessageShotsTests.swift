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
            _ = helper.waitForExistence(timeout: 15)
            for _ in 0..<4 where !helper.isHittable { app.swipeUp() }  // the Windows machine is last
            XCTAssertTrue(helper.waitForExistence(timeout: 5))
            helper.tap()
            XCTAssertTrue(app.descendants(matching: .any)["agent-msg-task"].firstMatch.waitForExistence(timeout: 15),
                          "the task row shows")
            XCTAssertTrue(app.descendants(matching: .any)["blocked-child-t9"].firstMatch.exists, "the blocked bar shows")
            let group = app.descendants(matching: .any)["agent-report-group"].firstMatch
            XCTAssertTrue(group.waitForExistence(timeout: 5), "the reports from t9 are grouped")
            XCTAssertTrue(app.staticTexts["reviewer · t9 · 3 reports"].exists)
            XCTAssertEqual(app.descendants(matching: .any)["agent-report-status"].firstMatch.label, "blocked", "its live status")
            // A row's identifier also lands on its parts: compare counts, not rows.
            let reports = app.descendants(matching: .any).matching(identifier: "agent-msg-report")
            let one = reports.count
            XCTAssertEqual(app.descendants(matching: .any)["agent-report-earlier"].firstMatch.label, "Show 2 earlier", "only the latest shows")
            app.descendants(matching: .any)["agent-report-earlier"].firstMatch.tap()
            XCTAssertEqual(reports.count, one * 3, "earlier ones expand")
            sleep(2)
            if let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
                try? app.screenshot().pngRepresentation.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("agent-msg-\(appearance).png"))
            }
            app.terminate()
        }
    }
}
