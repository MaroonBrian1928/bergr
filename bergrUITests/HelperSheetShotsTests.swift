import XCTest

/// The one helper-update sheet with three machines, before and during Update All, light and dark
/// (TEST_RUNNER_BERGR_SHOTS=<folder>).
final class HelperSheetShotsTests: XCTestCase {
    @MainActor
    func testHelperSheet() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] ?? ""
        try XCTSkipIf(folder.isEmpty, "BERGR_SHOTS not set")
        for appearance in ["light", "dark"] {
            for mode in ["choose", "run"] {
                let app = XCUIApplication()
                app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                        "-appearance", appearance, "-bergr.helperSheet", mode]
                app.launch()
                XCTAssertTrue(app.descendants(matching: .any)["helper-row-laptop"].firstMatch.waitForExistence(timeout: 15))
                sleep(1)
                try app.screenshot().pngRepresentation.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("helper-sheet-\(mode)-\(appearance).png"))
                let end = app.switches["end-delegated"].firstMatch
                XCTAssertTrue(end.waitForExistence(timeout: 5) && end.isHittable, "in view without scrolling")
                if mode == "choose" {
                    let before = end.value as? String
                    end.switches.firstMatch.tap()
                    XCTAssertNotEqual(end.value as? String, before)
                    sleep(1)
                    try app.screenshot().pngRepresentation.write(
                        to: URL(fileURLWithPath: folder).appendingPathComponent("helper-sheet-on-\(appearance).png"))
                    end.switches.firstMatch.tap()
                }
                app.terminate()
            }
        }
    }
}
