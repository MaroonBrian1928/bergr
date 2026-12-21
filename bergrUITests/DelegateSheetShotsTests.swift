import XCTest

/// The Start Agent (/delegate) sheet in a demo chat, light and dark (TEST_RUNNER_BERGR_SHOTS=<folder>).
final class DelegateSheetShotsTests: XCTestCase {
    @MainActor
    func testDelegateSheet() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] ?? ""
        try XCTSkipIf(folder.isEmpty, "BERGR_SHOTS not set")
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                    "-appearance", appearance, "-bergr.delegateSheet", "YES"]
            app.launch()
            let chat = app.descendants(matching: .any)[demoRowID("t21")].firstMatch
            XCTAssertTrue(chat.waitForExistence(timeout: 15))
            chat.tap()
            XCTAssertTrue(app.descendants(matching: .any)["delegate-task"].firstMatch.waitForExistence(timeout: 15))
            sleep(2)
            try app.screenshot().pngRepresentation.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("delegate-sheet-\(appearance).png"))
            app.terminate()
        }
    }
}
