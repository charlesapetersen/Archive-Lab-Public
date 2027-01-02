import PDFKit
import XCTest

final class SegmentExportUITests: FixtureUITestCase {
    func testReviewOrderCancelAndSaveToChosenScratchFolder() throws {
        // Fail closed before exercising the inside-archive destination refusal below (S-766).
        try requireGeneratedScratchFixtureForTagWrites()
        let firstURL = URL(fileURLWithPath: Self.fixturePath).appendingPathComponent("00001 IMG — Brown.pdf")
        let secondURL = URL(fileURLWithPath: Self.fixturePath).appendingPathComponent("00002 IMG — Brown.pdf")
        let baseline1 = try FixtureFileTagBaseline.capture(path: firstURL.path)
        let baseline2 = try FixtureFileTagBaseline.capture(path: secondURL.path)
        let sourceDoc1 = try XCTUnwrap(PDFDocument(url: firstURL))
        let sourceDoc2 = try XCTUnwrap(PDFDocument(url: secondURL))
        let source1Page2Text = try XCTUnwrap(sourceDoc1.page(at: 1)?.string?.trimmingCharacters(in: .whitespacesAndNewlines))
        let source2Page2Text = try XCTUnwrap(sourceDoc2.page(at: 1)?.string?.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertFalse(source1Page2Text.isEmpty)
        XCTAssertFalse(source2Page2Text.isEmpty)
        XCTAssertNotEqual(source1Page2Text, source2Page2Text,
                          "source fixture page texts must be distinct so exported page-order assertions are non-vacuous")

        let rows = table.tableRows
        func row(_ name: String) -> XCUIElement {
            rows.containing(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                                         "ar.cell.name.", "/" + name)).firstMatch
        }
        let first = row("00001 IMG — Brown.pdf")
        let second = row("00002 IMG — Brown.pdf")
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        XCTAssertTrue(second.exists)
        // A prior launch can restore this pair as selected. Start from a third row and click
        // left of inline editors so the table, not a cell control, handles the clicks.
        visiblePoint(of: row("00003 IMG — Brown.pdf"), dx: 0.04).click()
        visiblePoint(of: second, dx: 0.04).click()
        XCUIElement.perform(withKeyModifiers: .command) {
            visiblePoint(of: first, dx: 0.04).click()
        }
        let selected = rows.matching(NSPredicate(format: "isSelected == true"))
        let deadline = Date().addingTimeInterval(4)
        while selected.count != 2, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertEqual(selected.count, 2)
        XCTAssertTrue(first.isSelected && second.isSelected)

        func previewSelection() {
            let item = app.readerSubmenuItem("Selection", "Export", "Save Selected Segments as One PDF…")
            XCTAssertTrue(item.isEnabled, "The two selected PDF segments should enable export.")
            item.click()
            XCTAssertTrue(app.staticTexts["ar.segmentExport.title"].waitForExistence(timeout: 15))
        }
        func chooseFolder(_ path: String) {
            app.buttons["ar.segmentExport.choose"].click()
            let open = app.buttons["Choose Export Folder"].firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 8))
            app.typeKey("g", modifierFlags: [.command, .shift])
            app.typeText(path)
            app.typeKey(.return, modifierFlags: [])
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            XCTAssertTrue(open.isEnabled, "Chosen folder \(path) should be selectable in the panel.")
            open.click()
            XCTAssertTrue(open.waitForNonExistence(timeout: 8))
        }

        previewSelection()
        captureScreenshot("reader-combine-segments-preview")
        let firstRange = app.descendants(matching: .any)["ar.segmentExport.range.0"].firstMatch
        let secondRange = app.descendants(matching: .any)["ar.segmentExport.range.2"].firstMatch
        XCTAssertTrue(firstRange.label.contains("00001 IMG — Brown.pdf"), firstRange.debugDescription)
        XCTAssertTrue(firstRange.label.contains("Pages 1–2"), firstRange.debugDescription)
        XCTAssertTrue(secondRange.label.contains("00002 IMG — Brown.pdf"), secondRange.debugDescription)
        XCTAssertTrue(secondRange.label.contains("Pages 3–4"), secondRange.debugDescription)
        let save = app.buttons["ar.segmentExport.save"]
        XCTAssertFalse(save.isEnabled)
        app.buttons["ar.segmentExport.cancel"].click()
        XCTAssertTrue(app.staticTexts["ar.segmentExport.title"].waitForNonExistence(timeout: 5))

        previewSelection()

        // S-766: Choosing a folder INSIDE the open archive must be refused without writing anything there.
        chooseFolder(Self.fixturePath)
        let readyForArchive = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: save)
        XCTAssertEqual(XCTWaiter.wait(for: [readyForArchive], timeout: 8), .completed)
        save.click()
        let status = app.staticTexts["ar.segmentExport.status"]
        let refused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard status.exists else { return false }
            return status.accessibilityText.localizedCaseInsensitiveContains("outside the archive")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [refused], timeout: 10), .completed,
                       "exporting into the open archive must be refused with the outside-archive reason; got: \(status.exists ? status.accessibilityText : "<none>")")
        XCTAssertTrue(app.staticTexts["ar.segmentExport.title"].exists,
                      "a refused archive destination must keep the export sheet open")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: Self.fixturePath).appendingPathComponent("Combined segments").path),
            "no export folder may be created inside the archive")

        // Now choose a scratch folder outside the archive and validate PDF + companion JSON + untouched sources.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        chooseFolder(scratch.path)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: save)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        save.click()
        let title = app.staticTexts["ar.segmentExport.title"]
        XCTAssertTrue(title.waitForNonExistence(timeout: 12), status.exists ? status.accessibilityText : "")

        let output = scratch.appendingPathComponent("Combined segments", isDirectory: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted(),
                       ["Combined segments.pdf", "Combined segments.pdf.archivesuite.json"])

        let exportedPDFURL = output.appendingPathComponent("Combined segments.pdf")
        let exportedDoc = try XCTUnwrap(PDFDocument(url: exportedPDFURL), "exported PDF must open cleanly")
        XCTAssertEqual(exportedDoc.pageCount, 4, "combined 2+2 page segments must yield 4 pages")
        let p2Text = (exportedDoc.page(at: 1)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let p4Text = (exportedDoc.page(at: 3)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(p2Text, source1Page2Text, "page 2 must match 00001's full page-2 text")
        XCTAssertEqual(p4Text, source2Page2Text, "page 4 must match 00002's full page-2 text")

        let companionURL = output.appendingPathComponent("Combined segments.pdf.archivesuite.json")
        let companionJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: companionURL)) as? [String: Any],
            "companion must be valid JSON object"
        )
        XCTAssertEqual(companionJSON["schema"] as? Int, 1)
        let exportedFileID = try XCTUnwrap(companionJSON["fileID"] as? String)
        XCTAssertNotNil(UUID(uuidString: exportedFileID))
        let pages = try XCTUnwrap(companionJSON["pages"] as? [[String: Any]])
        XCTAssertEqual(pages.count, 4, "companion must describe all 4 exported pages")
        let documents = try XCTUnwrap(companionJSON["documents"] as? [[String: Any]])
        XCTAssertFalse(documents.isEmpty, "companion must contain document records")
        for doc in documents {
            XCTAssertEqual(doc["ownerFileID"] as? String, exportedFileID)
        }

        // Source PDFs must be completely untouched (bytes + raw tags + labelNumber).
        XCTAssertEqual(try Data(contentsOf: firstURL), baseline1.bytes)
        XCTAssertEqual(try Data(contentsOf: secondURL), baseline2.bytes)
        XCTAssertEqual(FixtureFileTagBaseline.rawTagEntries(atPath: firstURL.path), baseline1.rawEntries)
        XCTAssertEqual(FixtureFileTagBaseline.rawTagEntries(atPath: secondURL.path), baseline2.rawEntries)
        XCTAssertEqual(FixtureFileTagBaseline.labelNumber(atPath: firstURL.path), baseline1.labelNumber)
        XCTAssertEqual(FixtureFileTagBaseline.labelNumber(atPath: secondURL.path), baseline2.labelNumber)
    }
}
