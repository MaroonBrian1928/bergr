import XCTest
/// The demo's Codex question takes a tapped answer (App Review walks through this).
final class DemoCodexQuestionTests: XCTestCase {
    @MainActor func testPickingAnAnswer() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES"]
        app.launch()
        let row = app.descendants(matching: .any)[demoRowID("t12")].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15)); row.tap()
        let opt = app.staticTexts["Shared cache"].firstMatch
        XCTAssertTrue(opt.waitForExistence(timeout: 15)); opt.tap()
        let result = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS 'Product images are cached now'")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 15), "The cache answer completes the simulated turn")
    }
}
