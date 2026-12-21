import XCTest

/// Opening a chat (and opening it again) lands on the latest message, and stays there while the
/// snapshot, the helper's re-read and late-growing rows settle; a chat left scrolled up (in this
/// app session) opens where it was left, until something new arrives.
final class ChatOpensAtLatestTests: XCTestCase {
    private var app: XCUIApplication!
    private var jump: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'jump to latest'")).firstMatch
    }

    @MainActor
    private func launch() {
        app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-bergr.demo", "YES", "-bergr.demoChat", "YES"]
        app.launch()
    }

    @MainActor
    private func open() {
        let row = app.descendants(matching: .any)[demoRowID("t1")].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        let field = app.descendants(matching: .any)["reply-field"].firstMatch
        // A tap while the list re-sorts can miss the row (see DemoChatTests): tap again.
        sleep(1)
        for _ in 0..<3 where !field.exists {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = field.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        sleep(1)
    }

    @MainActor
    private func back() {
        if app.buttons["Hide Keyboard"].exists { app.buttons["Hide Keyboard"].tap() }
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if app.buttons["BackButton"].exists { app.buttons["BackButton"].tap() } else if back.exists { back.tap() }
        sleep(1)
    }

    /// Scrolls well up from the latest message; returns a message on screen there.
    @MainActor
    private func scrollUp() -> XCUIElement {
        let screen = app.windows.firstMatch
        for _ in 0..<6 where !jump.exists {
            screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.05, thenDragTo: screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)))
        }
        sleep(2)
        XCTAssertTrue(jump.exists, "scrolled away from the latest")
        let middle = screen.frame.midY
        let texts = app.scrollViews.firstMatch.staticTexts.allElementsBoundByIndex
        let anchor = texts.first { !$0.label.isEmpty && abs($0.frame.midY - middle) < 120 }
        XCTAssertNotNil(anchor, "a message mid-screen")
        return app.staticTexts[anchor?.label ?? ""].firstMatch
    }

    @MainActor
    func testChatOpensAtLatest() throws {
        launch()
        for round in 1...2 {
            open()
            XCTAssertFalse(jump.exists, "round \(round): opens at the latest message")
            sleep(4)
            XCTAssertFalse(jump.exists, "round \(round): still at the latest after settling")
            back()
        }
    }

    @MainActor
    func testReopensWhereItWasLeft() throws {
        launch()
        open()
        let anchor = scrollUp()
        let was = anchor.frame.midY
        back()
        open()
        sleep(3)
        XCTAssertTrue(jump.exists, "reopens scrolled up, where it was left")
        XCTAssertTrue(anchor.exists)
        XCTAssertEqual(anchor.frame.midY, was, accuracy: 60, "the same message in the same place")
        if let shots = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: shots + "/chat-reopened-up.png"))
        }
    }

    /// Back at the latest before leaving: the spot is forgotten, it opens at the latest again.
    /// (Something new arriving while away is covered by ChatReturnSpotTests: the demo's agent
    /// only answers while its chat is open.)
    @MainActor
    func testReopensAtLatestWhenLeftThere() throws {
        launch()
        open()
        _ = scrollUp()
        back()
        open()
        sleep(2)
        XCTAssertTrue(jump.exists, "reopens where it was left")
        jump.tap()
        sleep(2)
        XCTAssertFalse(jump.exists)
        back()
        open()
        sleep(3)
        XCTAssertFalse(jump.exists, "left at the latest: opens at the latest")
    }
}
