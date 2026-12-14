import XCTest

/// Scrolls through the Wrapped story (`BERGR_WRAPPED_JSON` from the test runner's environment),
/// for recording the transitions. Skips without it.
final class WrappedScrollTests: XCTestCase {
    @MainActor func testScrollThrough() throws {
        let env = ProcessInfo.processInfo.environment
        guard let json = env["BERGR_WRAPPED_JSON"] else { throw XCTSkip("no BERGR_WRAPPED_JSON") }
        let app = XCUIApplication()
        app.launchArguments = ["-bergr.wrappedPreview", "YES"]
        app.launchEnvironment["BERGR_WRAPPED_JSON"] = json
        if let themes = env["BERGR_WRAPPED_THEMES"] { app.launchEnvironment["BERGR_WRAPPED_THEMES"] = themes }
        app.launch()
        sleep(3)
        let window = app.windows.firstMatch
        for _ in 0..<16 {
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 600, thenHoldForDuration: 0)
            sleep(2)
        }
    }
}
