import XCTest

/// `/delegate` in a demo chat's reply field, light and dark (TEST_RUNNER_BERGR_SHOTS=<folder>).
final class DelegateShotsTests: XCTestCase {
    /// The one-time introduction, forced.
    @MainActor
    func testIntroduction() throws {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                    "-appearance", appearance, "-bergr.announceDelegate", "YES"]
            app.launch()
            let done = app.buttons["delegate-intro-done"]
            XCTAssertTrue(done.waitForExistence(timeout: 15))
            sleep(1)
            XCTAssertTrue(done.isHittable, "all of it fits")
            if let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
                try app.screenshot().pngRepresentation.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("delegate-intro-\(appearance).png"))
            }
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 5))
            app.terminate()
        }
    }

    /// A machine without templates: the introduction adds some; so does the reply bar.
    @MainActor
    func testStarterAgents() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"]
        func shot(_ app: XCUIApplication, _ name: String) throws {
            guard let folder else { return }
            try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        let app = XCUIApplication()
        let base = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES", "-bergr.demoNoTemplates", "YES"]
        app.launchArguments = base + ["-bergr.announceDelegate", "YES"]
        app.launch()
        let add = app.buttons["add-starters"]
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        sleep(1)
        XCTAssertTrue(app.buttons["delegate-intro-done"].isHittable, "all of it fits")
        try shot(app, "starters-intro")
        add.tap()
        XCTAssertTrue(app.descendants(matching: .any)["starter-result"].firstMatch.waitForExistence(timeout: 10))
        sleep(1)
        try shot(app, "starters-added")
        app.terminate()

        app.launchArguments = base
        app.launch()
        openDemoRow("t21", in: app)
        let field = app.descendants(matching: .any)["reply-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        sleep(2)
        field.tap()
        field.typeText("/delegate ")
        let starters = app.buttons["delegate-add-starters"]
        XCTAssertTrue(starters.waitForExistence(timeout: 10))
        sleep(1)
        try shot(app, "starters-bar")
        starters.tap()
        XCTAssertTrue(app.buttons["delegate-template-worker"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testDelegateFromTheReplyField() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] ?? ""
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                    "-appearance", appearance, "-delegate.template", "worker"]
            app.launch()
            func shot(_ name: String) throws {
                guard !folder.isEmpty else { return }
                try app.screenshot().pngRepresentation.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("delegate-\(name)-\(appearance).png"))
            }
            openDemoRow("t21", in: app)
            let field = app.descendants(matching: .any)["reply-field"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 15))
            sleep(2)
            field.tap()
            field.typeText("/del")
            sleep(1)
            try shot("suggest")
            field.typeText("egate")
            app.buttons["send-button"].tap()  // no task yet: only asks for it
            XCTAssertTrue(app.buttons["delegate-template-worker"].waitForExistence(timeout: 10))
            field.typeText("Review the open changes")
            XCTAssertTrue(app.descendants(matching: .any)["delegate-mode"].firstMatch.exists, "marked as Bergr's own")
            sleep(1)
            try shot("typing")
            app.buttons["send-button"].tap()
            XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 15), "it started, without a sheet")
            XCTAssertTrue(field.exists)
            try shot("started")
            app.terminate()
        }
    }
}
