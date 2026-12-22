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
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == 'delegate-mode' AND label CONTAINS 'worker'")).firstMatch.waitForExistence(timeout: 10))
    }

    /// The chat's ⋯ menu (a UIKit button, see StableMenuButton): its rows do what they say.
    @MainActor
    func testMoreMenu() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"]
        func shot(_ app: XCUIApplication, _ name: String) throws {
            guard let folder else { return }
            try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES"]
        app.launch()
        openDemoRow("t21", in: app)
        let more = app.buttons["More"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        sleep(2)
        try shot(app, "more-bar")
        more.tap()
        XCTAssertTrue(app.buttons["Restart"].waitForExistence(timeout: 5))
        try shot(app, "more-open")
        app.buttons["Share Conversation…"].tap()
        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "the share sheet")
        sleep(1)
        try shot(app, "more-share")
        app.terminate()

        app.launch()
        openDemoRow("t21", in: app)
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Permissions'")).firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Accept edits'")).firstMatch.waitForExistence(timeout: 5))
        try shot(app, "more-permissions")
        app.terminate()

        app.launch()
        openDemoRow("t21", in: app)
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        app.buttons["Start Agent…"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == 'delegate-mode' AND label CONTAINS 'worker'")).firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testEndDelegatedSwitch() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"]
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES", "-bergr.announceDelegate", "YES"]
        app.launch()
        let toggle = app.switches["end-delegated"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 15))
        sleep(1)
        XCTAssertTrue(app.buttons["delegate-intro-done"].isHittable, "all of it fits")
        let before = toggle.value as? String
        toggle.switches.firstMatch.tap()
        XCTAssertNotEqual(toggle.value as? String, before)
        let set = toggle.value as? String
        if let folder { try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("end-intro.png")) }
        app.buttons["delegate-intro-done"].tap()
        app.buttons["Settings"].firstMatch.tap()
        let inSettings = app.switches["end-delegated"].firstMatch
        for _ in 0..<5 where !(inSettings.exists && inSettings.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertEqual(inSettings.value as? String, set, "the same setting")
        if let folder { try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("end-settings.png")) }
        inSettings.switches.firstMatch.tap()
        XCTAssertEqual(inSettings.value as? String, before)
    }

    @MainActor
    func testDelegateFromTheReplyField() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] ?? ""
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                    "-appearance", appearance, "-delegate.template", "worker",
                                    // A look with a gradient: what floats over the chat must stay readable.
                                    "-theme.light", "miami-light", "-theme.dark", "miami"]
            app.launch()
            // The choice is remembered: back to the default for the next run.
            defer {
                app.launch()
                openDemoRow("t21", in: app)
                let field = app.descendants(matching: .any)["reply-field"].firstMatch
                if field.waitForExistence(timeout: 15) {
                    field.tap(); field.typeText("/delegate ")
                    let menu = app.buttons["delegate-mode"].firstMatch
                    if menu.waitForExistence(timeout: 10), !menu.label.contains("via") {
                        menu.tap()
                        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Brief Through'")).firstMatch.tap()
                    }
                }
                app.terminate()
            }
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
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == 'delegate-mode' AND label CONTAINS 'worker'")).firstMatch.waitForExistence(timeout: 10))
            field.typeText("Review the open changes")
            XCTAssertTrue(app.descendants(matching: .any)["delegate-mode"].firstMatch.exists, "marked as Bergr's own")
            sleep(1)
            try shot("typing")
            // Through the chat's agent (the default): it gets the task and how to brief a helper.
            app.buttons["send-button"].tap()
            let asked = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '/delegate Review the open'")).firstMatch
            XCTAssertTrue(asked.waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["Open"].exists, "nothing started by Bergr")
            sleep(1)
            try shot("through")
            // Directly: Bergr starts it.
            field.tap()
            field.typeText("/delegate Review the open changes")
            app.buttons["delegate-mode"].firstMatch.tap()
            let through = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Brief Through'")).firstMatch
            XCTAssertTrue(through.waitForExistence(timeout: 5))
            sleep(1)
            try shot("menu")
            through.tap()
            sleep(1)
            XCTAssertFalse(app.buttons["delegate-mode"].firstMatch.label.contains("via"))
            try shot("direct")
            app.buttons["send-button"].tap()
            XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 15), "it started, without a sheet")
            XCTAssertTrue(field.exists)
            try shot("started")
            app.terminate()
        }
    }
}
