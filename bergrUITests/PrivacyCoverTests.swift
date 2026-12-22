import XCTest

/// Screenshots for a look: the app switcher must show Bergr covered, and coming back must uncover it.
final class PrivacyCoverTests: XCTestCase {
    @MainActor
    func testAppSwitcherIsCovered() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] ?? ""
        try XCTSkipIf(folder.isEmpty, "Set TEST_RUNNER_BERGR_SHOTS")
        func shot(_ name: String) throws {
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(folder)/cover-\(name).png"))
        }
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 15))
        openDemoRow("t21", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["reply-field"].firstMatch.waitForExistence(timeout: 10))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func switcher() {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999))
                .press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)),
                       withVelocity: .slow, thenHoldForDuration: 1)
        }
        // Left for the Home Screen at once: the saved picture is what the switcher shows.
        XCUIDevice.shared.press(.home)
        sleep(2)
        switcher()
        sleep(1)
        try shot("switcher-after-home")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        sleep(2)
        try shot("back")
        switcher()
        sleep(2)
        try shot("switcher-direct")
    }
}
