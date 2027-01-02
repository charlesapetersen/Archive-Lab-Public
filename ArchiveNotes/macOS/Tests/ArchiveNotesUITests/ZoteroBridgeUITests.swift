import XCTest

final class ZoteroBridgeUITests: NotesFixtureUITestCase {
    override var extraLaunchArguments: [String] {
        ["-ArchiveUITestZoteroExport", "round-trip", "-ANUITestZoteroRefresh", "YES",
         "-ANUITestRootPickPath", Self.canonicalFixturePath + "/reader-corpus"]
    }

    func testNoteMenuExportsFolderSourcesOnlyOnce() throws {
        try withFixture {
            try requireCanonicalScratchFixtureForStoreWrites()
            let marker = Self.canonicalFixturePath + "/reader-corpus/.archive-suite-root.json"
            XCTAssertTrue(try String(contentsOfFile: marker, encoding: .utf8).contains(Self.corpusRootGUID))
            app.menuBars.menuBarItems["File"].click()
            app.menuItems["Choose Archive Folder…"].click()
            let ready = app.staticTexts["Archive folder ready"].firstMatch
            XCTAssertTrue(ready.waitForExistence(timeout: 10))
            app.buttons["OK"].firstMatch.click()

            let folder = mainWindow.descendants(matching: .any).matching(identifier: "an.sidebar.folder")
                .matching(NSPredicate(format: "value ==[c] %@", "Reading")).firstMatch
            XCTAssertTrue(folder.waitForExistence(timeout: 5))
            folder.click()
            XCTAssertFalse(mainWindow.toolbars.buttons["Export Folder Sources"].exists)

            addFolderSources()
            assertSummary("0 already in Zotero, 1 added.")
            addFolderSources()
            assertSummary("1 already in Zotero, 0 added.")
        }
    }

    func testNoteMenuRefreshesAnAttachedCitation() throws {
        try withFixture {
            try requireCanonicalScratchFixtureForStoreWrites()
            selectItem(uuid: Self.idPlain)
            let show = mainWindow.descendants(matching: .any)["an.zotero.note.showAttach"].firstMatch
            XCTAssertTrue(show.waitForExistence(timeout: 10))
            show.click()
            let field = app.textFields["an.zotero.note.link"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.click()
            field.typeText("zotero://select/library/items/ABCD1234")
            app.buttons["an.zotero.note.attach"].click()

            let file = try XCTUnwrap(mdFiles(inItemDir: Self.idPlain).first)
            let path = itemsDir + "/" + Self.idPlain + "/" + file
            func contains(_ citation: String) -> Bool {
                (try? String(contentsOfFile: path, encoding: .utf8).contains(citation)) == true
            }
            XCTAssertTrue(pollUntil(timeout: 10) { contains("Citation for archive-notes-ui-test.") })
            XCTAssertFalse(mainWindow.toolbars.buttons["Refresh Zotero Citations"].exists)
            app.menuBars.menuBarItems["Note"].click()
            app.menuItems["Refresh Zotero Citations"].click()
            assertSummary("Refreshed 1 citation.")
            XCTAssertTrue(pollUntil(timeout: 10) { contains("Updated citation for archive-notes-ui-test.") })
        }
    }

    func testAutoFillPreservesTextUndoInTheOpenEditor() throws {
        try withFixture {
            try requireCanonicalScratchFixtureForStoreWrites()
            let id = Self.idZotero
            selectItem(uuid: id)
            ensureStyled()
            let original = "Notes on the Lovelace paper."
            XCTAssertTrue(pollUntil(timeout: 10) { (self.editor.value as? String)?.contains(original) == true })
            let before = itemDirs()

            let addition = "More notes. "
            XCTAssertTrue(setEditorSelection(location: 0, length: 0))
            editor.typeText(addition)
            XCTAssertTrue(pollUntil(timeout: 10) { self.rawMarkdown(inItemDir: id)?.contains(addition) == true })
            app.menuBars.menuBarItems["Note"].click()
            app.menuItems["Auto-fill from Zotero…"].click()
            let apply = app.descendants(matching: .any)["an.zotero.autofill.apply"].firstMatch
            XCTAssertTrue(apply.waitForExistence(timeout: 10))
            apply.click()

            let citation = "citation for archive-notes-ui-test."
            XCTAssertTrue(pollUntil(timeout: 10) {
                let body = self.rawMarkdown(inItemDir: id) ?? ""
                return body.localizedCaseInsensitiveContains(citation) && body.contains(addition)
            })
            let refreshedChip = mainWindow.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS[c] %@", citation)
            ).firstMatch
            XCTAssertTrue(refreshedChip.waitForExistence(timeout: 10), "The open note should show the new citation")

            XCTAssertTrue(setEditorSelection(location: 0, length: 0))
            app.typeKey("z", modifierFlags: .command)
            XCTAssertTrue(pollUntil(timeout: 10) {
                let body = self.rawMarkdown(inItemDir: id) ?? ""
                return body.localizedCaseInsensitiveContains(citation) && body.contains(original) && !body.contains(addition)
            }, "Undo should remove the text edit and keep the refreshed citation")
            XCTAssertEqual(itemDirs(), before)
        }
    }

    private func addFolderSources() {
        app.menuBars.menuBarItems["Note"].click()
        let menu = app.menuItems["Export Folder Sources"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.hover()
        XCTAssertTrue(menu.menuItems["Save CSL-JSON…"].waitForExistence(timeout: 5))
        menu.menuItems["Add to Zotero"].click()
    }

    private func assertSummary(_ summary: String) {
        let alert = mainWindow.sheets.firstMatch
        XCTAssertTrue(pollUntil(timeout: 10) {
            alert.staticTexts.allElementsBoundByIndex.contains { $0.value as? String == summary || $0.label == summary }
        }, alert.debugDescription)
        alert.buttons["OK"].click()
    }
}
