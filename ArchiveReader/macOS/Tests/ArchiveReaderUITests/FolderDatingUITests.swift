import XCTest
import AppKit

/// W52.reader-s723-in-app-check (S-726): a folder date confirmed in the Inspector dates a large folder as a background
/// batch, with its progress and Cancel in the status bar, and Edit ▸ Undo takes back exactly what was written. On a
/// scratch corpus built here.
@MainActor
final class FolderDatingUITests: XCTestCase {
    private static let count = 3_000
    private var scratch: URL!
    private var corpus: URL!
    private var folder: URL!
    private var app: XCUIApplication?

    override func setUp() async throws {
        continueAfterFailure = false
        scratch = try WarmStartUITests.makeScratchDirectory(prefix: "AR-FolderDating")
        corpus = scratch.appendingPathComponent("corpus", isDirectory: true)
        folder = corpus.appendingPathComponent("Box 3", isDirectory: true)
        let suite = folder.appendingPathComponent(".archivesuite", isDirectory: true)
        try FileManager.default.createDirectory(at: suite, withIntermediateDirectories: true)
        let page = try Self.blankPDF()
        for i in 1...Self.count {
            let url = folder.appendingPathComponent(Self.name(i))
            try page.write(to: url)
            try (url as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)
        }
        // One folder run over every file, with a date already the user's, so the Inspector's Date row has its Edit menu.
        try Data((#"{"schemaVersion":1,"runs":[{"start":"doc-0001.pdf","level":"folder","#
                  + #""fields":{"date":{"value":"1940","source":"user"}}}]}"#).utf8)
            .write(to: suite.appendingPathComponent("containers.json"))
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private static func name(_ i: Int) -> String { String(format: "doc-%04d.pdf", i) }

    private static func blankPDF() throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 260)
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 20, y: 200, width: 120, height: 10))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// How many documents carry `tag` on disk. A fresh URL each time: a reused one keeps its first answer.
    private func tagged(_ tag: String) throws -> Int {
        try (1...Self.count).reduce(0) { n, i in
            let url = URL(fileURLWithPath: folder.appendingPathComponent(Self.name(i)).path)
            return n + ((try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []).contains(tag) ? 1 : 0)
        }
    }

    /// The status line with its counts ungrouped ("3,000" as "3000").
    private func plain(_ text: String) -> String { text.replacingOccurrences(of: ",", with: "") }

