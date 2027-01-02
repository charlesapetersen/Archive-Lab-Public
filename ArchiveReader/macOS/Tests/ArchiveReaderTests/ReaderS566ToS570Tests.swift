import AppKit
import ArchiveCore
import CoreGraphics
import Foundation
import XCTest
@testable import ArchiveReader

@MainActor
final class ReaderS566ToS570Tests: XCTestCase {

    // MARK: - S-566: Workspace actions on secondary archives

    func testS566WorkspaceDocumentActionsExportSegmentsFlagsAndContainers() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s566-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let primary = scratch.appendingPathComponent("Primary", isDirectory: true)
        let secondary = scratch.appendingPathComponent("Secondary", isDirectory: true)
        let secondarySub = secondary.appendingPathComponent("Box 2", isDirectory: true)
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondarySub, withIntermediateDirectories: true)

        let primaryPDF = primary.appendingPathComponent("primary.pdf")
        try TestPDFBuilder.textPDFData(pages: ["Primary"]).write(to: primaryPDF)
        try (primaryPDF as NSURL).setResourceValue(["Unread", "1901"], forKey: .tagNamesKey)

        let sec1 = secondarySub.appendingPathComponent("sec1.pdf")
        let sec2 = secondarySub.appendingPathComponent("sec2.pdf")
        try writeCataloguePDF(to: sec1, title: "Secondary One")
        try writeCataloguePDF(to: sec2, title: "Secondary Two")

        let secLegacy = scratch.appendingPathComponent("SecondaryLegacy", isDirectory: true)
        try FileManager.default.createDirectory(at: secLegacy, withIntermediateDirectories: true)
        let secLegacyPDF = secLegacy.appendingPathComponent("legacy.pdf")
        try TestPDFBuilder.textPDFData(pages: ["Secondary Legacy"]).write(to: secLegacyPDF)
        try (secLegacyPDF as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)

        let defaults = makeDefaults()
        XCTAssertNil(RootFolderStore(defaults: defaults).setRoot(primary))
        let primaryIndex = ContentIndexer(url: scratch.appendingPathComponent("primary.sqlite3"))
        let model = NavigationModel(defaults: defaults, indexer: primaryIndex, workspaceCacheDirectory: scratch)
        model.filter = LibraryFilter()
        try await waitUntil { model.displayed.count == 1 && model.library.jpegPartnerScanStatus == .ready }

        model.addArchive(secondary)
        model.addArchive(secLegacy)
        guard model.additionalRoots.count == 2 else { XCTFail("Expected 2 additional roots"); return }
        let secCatEntry = model.additionalRoots[0]
        let secLegEntry = model.additionalRoots[1]
        defer {
            model.removeArchive(secLegEntry)
            model.removeArchive(secCatEntry)
            model.library.start(scope: nil)
            primaryIndex.startIndexing([])
        }
        try await waitUntil {
            model.displayed.count == 4
                && secCatEntry.library.usesCatalogue
                && secCatEntry.library.jpegPartnerScanStatus == .ready
                && secLegEntry.library.jpegPartnerScanStatus == .ready
        }

        let primaryRow = try XCTUnwrap(model.library.files.first)
        let secCatRows = secCatEntry.library.files.sorted { $0.name < $1.name }
        XCTAssertEqual(secCatRows.count, 2)
        let secLegRow = try XCTUnwrap(secLegEntry.library.files.first)

        // (1) DocumentTagActions.copyArchiveLinks on secondary document window succeeds.
        let router = DeepLinkRouter()
        router.nav = model
        let viewer = DocumentViewerModel()
        viewer.load(DocumentSelection(filePaths: [secCatRows[0].path]))
        let docActions = DocumentTagActions(router: router, viewer: viewer)
        docActions.copyArchiveLinks()
        XCTAssertEqual(viewer.tagStatus, NavigationModel.archiveLinksCopiedMessage(count: 1))

        // (2) resolveCatalogueExport routes secondary Catalogue Mode rows to secondary root & refuses mixed.
        if case let .ready(files, root) = model.resolveCatalogueExport(paths: [secCatRows[0].path]) {
            XCTAssertEqual(files.map(\.path), [secCatRows[0].path])
            XCTAssertEqual(root.standardizedFileURL, secCatEntry.store.root?.standardizedFileURL)
        } else {
            XCTFail("Expected secondary catalogue export target to resolve")
        }
        if case let .refusal(message) = model.resolveCatalogueExport(paths: [primaryRow.path, secCatRows[0].path]) {
            XCTAssertEqual(message, NavigationModel.catalogueExportMixedArchives)
        } else {
            XCTFail("Expected mixed archive export refusal")
        }

        // (3) prepareCombinedSegments succeeds on secondary Catalogue Mode rows and refuses mixed selection.
        model.selection = Set(secCatRows.map(\.id))
        XCTAssertTrue(model.canPrepareCombinedSegments)
        model.prepareCombinedSegments()
        try await waitUntil { model.segmentExport != nil || model.segmentExportError != nil }
        XCTAssertNil(model.segmentExportError, "Secondary combined segments failed: \(model.segmentExportError ?? "")")
        XCTAssertEqual(model.segmentExport?.pageCount, 2)
        model.dismissSegmentExport()
        model.showingSegmentExport = false

        model.selection = [primaryRow.id, secCatRows[0].id]
        model.prepareCombinedSegments()
        XCTAssertNotNil(model.segmentExportError)
        model.dismissSegmentExport()
        model.showingSegmentExport = false

        // (4) toggleFlag succeeds on secondary legacy row and mixed legacy rows, and refuses secondary catalogue row cleanly.
        XCTAssertTrue(model.toggleFlag(paths: [secLegRow.path]))
        XCTAssertTrue(model.flags.isFlagged(secLegRow.path))
        XCTAssertTrue(model.toggleFlag(paths: [primaryRow.path, secLegRow.path]))
        XCTAssertTrue(model.flags.isFlagged(primaryRow.path))
        XCTAssertTrue(model.flags.isFlagged(secLegRow.path))
        XCTAssertTrue(model.toggleFlag(paths: [primaryRow.path, secLegRow.path]))
        XCTAssertFalse(model.flags.isFlagged(primaryRow.path))
        XCTAssertFalse(model.flags.isFlagged(secLegRow.path))
        XCTAssertFalse(model.toggleFlag(paths: [secCatRows[0].path]))
        XCTAssertTrue(model.statusMessage.contains("main archive folder"))

        // (5) openContainerLevels(forFolder:) opens for secondary archive folder instead of refusing as outside primary.
        let secSubPath = try XCTUnwrap(secCatEntry.store.discoveredPathPrefix) + "/Box 2"
        model.openContainerLevels(forFolder: secSubPath)
        try await waitUntil { model.containerLevelsDraft != nil }
        XCTAssertEqual(model.containerLevelsDraft?.archivePath, secCatEntry.store.discoveredPathPrefix)
        model.dismissContainerLevels()

        await primaryIndex.closeForTesting()
        await secCatEntry.indexer.closeForTesting()
        await secLegEntry.indexer.closeForTesting()
    }

    // MARK: - S-568: matchFacets Catalogue continuation file-fields & pending .catalogueFields rule

    func testS568MatchFacetsCatalogueContinuationAndPendingCatalogueFieldsRule() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s568-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let pdf = scratch.appendingPathComponent("doc.pdf")
        let ownerID = UUID()
        let contentRev = UUID()
        let docID = UUID()
        try writePDFWithIdentity(to: pdf, fileID: ownerID, contentRevision: contentRev)
        let companionURL = pdf.appendingPathExtension("archivesuite.json")
        let rev = UUID()
        func writeCompanion(fileFieldsJSON: String) throws {
            try Data("""
            {"schema":1,"fileID":"\(ownerID)","contentRevision":"\(contentRev)",
             "revision":"\(rev)","parents":[],"fileFields":{\(fileFieldsJSON)},
             "pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(docID)","role":"searchable"}],
             "documents":[{"id":"\(docID)","ownerFileID":"\(ownerID)","fields":{
              "title":{"state":"value","value":"Charter","fieldRevision":"\(UUID())","origin":"user"}}}]}
            """.utf8).write(to: companionURL)
        }

        let reader = try CatalogueReader(grantedRoot: scratch, rootInstanceID: UUID(), mode: .adopted,
                                         identifyPDF: CataloguePDFIdentity.identify)
        func scanRow() throws -> ArchiveFile {
            let snap = reader.snapshot(.init(relativePDFPaths: ["doc.pdf"], isComplete: true))
            let facts = snap.facts(at: "doc.pdf")
            return ArchiveFile(url: pdf, name: "doc.pdf", fileType: "PDF",
                               tags: DocumentTags.parse(raw: [], labelNumber: nil),
                               contentModified: nil, isCatalogue: true, canCreateCompanion: false,
                               catalogueFacts: facts, catalogueDocuments: [facts])
        }

        try writeCompanion(fileFieldsJSON: "")
        let baseline = try scanRow()
        try writeCompanion(fileFieldsJSON: """
            "ocrPoor":{"state":"value","value":true,"fieldRevision":"\(UUID())","origin":"user"}
            """)
        let withPoor = try scanRow()
        try writeCompanion(fileFieldsJSON: """
            "quality":{"state":"cleared","fieldRevision":"\(UUID())","origin":"user"}
            """)
        let withClearedQuality = try scanRow()

        XCTAssertNotEqual(LibraryChangeSignature.matchFacets(of: baseline),
                          LibraryChangeSignature.matchFacets(of: withPoor),
                          "Toggling fileFields.ocrPoor must change matchFacets")
        XCTAssertNotEqual(LibraryChangeSignature.matchFacets(of: baseline),
                          LibraryChangeSignature.matchFacets(of: withClearedQuality),
                          "Distinguishing nil vs cleared fileFields.quality must change matchFacets")

        // Pending .catalogueFields rule (absent from context.catalogueHits) skips rather than evaluating false.
        var rule = SearchRule(field: .catalogueFields)
        rule.text = "Charter"
        let search = AdvancedSearch(rules: [rule])
        XCTAssertTrue(search.matches(baseline, RuleContext()),
                      "Pending .catalogueFields rule must be skipped (return nil -> match true), not flash empty")
        // Once hits arrive as empty dict, it evaluates false.
        XCTAssertFalse(search.matches(baseline, RuleContext(catalogueHits: [rule.id: [:]])))
    }

    // MARK: - S-569: revealAndSelect with default Read filter = Unread & stale catalogue history on switch

    func testS569RevealAndSelectShowsReadDocumentWhenDefaultFilterIsUnread() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s569-reveal-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let readPDF = scratch.appendingPathComponent("already-read.pdf")
        try TestPDFBuilder.textPDFData(pages: ["Read doc"]).write(to: readPDF)
        try (readPDF as NSURL).setResourceValue(["Read"], forKey: .tagNamesKey)
        let marker = try RootMarker.ensure(at: scratch, kind: .reader, name: "Scratch")

        let defaults = makeDefaults()
        defaults.set(ReadFilter.unread.rawValue, forKey: SettingsKey.readFilterDefault)
        XCTAssertNil(RootFolderStore(defaults: defaults).setRoot(scratch))
        let index = ContentIndexer(url: scratch.appendingPathComponent("index.sqlite3"))
        let model = NavigationModel(defaults: defaults, indexer: index, workspaceCacheDirectory: scratch)
        defer {
            model.library.start(scope: nil)
            index.startIndexing([])
        }
        try await waitUntil { model.library.files.count == 1 }
        // Default read filter hides Read docs initially.
        XCTAssertTrue(model.displayed.isEmpty)

        let error = model.revealAndSelect(rootGUID: marker.guid, relativePath: "already-read.pdf", page: nil)
        XCTAssertNil(error)
        XCTAssertEqual(model.displayed.map(\.name), ["already-read.pdf"])
        XCTAssertEqual(model.selectedFiles.map(\.name), ["already-read.pdf"])
        await index.closeForTesting()
    }

    func testS569SwitchRootClearsCatalogueUndoHistory() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s569-history-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let archiveA = scratch.appendingPathComponent("ArchiveA", isDirectory: true)
        let archiveB = scratch.appendingPathComponent("ArchiveB", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveB, withIntermediateDirectories: true)

        try writeCataloguePDF(to: archiveA.appendingPathComponent("a.pdf"), title: "Alpha")
        let legacyB = archiveB.appendingPathComponent("b.pdf")
        try TestPDFBuilder.textPDFData(pages: ["Beta"]).write(to: legacyB)
        try (legacyB as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)

        let defaults = makeDefaults()
        XCTAssertNil(RootFolderStore(defaults: defaults).setRoot(archiveA))
        let index = ContentIndexer(url: scratch.appendingPathComponent("index.sqlite3"))
        let model = NavigationModel(defaults: defaults, indexer: index, workspaceCacheDirectory: scratch)
        defer {
            model.library.start(scope: nil)
            index.startIndexing([])
        }
        try await waitUntil { model.library.usesCatalogue && model.library.files.count == 1 }

        // Perform a catalogue edit in Archive A to populate catalogue history.
        let rowA = try XCTUnwrap(model.library.files.first)
        model.selection = [rowA.id]
        model.applyCatalogueDocumentField(.title, .set(.text("Alpha Edited")), paths: [rowA.path])
        try await waitUntil { !model.catalogueEditSaving && model.catalogueHistory.undo != nil }
        XCTAssertNotNil(model.catalogueHistoryRootID)
        model.catalogueEditFeedback = "Stale feedback"

        // Switch primary to Legacy Archive B.
        model.adoptChosenRoot(archiveB)
        XCTAssertNil(model.catalogueHistoryRootID)
        XCTAssertNil(model.catalogueHistory.undo)
        XCTAssertNil(model.catalogueEditFeedback)
        XCTAssertTrue(model.catalogueEditFailures.isEmpty)

        // Also verify removePrimaryArchive clears history when removing the sole archive.
        model.adoptChosenRoot(archiveA)
        try await waitUntil { model.library.usesCatalogue && model.catalogueHistory.undo != nil }
        model.removePrimaryArchive()
        XCTAssertNil(model.catalogueHistoryRootID)
        XCTAssertNil(model.catalogueHistory.undo)
        XCTAssertNil(model.catalogueEditFeedback)
        await index.closeForTesting()
    }

    // MARK: - S-570: UI lifecycle / state glitches

    func testS570FileHealthCellViewRemovesEscapeMonitorOnReconfigureAndTeardown() throws {
        let file = ArchiveFile(url: URL(fileURLWithPath: "/tmp/health.pdf"), name: "health.pdf", fileType: "PDF",
                               tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil), contentModified: nil)
        let detail = FileHealthDetail(file: file, status: .unreadable)
        var removedCount = 0
        autoreleasepool {
            let cell = FileHealthCellView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
            cell.onRemoveEscapeMonitorForTesting = { removedCount += 1 }
            cell.configure(detail: detail, onAction: { _ in })
            cell.installEscapeMonitor(for: NSPopover())
            XCTAssertTrue(cell.hasEscapeMonitorForTesting)

            cell.configure(detail: nil, onAction: { _ in })
            XCTAssertFalse(cell.hasEscapeMonitorForTesting, "Reconfiguring cell must remove escapeMonitor")
            XCTAssertEqual(removedCount, 1)

            // Re-arm monitor and let cell deallocate without popoverDidClose firing.
            cell.configure(detail: detail, onAction: { _ in })
            cell.installEscapeMonitor(for: NSPopover())
            XCTAssertTrue(cell.hasEscapeMonitorForTesting)
        }
        XCTAssertEqual(removedCount, 2, "Deallocating FileHealthCellView must remove active escapeMonitor")
    }

    func testS570LegacyMarkReadAndAdvanceDoesNotAdvanceOnFailedWrite() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s570-advance-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let first = scratch.appendingPathComponent("01.pdf")
        let second = scratch.appendingPathComponent("02.pdf")
        try TestPDFBuilder.textPDFData(pages: ["One"]).write(to: first)
        try TestPDFBuilder.textPDFData(pages: ["Two"]).write(to: second)
        try (first as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)
        try (second as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)

        let defaults = makeDefaults()
        XCTAssertNil(RootFolderStore(defaults: defaults).setRoot(scratch))
        let index = ContentIndexer(url: scratch.appendingPathComponent("index.sqlite3"))
        let model = NavigationModel(defaults: defaults, indexer: index, workspaceCacheDirectory: scratch)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: first.path)
            model.library.start(scope: nil)
            index.startIndexing([])
        }
        try await waitUntil { model.displayed.count == 2 }
        let rows = model.displayed.sorted { $0.name < $1.name }

        // Remove the first file on disk so TagWriter fails when trying to mark it Read.
        try FileManager.default.removeItem(at: first)
        model.selection = [rows[0].id]
        model.markReadAndAdvance()
        XCTAssertEqual(model.selection, [rows[0].id],
                       "Selection must stay on the failed row when mark(.read) fails")
        await index.closeForTesting()
    }

    func testS570RefreshContainersKeepsContainerEditSavingUntilPostEditBuildLands() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s570-containers-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let pdf = scratch.appendingPathComponent("a.pdf")
        try TestPDFBuilder.textPDFData(pages: ["A"]).write(to: pdf)
        try (pdf as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)

        let defaults = makeDefaults()
        XCTAssertNil(RootFolderStore(defaults: defaults).setRoot(scratch))
        let index = ContentIndexer(url: scratch.appendingPathComponent("index.sqlite3"))
        let model = NavigationModel(defaults: defaults, indexer: index, workspaceCacheDirectory: scratch)
        defer {
            model.library.start(scope: nil)
            index.startIndexing([])
        }
        try await waitUntil { model.library.files.count == 1 && !model.containerBuildInFlight }

        // Start a pre-edit build, then simulate an edit queueing a forced rebuild while containerEditSaving is true.
        model.refreshContainers(force: true)
        XCTAssertTrue(model.containerBuildInFlight)
        let genBeforeForce = model.containerGeneration
        model.containerEditSaving = true
        model.refreshContainers(force: true)
        XCTAssertTrue(model.containerRebuildPending)
        XCTAssertNotEqual(model.containerGeneration, genBeforeForce,
                          "Forcing a rebuild while one is in flight must bump containerGeneration so the stale build cannot clear containerEditSaving")

        try await waitUntil { !model.containerEditSaving && !model.containerBuildInFlight && !model.containerRebuildPending }
        await index.closeForTesting()
    }

    func testS570OfferNewTagChangesRespectsActiveModalSheets() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s570-tagchanges-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let pdf = scratch.appendingPathComponent("letter.pdf")
        try TestPDFBuilder.textPDFData(pages: ["Letter"]).write(to: pdf)
        try (pdf as NSURL).setResourceValue(["Unread", "OldTag"], forKey: .tagNamesKey)
        _ = try RootMarker.ensure(at: scratch, kind: .reader, name: "Scratch")
        try TagChangeLog.record([TagChange(app: TagChangeLog.notes, from: "OldTag", to: "NewTag")], root: scratch)

        let defaults = makeDefaults()
        XCTAssertNil(RootFolderStore(defaults: defaults).setRoot(scratch))
        let index = ContentIndexer(url: scratch.appendingPathComponent("index.sqlite3"))
        let model = NavigationModel(defaults: defaults, indexer: index, workspaceCacheDirectory: scratch)
        defer {
            model.library.start(scope: nil)
            index.startIndexing([])
        }
        try await waitUntil { model.library.files.count == 1 }

        // With another modal sheet active, offerNewTagChanges must not set showingTagChanges or consume offers.
        model.showingManualReview = true
        await model.offerNewTagChanges()
        XCTAssertFalse(model.tagChangeOffers.isEmpty)
        XCTAssertFalse(model.showingTagChanges)

        // Once the active sheet closes, the offer is still unpresented and can be shown.
        model.showingManualReview = false
        await model.offerNewTagChanges()
        XCTAssertTrue(model.showingTagChanges)
        await index.closeForTesting()
    }

    // MARK: - Helpers

    private func makeDefaults(_ name: String = #function) -> UserDefaults {
        let (defaults, suite) = ThrowawayDefaults.make("ReaderS566ToS570Tests.\(name)")
        addTeardownBlock { ThrowawayDefaults.discard(suite) }
        return defaults
    }

    private func writeCataloguePDF(to url: URL, title: String) throws {
        let fileID = UUID()
        let contentRev = UUID()
        try writePDFWithIdentity(to: url, fileID: fileID, contentRevision: contentRev)
        let docID = UUID()
        try Data("""
        {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentRev)",
         "revision":"\(UUID())","parents":[],"fileFields":{},
         "pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(docID)","role":"searchable"}],
         "documents":[{"id":"\(docID)","ownerFileID":"\(fileID)","fields":{
          "title":{"state":"value","value":"\(title)","fieldRevision":"\(UUID())","origin":"user"}}}]}
        """.utf8).write(to: url.appendingPathExtension("archivesuite.json"))
    }

    private func writePDFWithIdentity(to url: URL, fileID: UUID, contentRevision: UUID) throws {
        let identity = CataloguePDFIdentity(fileID: fileID, contentRevision: contentRevision)
        let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        </rdf:RDF>
        </x:xmpmeta>
        """.utf8)
        var bounds = CGRect(x: 0, y: 0, width: 60, height: 60)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        pdf.addDocumentMetadata(try XCTUnwrap(identity.adding(to: packet)) as CFData)
        pdf.beginPDFPage(nil)
        pdf.fill(bounds.insetBy(dx: 10, dy: 10))
        pdf.endPDFPage()
        pdf.closePDF()
    }

    private func waitUntil(_ condition: () async -> Bool, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Timed out waiting for condition", line: line)
    }
}
