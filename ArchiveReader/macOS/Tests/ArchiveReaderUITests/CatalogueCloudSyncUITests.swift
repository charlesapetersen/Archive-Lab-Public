import CoreGraphics
import CryptoKit
import XCTest

@MainActor
final class CatalogueCloudSyncUITests: XCTestCase {
    func testCatalogueConflictUsesFieldChoiceAndRetainsProviderFile() throws {
        continueAfterFailure = false
        let fixture = try CatalogueCloudSyncFixture()
        defer { fixture.cleanUp() }
        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", fixture.root.path, "-ARUITestCatalogue", "YES"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows["Archive Reader"].waitForExistence(timeout: 12))
        let file = app.menuBars.menuBarItems["File"]
        file.click()
        let review = file.menuItems["Review Catalogue Sync Conflicts…"]
        XCTAssertTrue(review.waitForExistence(timeout: 8), app.debugDescription)
        review.click()
        try fixture.verifySheet(in: app, prefix: "reader")
    }

    /// S-766: Verify document `.archivesuite.json` companion cloud conflicts through Reader's sync
    /// resolution sheet (not only `containers.json`), asserting parsed canonical JSON fields,
    /// untouched conflict copy bytes, and untouched source PDF bytes.
    func testDocumentCompanionConflictUsesFieldChoiceAndRetainsProviderFileAndPDFBytes() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Doc Cloud Sync Fixture \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileID = UUID()
        let contentRevision = UUID()
        let documentID = UUID()
        let pageID = UUID()
        let pdfURL = root.appendingPathComponent("01 letter.pdf")
        let metadata = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:ascat="https://github.com/charlesapetersen/Archive-Suite/ns/catalogue/1.0/">
            <ascat:identity>\(fileID.uuidString) \(contentRevision.uuidString)</ascat:identity>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8)
        var box = CGRect(x: 0, y: 0, width: 200, height: 250)
        let ctx = try XCTUnwrap(CGContext(pdfURL as CFURL, mediaBox: &box, nil))
        ctx.addDocumentMetadata(metadata as CFData)
        ctx.beginPDFPage(nil)
        ctx.fill(box.insetBy(dx: 20, dy: 30))
        ctx.endPDFPage()
        ctx.closePDF()
        let pdfBytes = try Data(contentsOf: pdfURL)

        func companionJSON(revision: UUID, parents: [UUID], title: String, fieldRev: UUID) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "schema": 1,
                "fileID": fileID.uuidString,
                "contentRevision": contentRevision.uuidString,
                "revision": revision.uuidString,
                "parents": parents.map(\.uuidString),
                "fileFields": [:] as [String: Any],
                "documents": [[
                    "id": documentID.uuidString,
                    "ownerFileID": fileID.uuidString,
                    "fields": [
                        "title": [
                            "state": "value",
                            "value": title,
                            "fieldRevision": fieldRev.uuidString,
                            "origin": "user",
                        ],
                    ],
                ]],
                "pages": [[
                    "id": pageID.uuidString,
                    "physicalIndex": 0,
                    "documentID": documentID.uuidString,
                    "role": "searchable",
                ]],
            ], options: [.sortedKeys])
        }
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        let baseRev = UUID()
        let baseData = try companionJSON(revision: baseRev, parents: [], title: "Original letter", fieldRev: UUID())
        let primaryData = try companionJSON(revision: UUID(), parents: [baseRev], title: "Archive letter", fieldRev: UUID())
        let copyData = try companionJSON(revision: UUID(), parents: [baseRev], title: "Synced letter", fieldRev: UUID())

        let canonicalURL = root.appendingPathComponent("01 letter.pdf.archivesuite.json")
        let copyURL = root.appendingPathComponent("01 letter.pdf.archivesuite.sync-conflict-20261206-120000-DEVICE.json")
        try primaryData.write(to: canonicalURL)
        try copyData.write(to: copyURL)
        for branch in [primaryData, copyData] {
            let edge = root.appendingPathComponent(".archivesuite-cloud-\(digest(baseData))-\(digest(branch)).json")
            try baseData.write(to: edge)
        }

        let app = XCUIApplication.archiveUITestApp()
        app.launchArguments += ["-ARUITestRootPath", root.path, "-ARUITestCatalogue", "YES"]
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.windows["Archive Reader"].waitForExistence(timeout: 12))
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        let review = fileMenu.menuItems["Review Catalogue Sync Conflicts…"]
        XCTAssertTrue(review.waitForExistence(timeout: 8), app.debugDescription)
        review.click()

        let heading = app.staticTexts["Catalogue Sync Conflicts"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 10), app.debugDescription)
        let synced = app.radioButtons.containing(NSPredicate(format: "label CONTAINS %@", "Synced letter")).firstMatch
        XCTAssertTrue(synced.waitForExistence(timeout: 10), app.debugDescription)
        let save = app.buttons["Save Resolution"].firstMatch
        XCTAssertFalse(save.isEnabled)
        _ = captureScreenshot("reader-doc-catalogue-sync-resolution")
        synced.click()
        XCTAssertTrue(save.isEnabled)
        save.click()

        let merged = app.staticTexts["Combined edits from 1 sync copy."].firstMatch
        XCTAssertTrue(merged.waitForExistence(timeout: 10), app.debugDescription)
        let included = app.staticTexts["The archive already includes decisions from 1 sync copy."].firstMatch
        XCTAssertFalse(included.exists)
        _ = captureScreenshot("reader-doc-catalogue-sync-resolved")
        app.buttons["Check Again"].firstMatch.click()
        XCTAssertTrue(included.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(merged.exists)
        app.buttons["Done"].firstMatch.click()
        XCTAssertTrue(heading.waitForNonExistence(timeout: 5))

        XCTAssertEqual(try Data(contentsOf: copyURL), copyData, "provider sync-conflict copy must stay untouched")
        XCTAssertEqual(try Data(contentsOf: pdfURL), pdfBytes, "source PDF bytes must stay untouched")

        let parsed = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: canonicalURL)) as? [String: Any]
        )
        XCTAssertEqual(parsed["schema"] as? Int, 1)
        XCTAssertEqual(parsed["fileID"] as? String, fileID.uuidString)
        XCTAssertEqual(parsed["contentRevision"] as? String, contentRevision.uuidString)
        let pages = try XCTUnwrap(parsed["pages"] as? [[String: Any]])
        XCTAssertEqual(pages.count, 1)
        let docs = try XCTUnwrap(parsed["documents"] as? [[String: Any]])
        XCTAssertEqual(docs.count, 1)
        let doc = try XCTUnwrap(docs.first)
        XCTAssertEqual(doc["id"] as? String, documentID.uuidString)
        XCTAssertEqual(doc["ownerFileID"] as? String, fileID.uuidString)
        let fields = try XCTUnwrap(doc["fields"] as? [String: [String: Any]])
        let titleField = try XCTUnwrap(fields["title"])
        XCTAssertEqual(titleField["state"] as? String, "value")
        XCTAssertEqual(titleField["value"] as? String, "Synced letter")
    }
}