    private func waitForStatus(_ text: String, in app: XCUIApplication, timeout: TimeInterval = 120) -> String {
        let status = app.staticTexts["ar.status.message"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var last = ""
        repeat {
            if status.exists { last = plain(status.accessibilityText) }
            if last.contains(text) { return last }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        XCTFail("the status line should say “\(text)”; it says “\(last)”")
        return last
    }

    /// Changes the folder's date in the Inspector and answers the offer to date its documents, with `answer` or yes.
    private func dateFolder(_ date: String, offering title: String, answer: String? = nil, in app: XCUIApplication) {
        app.openReaderInspectorSection("ar.inspector.container")
        let edit = app.descendants(matching: .any)["ar.container.date.edit"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 15), "the folder's date has an Edit menu")
        let inspector = app.scrollViews.containing(.any, identifier: "ar.container.date.edit").firstMatch
        var tries = 0
        while inspector.exists, !inspector.frame.insetBy(dx: 0, dy: 8).contains(edit.frame), tries < 30 {
            inspector.scroll(byDeltaX: 0, deltaY: -120)
            tries += 1
        }
        edit.click()
        let change = app.menuItems["Change…"].firstMatch
        XCTAssertTrue(change.waitForExistence(timeout: 5))
        change.click()
        let field = app.textFields["ar.container.date.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(date + "\r")
        let confirm = app.buttons[title].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 60), "the offer “\(title)”")
        _ = captureScreenshot("folder-dating-offer-\(date)")
        (answer.map { app.buttons[$0].firstMatch } ?? confirm).click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10), "the offer closes")
    }

    private func undo(in app: XCUIApplication) {
        let menu = app.menuBars.menuBarItems["Edit"]
        menu.click()
        let item = menu.menuItems["Undo Tag Change"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        XCTAssertTrue(item.isEnabled, "the dating is one undo step")
        item.click()
    }

    func testDatingALargeFolderShowsProgressCancelsAndUndoes() throws {
        let app = XCUIApplication.archiveUITestApp()   // never a bare init — see UITestLaunch
        app.launchArguments += ["-ARUITestRootPath", corpus.path]
        app.launch()
        app.activate()
        self.app = app

        // One row in the list keeps each accessibility snapshot quick enough to catch the batch; the dating covers the
        // folder's run whatever the list shows.
        let filter = app.textFields["ar.filter.name"].firstMatch
        XCTAssertTrue(filter.waitForExistence(timeout: 30))
        filter.click()
        filter.typeText("doc-0002")
        let rows = app.tables["ar.table"].tableRows
        let deadline = Date().addingTimeInterval(30)
        while rows.count != 1, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        XCTAssertEqual(rows.count, 1)
        rows.element(boundBy: 0).click()
        if !app.buttons["ar.tagEditor.done"].exists { app.typeKey("i", modifierFlags: [.command, .option]) }

        // Declined: nothing is dated, and the next date is offered as usual.
        dateFolder("1965", offering: "Date \(Self.count) Documents", answer: "Not Now", in: app)
        XCTAssertFalse(app.buttons["ar.status.tagBatchCancel"].exists)
        XCTAssertEqual(try tagged("1965"), 0)

        // Cancelled partway: what was written stays, as one undo step.
        dateFolder("1966", offering: "Date \(Self.count) Documents", in: app)
        let cancel = app.buttons["ar.status.tagBatchCancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 30), "a large folder's dating can be cancelled")
        let progress = plain(app.staticTexts["ar.status.tagBatch"].firstMatch.accessibilityText)
        cancel.click()
        XCTAssertTrue(progress.contains("Dating \(Self.count) documents: "), progress)
        XCTAssertTrue(progress.contains(" of \(Self.count)"), progress)
        let cancelled = waitForStatus("left unchanged", in: app)
        let dated = try tagged("1966")
        XCTAssertGreaterThan(dated, 0, cancelled)
        XCTAssertLessThan(dated, Self.count, cancelled)
        XCTAssertTrue(cancelled.contains("Dated \(dated) document"), "\(dated) on disk: \(cancelled)")
        XCTAssertTrue(cancelled.contains("Cancelled; \(Self.count - dated) file"), cancelled)
        XCTAssertFalse(cancel.exists, "the progress and Cancel are gone")
        _ = captureScreenshot("folder-dating-cancelled")

        undo(in: app)
        _ = waitForStatus("Undid \(dated) change", in: app)
        XCTAssertEqual(try tagged("1966"), 0, "undo takes back every date the cancelled batch wrote")
        XCTAssertEqual(try tagged("Unread"), Self.count, "no other tag is touched")

        // Left to finish: every document is dated, and one Undo clears them all.
        dateFolder("1967", offering: "Date \(Self.count) Documents", in: app)
        XCTAssertTrue(app.progressIndicators["ar.status.tagBatchProgress"].firstMatch.waitForExistence(timeout: 30),
                      "a real progress bar")
        _ = captureScreenshot("folder-dating-progress")
        _ = waitForStatus("Dated \(Self.count) documents 1967 from the folder", in: app)
        XCTAssertEqual(try tagged("1967"), Self.count)
        undo(in: app)
        _ = waitForStatus("Undid \(Self.count) change", in: app)
        XCTAssertEqual(try tagged("1967"), 0)
        XCTAssertEqual(try tagged("Unread"), Self.count)
        _ = captureScreenshot("folder-dating-undone")
    }
}
