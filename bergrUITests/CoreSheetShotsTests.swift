import XCTest

/// The one herdr-core update sheet with three machines, before and during Update All, light and dark
/// (TEST_RUNNER_BERGR_SHOTS=<folder>).
final class CoreSheetShotsTests: XCTestCase {
    @MainActor
    func testCoreSheet() throws {
        let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] ?? ""
        try XCTSkipIf(folder.isEmpty, "BERGR_SHOTS not set")
        for appearance in ["light", "dark"] {
            for mode in ["choose", "run"] {
                let app = XCUIApplication()
                app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-bergr.demo", "YES",
                                        "-appearance", appearance, "-bergr.coreSheet", mode]
                app.launch()
                XCTAssertTrue(app.descendants(matching: .any)["core-row-laptop"].firstMatch.waitForExistence(timeout: 15))
                sleep(1)
                try app.screenshot().pngRepresentation.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("core-sheet-\(mode)-\(appearance).png"))
                app.terminate()
            }
        }
    }
}
