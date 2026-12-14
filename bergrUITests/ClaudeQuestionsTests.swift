import XCTest

/// Two of Claude's questions, the second tapped right after the first while the terminal is still
/// moving on: both answers must reach it, in order, and get submitted.
final class ClaudeQuestionsTests: XCTestCase {
    @MainActor func testQuickTapsOnTwoQuestionsBothArrive() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-bergr.chatPreview", "YES", "-bergr.chatPreviewLive", "YES",
                               "-bergr.previewClaudeQuestions", "YES"]
        app.launch()
        let printed = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Printed year-in-review'")).firstMatch
        XCTAssertTrue(printed.waitForExistence(timeout: 15))
        printed.tap()
        let quote = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Yes, quote me'")).firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 5))
        quote.tap()
        let sent = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Answers sent: Printed year-in-review · Yes, quote me'")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 10), "the terminal never got both answers")
        if let directory = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
            try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("claude-questions.png"))
        }
    }
}
