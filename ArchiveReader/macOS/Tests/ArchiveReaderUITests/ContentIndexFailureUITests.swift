import XCTest

/// W23.m9-fu3 / S-766 — render the corrupt content-index warning and exercise same-session recovery
/// in the off-screen VM on EVERY run without skipping. Seeds its own per-test scratch directory under
/// the marker-verified `AR-GUI-Fixture` root with 1 KiB of invalid SQLite bytes and cleans it up in
/// `tearDown()`, never mutating the shared fixture index.
@MainActor
final class ContentIndexFailureUITests: XCTestCase {
    private var app: XCUIApplication?
    private var scratchRoot: URL?

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
        if let scratchRoot {
            try? FileManager.default.removeItem(at: scratchRoot)
        }
        scratchRoot = nil
    }

    func testCorruptIndexWarningRetractsAfterScratchRepairAndReindex() throws {
        let fixture = try FixtureUITestCase.requireGeneratedCanonicalFixtureRoot(reason: "content index failure scratch")
        let root = fixture.appendingPathComponent("AR-ContentIndexFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        scratchRoot = root

        // Copy two scratch PDFs from the generated fixture: one whose OCR text contains "California"
        // and one without text, tagging both so unfilteredCount == 2 and "California" narrows to 1.
        let fm = FileManager.default
        let withTextSrc = fixture.appendingPathComponent("00001 IMG — Brown.pdf")
        let withoutTextSrc = fixture.appendingPathComponent("IMG_NOTEXT — Fixture.pdf")
        let withTextDst = root.appendingPathComponent("00001 IMG — Brown.pdf")
        let withoutTextDst = root.appendingPathComponent("IMG_NOTEXT — Fixture.pdf")
        try fm.copyItem(at: withTextSrc, to: withTextDst)
        try fm.copyItem(at: withoutTextSrc, to: withoutTextDst)
        try (withTextDst as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)
        try (withoutTextDst as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)

        let indexURL = root.appendingPathComponent("content-index-v2.sqlite3")
        try Data(repeating: 0x5A, count: 1024).write(to: indexURL)

        let app = XCUIApplication.archiveUITestApp()
        self.app = app
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestContentIndexPath", indexURL.path]
        app.launch()
        app.activate()

        XCTAssertTrue(app.windows["Archive Reader"].waitForExistence(timeout: 15))
        let table = app.tables["ar.table"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        waitForRows(in: table, count: 2, timeout: 15)
        let unfilteredCount = table.tableRows.count
        XCTAssertEqual(unfilteredCount, 2, "both scratch PDFs should be listed")

        let warning = app.staticTexts["ar.status.indexFailure"]
        XCTAssertTrue(warning.waitForExistence(timeout: 20),
                      "a corrupt content cache must be reported in the status bar")
        XCTAssertTrue(warning.accessibilityText.contains("Search index unavailable"), warning.accessibilityText)

        let search = app.textFields["ar.filter.ocr"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.click()
        search.typeText("California")

        let unavailable = app.descendants(matching: .any)["ar.empty.ocrSearchUnavailable"]
        let noMatches = app.descendants(matching: .any)["ar.empty.filteredOut"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 15))
        XCTAssertTrue(unavailable.accessibilityText.contains("OCR search unavailable"), unavailable.accessibilityText)
        XCTAssertTrue(unavailable.accessibilityText.contains("couldn’t open the search index"), unavailable.accessibilityText)
        XCTAssertEqual(table.tableRows.count, 0)
        XCTAssertFalse(noMatches.exists)
        XCTAssertTrue(app.buttons["ar.empty.rescan"].isEnabled)
        _ = captureScreenshot("ocr-search-unavailable")

        // Repair only the per-test scratch cache and rescan via ⌥⌘R to verify same-session recovery.
        try Data().write(to: indexURL, options: .atomic)
        app.typeKey("r", modifierFlags: [.command, .option])

        waitForRows(in: table, count: 1, timeout: 60)
        XCTAssertEqual(table.tableRows.count, 1, "the rescan must refill the repaired cache from scratch PDF text")
        XCTAssertLessThan(table.tableRows.count, unfilteredCount, "the original query should still filter the list")
        XCTAssertEqual(search.value as? String, "California")
        XCTAssertFalse(warning.exists)
        XCTAssertFalse(unavailable.exists)

        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeText("zzunmatchablefixtureword")
        XCTAssertTrue(noMatches.waitForExistence(timeout: 15))
        XCTAssertTrue(noMatches.accessibilityText.contains("No matches"), noMatches.accessibilityText)
        XCTAssertFalse(unavailable.exists)
    }

    private func waitForRows(in table: XCUIElement, count expected: Int, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while table.tableRows.count != expected, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
    }
}
