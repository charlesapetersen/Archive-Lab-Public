import CoreGraphics
import PDFKit
import XCTest

@MainActor
final class ManualReviewUITests: XCTestCase {
    func testFolderReviewIncludesAnUntaggedPDFAndResumesItsCard() throws {
        continueAfterFailure = false
        let fixture = try FixtureUITestCase.requireGeneratedCanonicalFixtureRoot(reason: "manual review scratch")
        let root = fixture.appendingPathComponent("Review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("01 untagged.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = try XCTUnwrap(CGContext(source as CFURL, mediaBox: &mediaBox, nil))
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 30, y: 40, width: 140, height: 170))
        context.endPDFPage()
        context.closePDF()
        let original = try Data(contentsOf: source)

        let exportScratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManualReviewExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportScratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: exportScratch) }

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path]
        defer { app.terminate() }
        app.launch()
        func review() {
            let menu = app.menuBars.menuBarItems["File"]
            XCTAssertTrue(menu.waitForExistence(timeout: 12))
            app.activate()
            menu.click()
            let command = menu.menuItems["Review Documents…"]
            XCTAssertTrue(command.waitForExistence(timeout: 6))
            command.click()
        }
        review()
        let folder = app.buttons["manualReview.fromFolder"]
        XCTAssertTrue(folder.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(folder.label.contains("(1)"))
        folder.click()
        let start = app.buttons["manualReview.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 12), app.debugDescription)
        start.click()
        app.buttons["manualReview.end"].click()
        let title = app.textFields["manualReview.field.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        title.click()
        title.typeText("Housing report")
        // Quit as a user does (S-094). AppKit refuses ⌘Q while the review sheet is open, so it is closed first, which
        // saves the edit still in its debounce. `terminate()` kills the app, which no save can outrun, so the edit
        // was lost whenever the kill came within 250 ms of the last keystroke.
        app.buttons.matching(NSPredicate(format: "label == 'Close'")).firstMatch.click()
        XCTAssertTrue(title.waitForNonExistence(timeout: 10), app.debugDescription)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), app.debugDescription)
        app.launch()
        review()
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", root.lastPathComponent + " ·")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 12), app.debugDescription)
        resume.click()
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        XCTAssertEqual(title.value as? String, "Housing report")
        _ = captureScreenshot("manual-review-reader-resumed-card")
        let subject = app.textFields["manualReview.subject"].firstMatch
        XCTAssertTrue(subject.waitForExistence(timeout: 8))
        subject.click()
        subject.typeText("Read,")
        waitFor { subject.value as? String == "Read" }
        XCTAssertTrue(app.staticTexts["“Read” is reserved for archive metadata."].waitForExistence(timeout: 8))
        _ = captureScreenshot("manual-review-reader-rejected-subject")
        app.buttons["manualReview.saveCard"].click()
        XCTAssertTrue(subject.exists, "An invalid subject must keep the card open")
        subject.click()
        subject.typeKey("a", modifierFlags: .command)
        subject.typeText("Housing,")
        XCTAssertTrue(app.buttons["Remove Housing"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["manualReview.saveCard"].click()
        let exportButton = app.buttons["Export Reviewed Copies…"]
        XCTAssertTrue(exportButton.wait(for: \.isEnabled, toEqual: true, timeout: 8), app.debugDescription)

        // S-766: Exercise "Export Reviewed Copies…" into a scratch folder outside the archive and verify
        // both the exported PDF and parsed catalogue JSON while source bytes remain untouched.
        exportButton.click()
        let chooseExport = app.buttons["Choose Export Folder"].firstMatch
        XCTAssertTrue(chooseExport.waitForExistence(timeout: 10), app.debugDescription)
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(exportScratch.path)
        app.typeKey(.return, modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(chooseExport.isEnabled)
        chooseExport.click()
        XCTAssertTrue(chooseExport.waitForNonExistence(timeout: 8))
        let exportConfirm = app.buttons["Confirm"].firstMatch
        XCTAssertTrue(exportConfirm.waitForExistence(timeout: 12), app.debugDescription)
        exportConfirm.click()
        XCTAssertTrue(exportConfirm.waitForNonExistence(timeout: 12), app.debugDescription)
        waitFor {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: exportScratch.path)) ?? []
            return entries.contains { $0.hasPrefix("Reviewed documents ") }
        }
        let exportedFolderName = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(atPath: exportScratch.path).first { $0.hasPrefix("Reviewed documents ") }
        )
        let exportedFolder = exportScratch.appendingPathComponent(exportedFolderName, isDirectory: true)
        let exportedPDF = exportedFolder.appendingPathComponent(exportedFolderName + ".pdf")
        let exportedCatalogue = exportedFolder.appendingPathComponent(exportedFolderName + ".pdf.archivesuite.json")
        XCTAssertEqual(try XCTUnwrap(PDFDocument(url: exportedPDF)).pageCount, 1)
        let exportedRecord = try parseCatalogueDocumentFields(at: exportedCatalogue)
        XCTAssertEqual(exportedRecord.title, "Housing report")
        XCTAssertEqual(exportedRecord.subjects, ["Housing"])
        XCTAssertEqual(try Data(contentsOf: source), original, "exporting reviewed copies must leave source PDF untouched")

        app.buttons["Save Changes to Existing Files…"].click()
        let confirm = app.buttons["Confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertFalse((try source.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []).contains("Housing"))
        confirm.click()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let tags = try URL(fileURLWithPath: source.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
            if tags.contains("Housing") { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertTrue((try URL(fileURLWithPath: source.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []).contains("Housing"))
        XCTAssertEqual(try Data(contentsOf: source), original)
        let fields = root.appendingPathComponent(".archivesuite/item-fields.json")
        waitFor { (try? self.parsedItemField(at: fields, fileName: "01 untagged.pdf", key: "title")) == "Housing report" }
        XCTAssertEqual(try parsedItemField(at: fields, fileName: "01 untagged.pdf", key: "title"), "Housing report")

        app.buttons["Close"].firstMatch.click()
        XCTAssertTrue(title.waitForNonExistence(timeout: 10))
        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        let undo = edit.menuItems["Undo Reviewed Item Fields"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), app.debugDescription)
        undo.click()
        waitFor {
            (try? self.parsedItemField(at: fields, fileName: "01 untagged.pdf", key: "title")) == .some(nil)
        }
        XCTAssertNil(try parsedItemField(at: fields, fileName: "01 untagged.pdf", key: "title"))
        XCTAssertTrue((try URL(fileURLWithPath: source.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []).contains("Housing"))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testCatalogueSplitSaveUsesOneOwnerAndKeepsTheMember() throws {
        continueAfterFailure = false
        let fixture = try FixtureUITestCase.requireGeneratedCanonicalFixtureRoot(reason: "catalogue split-save scratch")
        let root = fixture.appendingPathComponent("Adopted-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID()
        let document = UUID()
        let first = try cataloguePDF("01 owner", root: root, file: owner, owner: owner, document: document)
        let second = try cataloguePDF("02 member", root: root, file: UUID(), owner: owner, document: document)
        let firstBytes = try Data(contentsOf: first.pdf)
        let secondBytes = try Data(contentsOf: second.pdf)
        let untouched = try Data(contentsOf: second.catalogue)
        let before = try Data(contentsOf: first.catalogue)

        let exportScratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManualReviewExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportScratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: exportScratch) }

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        defer { app.terminate() }
        app.launch()
        app.activate()
        XCTAssertTrue(app.tables["ar.table"].tableRows.firstMatch.waitForExistence(timeout: 25), app.debugDescription)
        let file = app.menuBars.menuBarItems["File"]
        file.click()
        file.menuItems["Review Documents…"].click()
        let begin = app.buttons["manualReview.fromFolder"]
        XCTAssertTrue(begin.waitForExistence(timeout: 12), app.debugDescription)
        begin.click()
        let start = app.buttons["manualReview.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 12), app.debugDescription)
        start.click()
        app.buttons["manualReview.continue"].click()
        app.buttons["manualReview.end"].click()
        let author = app.textFields["manualReview.field.author"]
        XCTAssertTrue(author.waitForExistence(timeout: 8), app.debugDescription)
        author.click()
        author.typeKey(.tab, modifierFlags: [])
        let subject = app.textFields["manualReview.subject"].firstMatch
        XCTAssertTrue(subject.waitForExistence(timeout: 8))
        subject.click()
        subject.typeText("Housing")
        subject.typeKey(.return, modifierFlags: [])
        app.buttons["manualReview.saveCard"].click()
        app.buttons["Save Changes to Existing Files…"].click()
        let confirm = app.buttons["Confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(try Data(contentsOf: first.catalogue), before)
        confirm.click()
        waitFor {
            (try? self.parseCatalogueDocumentFields(at: first.catalogue).subjects) == ["Housing"]
        }
        let saved = try parseCatalogueDocumentFields(at: first.catalogue)
        XCTAssertEqual(saved.documentID, document.uuidString)
        XCTAssertEqual(saved.ownerFileID, owner.uuidString)
        XCTAssertEqual(saved.subjects, ["Housing"])
        XCTAssertEqual(saved.byline, ["Existing Author"])
        XCTAssertEqual(try Data(contentsOf: second.catalogue), untouched)
        XCTAssertEqual(try Data(contentsOf: first.pdf), firstBytes)
        XCTAssertEqual(try Data(contentsOf: second.pdf), secondBytes)
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        let close = app.buttons["Close"].firstMatch
        close.click()
        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        let undo = edit.menuItems["Undo Manual Review"]
        XCTAssertTrue(undo.waitForExistence(timeout: 10), app.debugDescription)
        undo.click()
        waitFor {
            (try? self.parseCatalogueDocumentFields(at: first.catalogue).subjects.isEmpty) == true
        }
        let undone = try parseCatalogueDocumentFields(at: first.catalogue)
        XCTAssertEqual(undone.documentID, document.uuidString)
        XCTAssertEqual(undone.ownerFileID, owner.uuidString)
        XCTAssertTrue(undone.subjects.isEmpty)
        XCTAssertEqual(try Data(contentsOf: second.catalogue), untouched)
    }

    private struct ParseFailure: Error { let message: String }

    private func parsedItemField(at url: URL, fileName: String, key: String) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              (root["schemaVersion"] as? Int) == 1 else {
            throw ParseFailure(message: "invalid item-fields.json schema at \(url.path)")
        }
        let files = root["files"] as? [String: [String: String]]
        return files?[fileName]?[key]
    }

    private func parseCatalogueDocumentFields(at url: URL) throws -> (documentID: String, ownerFileID: String, title: String?, subjects: [String], byline: [String]) {
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              (root["schema"] as? Int) == 1,
              let docs = root["documents"] as? [[String: Any]],
              let first = docs.first,
              let docID = first["id"] as? String,
              let ownerID = first["ownerFileID"] as? String else {
            throw ParseFailure(message: "invalid catalogue JSON schema at \(url.path)")
        }
        let fields = first["fields"] as? [String: [String: Any]] ?? [:]
        let titleField = fields["title"]
        let title = (titleField?["state"] as? String == "value") ? (titleField?["value"] as? String) : nil
        let subjectsField = fields["subjects"]
        let subjects = (subjectsField?["state"] as? String == "value") ? (subjectsField?["value"] as? [String] ?? []) : []
        let byline = fields["byline"]?["value"] as? [String] ?? []
        return (docID, ownerID, title, subjects, byline)
    }

    private func waitFor(_ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline && !predicate() { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        XCTAssertTrue(predicate())
    }

    private func cataloguePDF(_ name: String, root: URL, file: UUID, owner: UUID, document: UUID)
        throws -> (pdf: URL, catalogue: URL) {
        let url = root.appendingPathComponent(name).appendingPathExtension("pdf")
        let generation = UUID()
        let metadata = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:ascat="https://github.com/charlesapetersen/Archive-Suite/ns/catalogue/1.0/">
            <ascat:identity>\(file) \(generation)</ascat:identity>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8)
        var box = CGRect(x: 0, y: 0, width: 200, height: 250)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        context.addDocumentMetadata(metadata as CFData)
        context.beginPDFPage(nil)
        context.fill(box.insetBy(dx: 20, dy: 30))
        context.endPDFPage()
        context.closePDF()
        let catalogue = url.appendingPathExtension("archivesuite.json")
        var record: [String: Any] = ["id": document.uuidString, "ownerFileID": owner.uuidString]
        if file == owner {
            record["fields"] = ["byline": [
                "state": "value", "value": ["Existing Author"],
                "fieldRevision": UUID().uuidString, "origin": "user"
            ]]
        }
        try JSONSerialization.data(withJSONObject: [
            "schema": 1, "fileID": file.uuidString, "contentRevision": generation.uuidString,
            "revision": UUID().uuidString, "parents": [], "fileFields": [:] as [String: Any],
            "documents": [record], "pages": [
                ["id": UUID().uuidString, "physicalIndex": 0, "documentID": document.uuidString, "role": "searchable"]
            ]
        ]).write(to: catalogue)
        return (url, catalogue)
    }

}
