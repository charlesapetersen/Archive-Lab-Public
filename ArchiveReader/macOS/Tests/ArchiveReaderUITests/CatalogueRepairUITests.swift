import AppKit
import CoreGraphics
import CoreText
import CryptoKit
import SQLite3
import XCTest

@MainActor
final class CatalogueRepairUITests: XCTestCase {
    func testRepairAfterRelaunchAsksFirstAndUndoRestoresTheFormerCompanion() throws {
        continueAfterFailure = false
        let parent = URL(fileURLWithPath: FixtureUITestCase.canonicalFixturePath, isDirectory: true)
        let expectedMarker = Data((#"{"guid":"a4f1c2d8-0e3b-4a71-9c55-6d8e1f2a3b40","name":"AR-GUI-Fixture","kind":"reader","createdAt":"2026-07-30T00:00:00Z"}"# + "\n").utf8)
        let values = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true,
              try Data(contentsOf: parent.appendingPathComponent(".archive-suite-root.json")) == expectedMarker else {
            XCTFail("The generated GUI scratch fixture is required for catalogue repair.")
            return
        }

        let root = parent.appendingPathComponent("AR-CatalogueRepair-\(UUID().uuidString)", isDirectory: true)
        let memory = parent.appendingPathComponent(root.lastPathComponent + ".catalogue-pairs.sqlite3", isDirectory: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: memory)
        }
        let originalPDF = root.appendingPathComponent("Letter.pdf")
        let movedPDF = root.appendingPathComponent("Renamed.pdf")
        let oldCompanion = root.appendingPathComponent("Letter.pdf.archivesuite.json")
        let newCompanion = root.appendingPathComponent("Renamed.pdf.archivesuite.json")
        let fileID = UUID()
        let contentID = UUID()
        let documentID = UUID()
        try makePDF(at: originalPDF, fileID: fileID, contentID: contentID)
        let originalPDFBytes = try Data(contentsOf: originalPDF)
        let record = Data("""
            {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentID)","revision":"\(UUID())",
             "parents":[],"pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(documentID)","role":"searchable"}],
             "documents":[{"id":"\(documentID)","ownerFileID":"\(fileID)","fields":{}}],"fileFields":{}}
            """.utf8)
        try record.write(to: oldCompanion)

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES",
                                "-ARUITestRememberCataloguePairs"]
        defer { app.terminate() }
        app.launch()
        XCTAssertTrue(app.tables["ar.table"].tableRows.firstMatch.waitForExistence(timeout: 20), "The untagged pair is listed.")
        waitFor("Reader saved local evidence of the original pair") { remembered(fileID, at: memory) }
        app.terminate()
        try FileManager.default.moveItem(at: originalPDF, to: movedPDF)

        app.launch()
        app.activate()
        let row = app.tables["ar.table"].tableRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "The renamed PDF is listed.")
        row.click()
        if !app.buttons["ar.tagEditor.done"].exists { app.typeKey("i", modifierFlags: [.command, .option]) }
        let offer = app.buttons["ar.catalogueRepair.offer"]
        XCTAssertTrue(offer.waitForExistence(timeout: 15), "Reader offers a repair based on the prior verified pair.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: newCompanion.path))
        _ = captureScreenshot("catalogue-repair-offer")
        offer.click()
        let repair = app.buttons["Repair"].firstMatch
        XCTAssertTrue(repair.waitForExistence(timeout: 10))
        app.typeKey("i", modifierFlags: [.command, .option])
        XCTAssertTrue(repair.exists, "The Inspector shortcut must leave the repair confirmation open.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: newCompanion.path), "The confirmation has not written anything.")
        _ = captureScreenshot("catalogue-repair-confirmation")
        repair.click()
        waitFor("Reader repaired the companion name") { FileManager.default.fileExists(atPath: newCompanion.path) }
        XCTAssertTrue(app.buttons["ar.tagEditor.done"].exists, "The confirmation must leave the Inspector open.")
        XCTAssertEqual(try Data(contentsOf: newCompanion), record)
        XCTAssertEqual(try Data(contentsOf: movedPDF), originalPDFBytes)

        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        let undo = edit.menuItems["Undo Catalogue Companion Repair"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.click()
        waitFor("Undo restored the previous companion name") { FileManager.default.fileExists(atPath: oldCompanion.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: newCompanion.path))
        XCTAssertEqual(try Data(contentsOf: oldCompanion), record)
        XCTAssertEqual(try Data(contentsOf: movedPDF), originalPDFBytes)
    }

    func testPlainFolderOpensSearchesAndCreatesOnlyTheEditedCompanion() throws {
        continueAfterFailure = false
        let root = try makeScratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("Letter.pdf")
        let second = root.appendingPathComponent("Minutes.pdf")
        try makePDF(at: first, text: "Juniper correspondence")
        try makePDF(at: second, text: "Committee minutes")
        let before = try [first, second].map { try SHA256.hash(data: Data(contentsOf: $0)) }
        let companion = first.appendingPathExtension("archivesuite.json")
        let untouched = second.appendingPathExtension("archivesuite.json")

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES",
                                "-ARUITestLedgerID", root.lastPathComponent]
        defer { app.terminate() }
        app.launch()
        app.activate()
        let rows = app.tables["ar.table"].tableRows
        waitFor("Both ordinary PDFs are listed on first launch") { rows.count == 2 }
        _ = captureScreenshot("plain-catalogue-first-launch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: companion.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: untouched.path))

        let search = app.textFields["ar.filter.ocr"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.click()
        search.typeText("Juniper")
        waitFor("Search finds the ordinary PDF by its existing text layer") { rows.count == 1 }
        rows.firstMatch.click()
        app.typeKey("o", modifierFlags: .command)
        waitFor("Reader opens the selected PDF") { app.windows.count >= 2 }
        _ = captureScreenshot("plain-catalogue-reader")
        app.typeKey("w", modifierFlags: .command)
        waitFor("The list is visible again") { app.windows.count == 1 }
        XCTAssertFalse(FileManager.default.fileExists(atPath: companion.path))

        rows.firstMatch.click()
        app.typeKey("f", modifierFlags: [.command, .shift])
        waitFor("The explicit flag creates the selected PDF’s companion") {
            (try? String(contentsOf: companion, encoding: .utf8))?.contains(#""flagged""#) == true
        }
        _ = captureScreenshot("plain-catalogue-flagged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: untouched.path))
        XCTAssertEqual(try [first, second].map { try SHA256.hash(data: Data(contentsOf: $0)) }, before)
    }

    func testTitleEditSurvivesRelaunchAndUndoRedoKeepsThePDF() throws {
        continueAfterFailure = false
        let root = try makeScratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let pdf = root.appendingPathComponent("Letter.pdf")
        let companion = root.appendingPathComponent("Letter.pdf.archivesuite.json")
        let fileID = UUID(), contentID = UUID()
        try makePDF(at: pdf, fileID: fileID, contentID: contentID)
        let originalPDFBytes = try Data(contentsOf: pdf)
        let documentID = UUID()
        try Data("""
            {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentID)","revision":"\(UUID())",
             "parents":[],"pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(documentID)","role":"searchable"}],
             "documents":[{"id":"\(documentID)","ownerFileID":"\(fileID)","fields":{
                 "title":{"state":"value","value":"Old title","fieldRevision":"\(UUID())","origin":"user"}}}],"fileFields":{}}
            """.utf8).write(to: companion)

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES",
                                "-ARUITestLedgerID", root.lastPathComponent]
        defer { app.terminate() }
        app.launch()
        app.activate()
        let row = app.tables["ar.table"].tableRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.click()
        if !app.buttons["ar.tagEditor.done"].exists { app.typeKey("i", modifierFlags: [.command, .option]) }
        let title = app.textFields["ar.catalogue.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        XCTAssertEqual(title.value as? String, "Old title")
        title.click()
        title.typeKey("a", modifierFlags: .command)
        title.typeText("Corrected title\n")
        waitFor("The Inspector saves the title to the companion") {
            (try? String(contentsOf: companion, encoding: .utf8))?.contains("Corrected title") == true
        }
        XCTAssertTrue(app.staticTexts["Saved 1 catalogue record."].firstMatch.waitForExistence(timeout: 10))
        _ = captureScreenshot("catalogue-title-edited")
        app.terminate()

        app.launch()
        app.activate()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let edit = app.menuBars.menuBarItems["Edit"]
        let undo = edit.menuItems["Undo Catalogue Change"]
        // The write-ahead history loads after the first catalogue scan.
        waitFor("The relaunched app offers catalogue Undo") {
            edit.click()
            if undo.exists { return true }
            app.typeKey(.escape, modifierFlags: [])
            return false
        }
        undo.click()
        waitFor("Undo restores the previous title") {
            (try? String(contentsOf: companion, encoding: .utf8))?.contains("Old title") == true
        }
        edit.click()
        let redo = edit.menuItems["Redo Catalogue Change"]
        XCTAssertTrue(redo.waitForExistence(timeout: 5))
        redo.click()
        waitFor("Redo restores the edited title") {
            (try? String(contentsOf: companion, encoding: .utf8))?.contains("Corrected title") == true
        }
        XCTAssertEqual(try Data(contentsOf: pdf), originalPDFBytes)
    }

    func testEmptyCatalogueInspectorRevealsOptionalFieldsOnDemand() throws {
        continueAfterFailure = false
        let root = try makeScratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let pdf = root.appendingPathComponent("Letter.pdf")
        let fileID = UUID(), contentID = UUID(), documentID = UUID()
        try makePDF(at: pdf, fileID: fileID, contentID: contentID, text: "A letter home")
        let companion = pdf.appendingPathExtension("archivesuite.json")
        try Data("""
            {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentID)","revision":"\(UUID())",
             "parents":[],"pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(documentID)","role":"searchable"}],
             "documents":[{"id":"\(documentID)","ownerFileID":"\(fileID)","fields":{}}],"fileFields":{}}
            """.utf8).write(to: companion)

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        defer { app.terminate() }
        app.launch()
        app.activate()
        let table = app.tables["ar.table"]
        let row = table.tableRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        _ = captureScreenshot("reader-calm-library")
        XCTAssertEqual(table.tableColumns.count, 6)
        app.readerSubmenuItem("View", "Columns", "Type").click()
        waitFor("View ▸ Columns can show Type") { table.tableColumns.count == 7 }
        app.readerSubmenuItem("View", "Columns", "Type").click()
        waitFor("Type can be hidden again") { table.tableColumns.count == 6 }

        row.click()
        if !app.buttons["ar.tagEditor.done"].exists {
            let inspectorButton = app.buttons["ar.toolbar.editTags"]
            if inspectorButton.exists { inspectorButton.click() }
            else { app.typeKey("i", modifierFlags: [.command, .option]) }
        }
        let add = app.descendants(matching: .any)["ar.catalogue.addField"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["ar.catalogue.documentDate"].exists)
        let title = app.textFields["ar.catalogue.title"]
        XCTAssertFalse(title.exists)
        XCTAssertFalse(app.descendants(matching: .any)["ar.catalogue.check.title"].exists)
        _ = captureScreenshot("reader-calm-catalogue-inspector")
        add.click()
        app.menuItems["Title"].firstMatch.click()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["ar.catalogue.check.title"].exists)
        title.click()
        title.typeText("Letter home\r")
        waitFor("The revealed field saves to the catalogue") {
            (try? String(contentsOf: companion, encoding: .utf8))?.contains("Letter home") == true
        }
        XCTAssertTrue(app.descendants(matching: .any)["ar.catalogue.check.title"].waitForExistence(timeout: 5))
        _ = captureScreenshot("reader-calm-catalogue-title")

        title.click()
        app.typeKey("a", modifierFlags: .command)
        title.typeText(XCUIKeyboardKey.delete.rawValue + "\t")
        waitFor("Deleting a displayed title clears it from the catalogue") {
            title.placeholderValue == "Cleared"
        }
    }

    func testHistoricalDateEditPreservesTheCataloguePair() throws {
        continueAfterFailure = false
        let root = try makeScratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let pdf = root.appendingPathComponent("Records.pdf")
        let fileID = UUID(), contentID = UUID(), documentID = UUID()
        try makePDF(at: pdf, fileID: fileID, contentID: contentID)
        let originalBytes = try Data(contentsOf: pdf)
        let companion = pdf.appendingPathExtension("archivesuite.json")
        try Data("""
            {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentID)","revision":"\(UUID())",
             "parents":[],"pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(documentID)","role":"searchable"}],
             "documents":[{"id":"\(documentID)","ownerFileID":"\(fileID)","fields":{
               "documentDate":{"state":"value","value":{"date":"1775","uncertain":false},
                               "fieldRevision":"\(UUID())","origin":"user"}
             }}],"fileFields":{}}
            """.utf8).write(to: companion)

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        defer { app.terminate() }
        app.launch()
        app.activate()
        let table = app.tables["ar.table"]
        let row = table.tableRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.click()
        if !app.buttons["ar.tagEditor.done"].exists { app.typeKey("i", modifierFlags: [.command, .option]) }
        let date = app.textFields["ar.catalogue.documentDate"]
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        XCTAssertEqual(date.value as? String, "1775")
        date.click()
        app.typeKey("a", modifierFlags: .command)
        date.typeText("1775..1783\r")
        waitFor("The catalogue stores both endpoints") {
            (try? String(contentsOf: companion, encoding: .utf8))?.contains("\"1775..1783\"") == true
        }
        XCTAssertEqual(try Data(contentsOf: pdf), originalBytes)
        let displayed = table.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR value CONTAINS %@)",
            "ar.cell.date.", "1775 – 1783", "1775 – 1783")).firstMatch
        XCTAssertTrue(displayed.waitForExistence(timeout: 8))
        _ = captureScreenshot("w52-reader-catalogue-date-interval")

        date.click()
        app.typeKey("a", modifierFlags: .command)
        date.typeText(XCUIKeyboardKey.delete.rawValue + "\r")
        waitFor("Deleting a displayed date clears it from the catalogue") {
            date.placeholderValue == "Cleared"
        }
        XCTAssertEqual(try Data(contentsOf: pdf), originalBytes)
    }

    func testCatalogueInspectorLeavesBlankMixedAndUnassessedFieldsUntouched() throws {
        let root = try makeScratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let alpha = try makeInspectorPair(in: root, title: "Alpha", year: "1958", subjects: [])
        let bravo = try makeInspectorPair(in: root, title: "Bravo", year: "1960", subjects: [])
        let original = try [alpha, bravo].map { try Data(contentsOf: $0) }

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        app.launch()
        defer { app.terminate() }
        app.activate()
        let rows = app.tables["ar.table"].tableRows
        waitFor("Both scratch PDFs are listed") { rows.count == 2 }
        rows.element(boundBy: 0).click()
        XCUIElement.perform(withKeyModifiers: .command) { rows.element(boundBy: 1).click() }
        if !app.buttons["ar.tagEditor.done"].exists { app.typeKey("i", modifierFlags: [.command, .option]) }

        let date = app.textFields["ar.catalogue.documentDate"]
        let title = app.textFields["ar.catalogue.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(date.placeholderValue, "Mixed")
        XCTAssertEqual(title.placeholderValue, "Mixed")
        date.click()
        date.typeText("\t")
        waitFor("Tabbing past Date leaves the mixed value displayed") {
            isBlank(date, withPlaceholder: "Mixed")
        }
        XCTAssertEqual(try [alpha, bravo].map { try Data(contentsOf: $0) }, original)

        date.click()
        date.typeText("1" + XCUIKeyboardKey.delete.rawValue + "\r")
        title.click()
        title.typeText("x" + XCUIKeyboardKey.delete.rawValue + "\t")
        waitFor("Submitting blank drafts leaves both mixed values displayed") {
            isBlank(date, withPlaceholder: "Mixed") && isBlank(title, withPlaceholder: "Mixed")
        }
        _ = captureScreenshot("reader-catalogue-mixed-fields")
        XCTAssertEqual(try [alpha, bravo].map { try Data(contentsOf: $0) }, original,
                       "Returning a draft to blank must preserve each PDF’s original title and date.")

        let add = app.descendants(matching: .any)["ar.catalogue.addField"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.click()
        app.menuItems["Publication date"].firstMatch.click()
        let publicationDate = app.textFields["ar.catalogue.publicationDate"]
        XCTAssertTrue(publicationDate.waitForExistence(timeout: 5))
        XCTAssertEqual(publicationDate.placeholderValue, "Unassessed")
        publicationDate.click()
        publicationDate.typeText(" \r")
        publicationDate.typeText("\t")
        waitFor("Whitespace leaves the publication date unassessed") {
            isBlank(publicationDate, withPlaceholder: "Unassessed")
        }
        XCTAssertEqual(try [alpha, bravo].map { try Data(contentsOf: $0) }, original,
                       "An unassessed field must stay unassessed after a blank submission.")
    }

    func testCatalogueInspectorShowsTheSurvivingEntryAfterRemovingTheFirst() throws {
        continueAfterFailure = false
        let root = try makeScratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let companion = try makeInspectorPair(in: root, title: "Letter", year: "1958", subjects: ["Alice", "Bob"])
        let pdf = root.appendingPathComponent("Letter.pdf")
        let originalPDF = try Data(contentsOf: pdf)
        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        app.launch()
        defer { app.terminate() }
        app.activate()
        let row = app.tables["ar.table"].tableRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.click()
        if !app.buttons["ar.tagEditor.done"].exists { app.typeKey("i", modifierFlags: [.command, .option]) }

        let first = app.textFields["ar.catalogue.subjects.0"]
        let second = app.textFields["ar.catalogue.subjects.1"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertEqual(first.value as? String, "Alice")
        XCTAssertEqual(second.value as? String, "Bob")
        first.click()
        app.typeKey("a", modifierFlags: .command)
        first.typeText(XCUIKeyboardKey.delete.rawValue + "\r")
        waitFor("Reader removes the first entry") { !second.exists }
        _ = captureScreenshot("reader-catalogue-surviving-entry")
        XCTAssertEqual(first.value as? String, "Bob")

        let add = app.textFields["ar.catalogue.subjects"]
        add.click()
        add.typeText("Carol\r")
        waitFor("The new tag is added alongside the surviving one") { second.value as? String == "Carol" }
        XCTAssertEqual(first.value as? String, "Bob")
        XCTAssertEqual(try Data(contentsOf: pdf), originalPDF)
        XCTAssertNotNil(try String(contentsOf: companion, encoding: .utf8).range(of: "\"Bob\""))
    }

    func testCatalogueInspectorUsesLibrarySpellingAndKeepsOneEntryPerSubject() throws {
        continueAfterFailure = false
        let root = try makeScratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let companion = try makeInspectorPair(in: root, title: "Letter", year: "1970s", subjects: ["Alice", "1984"],
                                              withReaderHeader: true)
        _ = try makeInspectorPair(in: root, title: "Reference", year: "1980", subjects: ["Lincoln"])
        let pdf = root.appendingPathComponent("Letter.pdf")
        let originalPDF = try Data(contentsOf: pdf)
        let originalCompanion = try Data(contentsOf: companion)
        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        app.launch()
        defer { app.terminate() }
        app.activate()
        let row = app.tables["ar.table"].tableRows.containing(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "ar.cell.name.", "/Letter.pdf")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.click()
        if !app.buttons["ar.tagEditor.done"].exists { app.typeKey("i", modifierFlags: [.command, .option]) }

        func subjects() -> [String]? {
            guard let bytes = try? Data(contentsOf: companion),
                  let record = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
                  let documents = record["documents"] as? [[String: Any]],
                  let fields = documents.first?["fields"] as? [String: Any],
                  let field = fields["subjects"] as? [String: Any] else { return nil }
            return field["value"] as? [String]
        }
        let add = app.textFields["ar.catalogue.subjects"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.click()
        add.typeText("   \r")
        XCTAssertEqual(try Data(contentsOf: companion), originalCompanion)

        add.typeText(" lincoln \r")
        waitFor("Adding a subject uses the library spelling") { subjects() == ["Alice", "1984", "Lincoln"] }
        let addedCompanion = try Data(contentsOf: companion)
        add.click()
        add.typeText(" LINCOLN \r")
        XCTAssertEqual(try Data(contentsOf: companion), addedCompanion)

        let first = app.textFields["ar.catalogue.subjects.0"]
        first.click()
        app.typeKey("a", modifierFlags: .command)
        first.typeText(" lincoln ")
        app.typeKey(.return, modifierFlags: [])
        waitFor("Editing a row to an existing subject leaves one entry") { subjects() == ["1984", "Lincoln"] }
        let date = row.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR value CONTAINS %@)",
            "ar.cell.date.", "1970s", "1970s")).firstMatch
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        XCTAssertFalse(date.label.localizedCaseInsensitiveContains("ambiguous"))
        XCTAssertEqual(try Data(contentsOf: pdf), originalPDF)
        _ = captureScreenshot("reader-catalogue-normalized-subjects")

        row.click()
        app.typeKey("o", modifierFlags: .command)
        let reader = app.staticTexts["ar.doc.ocrReading"]
        XCTAssertTrue(reader.waitForExistence(timeout: 8), "The first displayed page shows its OCR provenance")
        _ = captureScreenshot("reader-document-first-page-provenance")
        let status = [reader.label, reader.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(status.contains("Apple Vision · macOS Vision · Printed"), status)
    }

    func testPreservationShowsTheExactAssociatedOriginalOnlyOnRequest() throws {
        continueAfterFailure = false
        let root = try makeScratchRoot()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let pdf = root.appendingPathComponent("Letter.pdf")
        let fileID = UUID(), contentID = UUID(), documentID = UUID(), sourceID = UUID()
        try makePDF(at: pdf, fileID: fileID, contentID: contentID)
        let folder = root.appendingPathComponent("Preservation", isDirectory: true)
            .appendingPathComponent(documentID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(fileID.uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let intake = folder.appendingPathComponent("source-1.pdf")
        try makePDF(at: intake, fileID: UUID(), contentID: UUID())
        let bytes = try Data(contentsOf: intake)
        let hash = Data(SHA256.hash(data: bytes)).base64EncodedString()
        let map = Data("""
            {"fileID":"\(fileID)","sources":[{"name":"Original scan.pdf","format":"pdf",
              "fingerprint":{"byteCount":\(bytes.count),"sha256":"\(hash)"}}],
             "pages":[{"id":"\(sourceID)","sourceIndex":0,"originalPageIndex":0}]}
            """.utf8)
        let mapHash = Data(SHA256.hash(data: map)).base64EncodedString()
        try map.write(to: folder.appendingPathComponent("pages.json"))
        try Data("""
            {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentID)","revision":"\(UUID())",
             "parents":[],"pages":[{"id":"\(UUID())","physicalIndex":0,"sourcePageID":"\(sourceID)",
             "documentID":"\(documentID)","role":"searchable"}],"preservationManifestSHA256":"\(mapHash)",
             "documents":[{"id":"\(documentID)","ownerFileID":"\(fileID)","fields":{}}],"fileFields":{}}
            """.utf8).write(to: pdf.appendingPathExtension("archivesuite.json"))

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        defer { app.terminate() }
        app.launch()
        app.activate()
        let rows = app.tables["ar.table"].tableRows
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 20))
        XCTAssertEqual(rows.count, 1, "The source PDF must stay out of discovery.")
        rows.firstMatch.doubleClick()

        let open = app.buttons["ar.doc.preservation.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Show in Finder"].exists)
        open.click()
        XCTAssertTrue(app.buttons["Show in Finder"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Original orientation · page 1"].exists)
        _ = captureScreenshot("preservation-original")
        app.buttons["Done"].click()

        try Data(repeating: 0, count: bytes.count).write(to: intake)
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.click()
        XCTAssertTrue(app.staticTexts["ar.doc.preservation.status"].waitForExistence(timeout: 10))
        let check = app.buttons["ar.doc.preservation.check"]
        XCTAssertTrue(check.waitForExistence(timeout: 10), "A same-size change must fail digest verification.")
        try bytes.write(to: intake)
        check.click()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: intake), bytes)
    }

    private func isBlank(_ field: XCUIElement, withPlaceholder placeholder: String) -> Bool {
        guard field.exists, field.isEnabled, field.placeholderValue == placeholder else { return false }
        let value = field.value as? String ?? ""
        return value.isEmpty || value == placeholder
    }

    private func makeInspectorPair(in root: URL, title: String, year: String, subjects: [String],
                                   withReaderHeader: Bool = false) throws -> URL {
        let pdf = root.appendingPathComponent("\(title).pdf")
        let fileID = UUID(), contentID = UUID(), documentID = UUID()
        try makePDF(at: pdf, fileID: fileID, contentID: contentID, text: title, withReaderHeader: withReaderHeader)
        let companion = pdf.appendingPathExtension("archivesuite.json")
        let encodedSubjects = String(decoding: try JSONEncoder().encode(subjects), as: UTF8.self)
        try Data("""
            {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentID)","revision":"\(UUID())",
             "parents":[],"pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(documentID)","role":"searchable"}],
             "documents":[{"id":"\(documentID)","ownerFileID":"\(fileID)","fields":{
               "title":{"state":"value","value":"\(title)","fieldRevision":"\(UUID())","origin":"user"},
               "documentDate":{"state":"value","value":{"date":"\(year)","uncertain":false},
                               "fieldRevision":"\(UUID())","origin":"user"},
               "subjects":{"state":"value","value":\(encodedSubjects),"fieldRevision":"\(UUID())","origin":"user"}
             }}],"fileFields":{}}
            """.utf8).write(to: companion)
        return companion
    }

    private func makeScratchRoot() throws -> URL {
        let parent = URL(fileURLWithPath: FixtureUITestCase.canonicalFixturePath, isDirectory: true)
        let values = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let marker = try String(contentsOf: parent.appendingPathComponent(".archive-suite-root.json"), encoding: .utf8)
        guard values.isDirectory == true, values.isSymbolicLink == false,
              marker.contains("a4f1c2d8-0e3b-4a71-9c55-6d8e1f2a3b40") else {
            throw CocoaError(.fileReadNoPermission)
        }
        let root = parent.appendingPathComponent("AR-CatalogueEdit-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func waitFor(_ description: String, condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertTrue(condition(), description)
    }

    private func remembered(_ fileID: UUID, at url: URL) -> Bool {
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard opened == SQLITE_OK else { return false }
        var query: OpaquePointer?
        let sql = "SELECT 1 FROM instance_pairs WHERE file_id = '\(fileID.uuidString)'"
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(query) }
        return sqlite3_step(query) == SQLITE_ROW
    }

    private func makePDF(at url: URL, fileID: UUID? = nil, contentID: UUID? = nil, text: String? = nil,
                         withReaderHeader: Bool = false) throws {
        var page = CGRect(x: 0, y: 0, width: 200, height: 200)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &page, nil))
        if let fileID, let contentID {
            let readerHeader = withReaderHeader ? """
                <rdf:Description rdf:about="" xmlns:archivesuite="https://github.com/charlesapetersen/Archive-Suite/ns/pdf/1.0/">
                <archivesuite:pageHeaders><rdf:Seq><rdf:li>Extracted text.&#10;memo.jpg&#10;Apple Vision · macOS Vision · 13 November 2026&#10;Kind: printed</rdf:li></rdf:Seq></archivesuite:pageHeaders>
                </rdf:Description>
                """ : ""
            let metadata = Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:ascat="https://github.com/charlesapetersen/Archive-Suite/ns/catalogue/1.0/">
                <ascat:identity>\(fileID) \(contentID)</ascat:identity>
                </rdf:Description>\(readerHeader)</rdf:RDF></x:xmpmeta>
                """.utf8)
            pdf.addDocumentMetadata(metadata as CFData)
        }
        pdf.beginPDFPage(nil)
        if let text {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)]))
            pdf.textPosition = CGPoint(x: 20, y: 150)
            CTLineDraw(line, pdf)
        } else {
            pdf.fill(page.insetBy(dx: 20, dy: 20))
        }
        pdf.endPDFPage()
        pdf.closePDF()
    }
}
