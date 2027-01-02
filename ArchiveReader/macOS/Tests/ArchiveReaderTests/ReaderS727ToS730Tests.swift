import AppKit
import ArchiveCore
import ArchiveCoreUI
import CoreGraphics
import Foundation
import PDFKit
import SQLite3
import XCTest
@testable import ArchiveReader

@MainActor
final class ReaderS727ToS730Tests: XCTestCase {

    // MARK: - S-727: Inspector DateFacets early-exit, Selection caches, persistSelection, triage O(1)

    func testS727DateFacetsEarlyExitsOnLargeMixedSelection() {
        var rows: [ArchiveFile] = []
        rows.reserveCapacity(50_000)
        for i in 0..<50_000 {
            let year = i % 2 == 0 ? "1958" : "1962"
            let sent = i % 2 == 0 ? "Sent With 1959" : "Sent With 1963"
            rows.append(ArchiveFile(
                url: URL(fileURLWithPath: "/corpus/doc-\(i).pdf"),
                name: "doc-\(i).pdf", fileType: "PDF",
                tags: DocumentTags.parse(raw: ["Unread", year, sent], labelNumber: nil),
                contentModified: nil
            ))
        }
        let start = CFAbsoluteTimeGetCurrent()
        let facets = TagEditorView.DateFacets(rows)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(facets.texts[.own], .some(nil))
        XCTAssertEqual(facets.texts[.sentWith], .some(nil))
        XCTAssertLessThan(elapsed, 0.05, "DateFacets should early-exit on mixed dates in microseconds, took \(elapsed)s")

        // Homogeneous case still reports exact shared values.
        let same = [rows[0], rows[2]]
        let sameFacets = TagEditorView.DateFacets(same)
        XCTAssertEqual(sameFacets.texts[.own], .some("1958"))
        XCTAssertEqual(sameFacets.texts[.sentWith], .some("1959"))
    }

    func testS727SelectionCachesPersistSelectionCapAndTriageAdvance() {
        let defaults = makeDefaults()
        let model = NavigationModel(defaults: defaults)
        var files: [ArchiveFile] = []
        files.reserveCapacity(600)
        for i in 0..<600 {
            let tag = i == 599 ? "Unread" : "Read"
            files.append(ArchiveFile(
                url: URL(fileURLWithPath: "/corpus/f-\(String(format: "%04d", i)).pdf"),
                name: "f-\(String(format: "%04d", i)).pdf", fileType: "PDF",
                tags: DocumentTags.parse(raw: [tag], labelNumber: nil),
                contentModified: nil
            ))
        }
        model.library.replaceFiles(files)
        model.filter = LibraryFilter()
        model.recompute()

        // Selecting > 500 rows clears persisted selection without serializing > 500 URLs,
        // and updates cached selection summary flags accurately.
        model.selection = Set(files.map(\.id))
        model.persistSelection()
        XCTAssertNil(defaults.stringArray(forKey: "ar.lastSelection"),
                     "persistSelection must not store > 500 URLs")
        XCTAssertTrue(model.selectionHasUnread)
        XCTAssertTrue(model.selectionHasRead)
        XCTAssertTrue(model.selectionAllSegmentPDFs)
        XCTAssertFalse(model.selectionAllPoorOCR)

        // S-729: Visit.selection is also capped at maxPersistedSelection.
        XCTAssertTrue(model.visit.selection.isEmpty,
                      "Visit.selection must not retain > maxPersistedSelection URLs")

        // Triage advance uses currentSelectionPositions() cleanly.
        model.selection = [files[0].id]
        XCTAssertEqual(model.visit.selection, [files[0].id])
        model.selectNextUnread()
        XCTAssertEqual(model.selection, [files[599].id])
    }

    func testS727CatalogueItemFieldsTextCacheAndLightweightDateFilter() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s727-cat-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let pdf = scratch.appendingPathComponent("letter.pdf")
        let fileID = UUID()
        let contentRev = UUID()
        let docID = UUID()
        try writePDFWithIdentity(to: pdf, fileID: fileID, contentRevision: contentRev)
        try Data("""
        {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentRev)",
         "revision":"\(UUID())","parents":[],"fileFields":{},
         "pages":[{"id":"\(UUID())","physicalIndex":0,"documentID":"\(docID)","role":"searchable"}],
         "documents":[{"id":"\(docID)","ownerFileID":"\(fileID)","fields":{
          "title":{"state":"value","value":"Port Ledger","fieldRevision":"\(UUID())","origin":"user"},
          "documentDate":{"state":"value","value":{"date":"1958-03-12","uncertain":false},"fieldRevision":"\(UUID())","origin":"user"},
          "subjects":{"state":"value","value":["Maritime","Customs"],"fieldRevision":"\(UUID())","origin":"user"}}}]}
        """.utf8).write(to: pdf.appendingPathExtension("archivesuite.json"))

        let reader = try CatalogueReader(grantedRoot: scratch, rootInstanceID: UUID(), mode: .adopted,
                                         identifyPDF: CataloguePDFIdentity.identify)
        let snap = reader.snapshot(.init(relativePDFPaths: ["letter.pdf"], isComplete: true))
        let facts = snap.facts(at: "letter.pdf")
        let row = ArchiveFile(url: pdf, name: "letter.pdf", fileType: "PDF",
                              tags: DocumentTags.parse(raw: [], labelNumber: nil),
                              contentModified: nil, isCatalogue: true, canCreateCompanion: false,
                              catalogueFacts: facts, catalogueDocuments: [facts])

        XCTAssertEqual(row.catalogueItemFieldsText, "Port Ledger")
        XCTAssertEqual(row.catalogueItemFieldsText, "Port Ledger")

        var filter = LibraryFilter()
        filter.dateFromYear = 1958
        filter.dateToYear = 1958
        filter.subjects = ["maritime"]
        XCTAssertEqual(filter.matchingDateRoles(row), [.own])
        XCTAssertTrue(filter.matches(row))

        filter.dateFromYear = 1960
        filter.dateToYear = 1965
        XCTAssertTrue(filter.matchingDateRoles(row).isEmpty)
        XCTAssertFalse(filter.matches(row))

        var dateRule = SearchRule(field: .date, op: .between)
        dateRule.text = "1958"
        dateRule.text2 = "1958"
        let search = AdvancedSearch(rules: [dateRule]).prepared()
        XCTAssertTrue(search.matchesPrepared(row, RuleContext()))
    }

    // MARK: - S-728: DocumentViewerModel caches & ReaderManualReviewObservationCache

    func testS728FormatNoteAndPageLinksAreCachedPerDocument() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s728-viewer-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let pdfURL = scratch.appendingPathComponent("image-only.pdf")
        try writeImageOnlyPDF(to: pdfURL, pageCount: 20)

        let viewer = DocumentViewerModel(persists: false, pageTurns: PageTurnStore(url: nil), thumbnailer: nil)
        viewer.load(DocumentSelection(filePaths: [pdfURL.path]))
        XCTAssertNil(viewer.cachedFormatNote)
        let first = viewer.formatNote
        XCTAssertNotNil(first)
        XCTAssertNotNil(viewer.cachedFormatNote)
        for _ in 0..<60 {
            XCTAssertEqual(viewer.formatNote, first)
        }
        // Page links populate and reuse cache.
        XCTAssertNil(viewer.cachedPageLinks)
        _ = viewer.pageLinks
        XCTAssertNotNil(viewer.cachedPageLinks)
        // Changing contentRevision invalidates both caches.
        viewer.contentRevision += 1
        XCTAssertNil(viewer.cachedFormatNote)
        XCTAssertNil(viewer.cachedPageLinks)
    }

    func testS728ManualReviewObservationCacheDecodesOncePerDraftRevision() throws {
        let sourceID = UUID()
        let obs = ReaderManualReviewObservation.legacy(["Unread", "1958", "Finance"], nil)
        let data = try JSONEncoder().encode(obs)
        let page = ManualReviewDraft.Page(sourceID: sourceID, physicalIndices: [0])
        let draft = ManualReviewDraft(
            kind: .pdfs,
            root: URL(fileURLWithPath: "/tmp", isDirectory: true),
            sources: [],
            pages: [page],
            inputObservations: [sourceID: data]
        )
        let cache = ReaderManualReviewObservationCache()
        for _ in 0..<25 {
            let details = cache.sourceDetails(for: draft, page: page)
            XCTAssertEqual(details, ["1958", "Finance"])
            XCTAssertEqual(cache.archivedRotation(for: draft, page: page), 0)
        }
        XCTAssertEqual(cache.decodeCountForTesting, 1,
                       "Observation JSON must be decoded once per draft revision, not on every cell render")
    }

    // MARK: - S-729: DarkPageImages stable cache, resetForAdoptedRoot, PageTurnStore async load & cap

    func testS729DarkPageImagesKeyedCacheReusesAcrossDistinctCGImageInstancesAndClearsOnInvertOff() throws {
        DarkPageImages.clearCache()
        let img1 = try makeSolidCGImage(width: 16, height: 16)
        let img2 = try makeSolidCGImage(width: 16, height: 16)
        XCTAssertFalse(img1 === img2)

        let dark1 = DarkPageImages.darkened(img1, cacheKey: "stable-tile-key")
        let dark2 = DarkPageImages.darkened(img2, cacheKey: "stable-tile-key")
        XCTAssertTrue(dark1 === dark2,
                      "Stable cache key must hit even when scrolled-back tile decodes a fresh CGImage")

        let viewer = DocumentViewerModel(persists: false, pageTurns: PageTurnStore(url: nil), thumbnailer: nil)
        viewer.invertingImages = true
        viewer.invertingImages = false   // clears DarkPageImages caches
        let dark3 = DarkPageImages.darkened(img2, cacheKey: "stable-tile-key")
        XCTAssertFalse(dark1 === dark3, "Turning Invert Image Colors off must clear cached dark bitmaps")
    }

    func testS729ResetForAdoptedRootClearsOldCachesAndBumpsFormatGeneration() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s729-reset-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let rootA = scratch.appendingPathComponent("A", isDirectory: true)
        let rootB = scratch.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let defaults = makeDefaults()
        XCTAssertNil(RootFolderStore(defaults: defaults).setRoot(rootA))
        let index = ContentIndexer(url: scratch.appendingPathComponent("index.sqlite3"))
        let model = NavigationModel(defaults: defaults, indexer: index, workspaceCacheDirectory: scratch)
        defer {
            model.library.start(scope: nil)
            index.startIndexing([])
        }

        // Seed stale caches from Root A.
        let genBefore = model.formatGeneration
        model.formatStatuses = [UTF8Key("/old/a.pdf"): .unreadable]
        model.classifications = [UTF8Key("/old/a.pdf"): "Document Start"]
        model.itemFields = [UTF8Key("/old/a.pdf"): IndexedItemFields()]
        model.allSubjectsCache = ["OldSubject"]
        model.subjectSpellingByKey = ["oldsubject": "OldSubject"]
        model.filledSnippetPaths = [UTF8Key("/old/a.pdf")]
        _ = model.tagsWindow
        XCTAssertNotNil(model.tagsWindowModel)

        model.adoptChosenRoot(rootB)

        XCTAssertGreaterThan(model.formatGeneration, genBefore)
        XCTAssertTrue(model.formatStatuses.isEmpty)
        XCTAssertTrue(model.classifications.isEmpty)
        XCTAssertTrue(model.itemFields.isEmpty)
        XCTAssertTrue(model.smartFolderBasis.isEmpty)
        XCTAssertTrue(model.allSubjectsCache.isEmpty)
        XCTAssertTrue(model.subjectSpellingByKey.isEmpty)
        XCTAssertTrue(model.filledSnippetPaths.isEmpty)
        XCTAssertNil(model.tagsWindowModel)
        await index.closeForTesting()
    }

    func testS729PageTurnStoreAsyncInitDoesNotBlockMainActorUnderSQLiteLockAndBoundsRecords() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s729-pageturn-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let dbURL = scratch.appendingPathComponent("turns.sqlite3")

        // Seed schema first, then hold a write lock on another SQLite connection.
        let seeder = PageTurnStore(url: dbURL)
        let stamp = PreviewImagePrefetcher.FileStamp(
            size: 100, modifiedSeconds: 1, modifiedNanoseconds: 0,
            inode: 1, device: 1, birthSeconds: 1, birthNanoseconds: 0, isDataless: false
        )
        seeder.noteOpened(path: "/tmp/doc.pdf", stamp: stamp)
        seeder.flush()

        var lockDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &lockDB, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { if let lockDB { _ = sqlite3_exec(lockDB, "ROLLBACK;", nil, nil, nil); sqlite3_close_v2(lockDB) } }
        XCTAssertEqual(sqlite3_exec(lockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)

        let start = CFAbsoluteTimeGetCurrent()
        let asyncStore = PageTurnStore(url: dbURL, loadAsynchronously: true)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 0.2, "Async PageTurnStore init must not block @MainActor waiting on SQLite lock")

        _ = sqlite3_exec(lockDB, "ROLLBACK;", nil, nil, nil)
        await asyncStore.waitForInitialLoad()
        XCTAssertNotNil(asyncStore.readingPlace(path: "/tmp/doc.pdf", stamp: stamp))

        // Verify in-memory reading record cap.
        let memStore = PageTurnStore(url: nil)
        for i in 0..<(PageTurnStore.maxReadingRecords + 50) {
            memStore.noteOpened(path: "/tmp/doc-\(i).pdf", stamp: stamp,
                                at: Date(timeIntervalSince1970: Double(i)))
        }
        XCTAssertLessThanOrEqual(memStore.readingRecordCount, PageTurnStore.maxReadingRecords)
    }

    // MARK: - S-730: Cancelled background builds, smart-folder counts, and capped/cancellable link copies

    func testS730ArchiveLinkWriterCapsThumbnailsAndHonoursCancellation() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("s730-links-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        var files: [ArchiveFile] = []
        for i in 0..<5 {
            let pdf = scratch.appendingPathComponent("doc-\(i).pdf")
            try TestPDFBuilder.textPDFData(pages: ["Page \(i)"]).write(to: pdf)
            files.append(ArchiveFile(url: pdf, name: "doc-\(i).pdf", fileType: "PDF",
                                     tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                                     contentModified: nil))
        }
        let marker = RootMarker(guid: UUID(), name: "Scratch", kind: .reader, createdAt: Date())
        let thumbDir = scratch.appendingPathComponent("thumbs", isDirectory: true)
        let thumbnailer = PDFThumbnailer(cacheDirectory: thumbDir, diskBudgetBytes: 10 * 1024 * 1024)

        // With maxThumbnails = 2, all 5 links are written but at most 2 carry base64 thumbnails.
        let item = await ArchiveLinkWriter.pasteboardItem(
            for: files, rootPath: scratch.path, marker: marker,
            thumbnailer: thumbnailer, maxThumbnails: 2
        )
        let pasteboardType = NSPasteboard.PasteboardType(ArchiveLinkUTI.type)
        let jsonData = try XCTUnwrap(item.data(forType: pasteboardType))
        let payload = try JSONDecoder().decode(ArchiveLinkPayload.self, from: jsonData)
        XCTAssertEqual(payload.entries.count, 5)
        let thumbCount = payload.entries.filter { $0.thumbPNGBase64 != nil }.count
        XCTAssertEqual(thumbCount, 2, "Thumbnail rendering must obey maxThumbnails cap")

        // Pre-cancelled task exits immediately without rendering thumbnails.
        let cancelledTask = Task<Data?, Never> {
            let cancelledItem = await ArchiveLinkWriter.pasteboardItem(
                for: files, rootPath: scratch.path, marker: marker,
                thumbnailer: thumbnailer, maxThumbnails: 5
            )
            return cancelledItem.data(forType: pasteboardType)
        }
        cancelledTask.cancel()
        let rawCancelled = await cancelledTask.value
        let cancelledData = try XCTUnwrap(rawCancelled)
        let cancelledPayload = try JSONDecoder().decode(ArchiveLinkPayload.self, from: cancelledData)
        XCTAssertLessThan(cancelledPayload.entries.count, 5)
    }

    func testS730RecomputeInBackgroundAndSmartFolderCountsCancelSupersededTasks() async throws {
        let defaults = makeDefaults()
        let model = NavigationModel(defaults: defaults)
        var files: [ArchiveFile] = []
        files.reserveCapacity(1_200)
        for i in 0..<1_200 {
            files.append(ArchiveFile(
                url: URL(fileURLWithPath: "/corpus/d-\(i).pdf"),
                name: "d-\(i).pdf", fileType: "PDF",
                tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                contentModified: nil
            ))
        }
        model.library.replaceFiles(files)
        model.filter = LibraryFilter()

        model.recomputeInBackground()
        let firstBuild = try XCTUnwrap(model.listBuild)
        model.recomputeInBackground()
        XCTAssertTrue(firstBuild.isCancelled, "Superseded listBuild task must be cancelled")
        await model.listPresented()
        XCTAssertEqual(model.displayed.count, 1_200)

        model.refreshSmartFolderCounts()
        let firstCount = try XCTUnwrap(model.smartFolderCountTask)
        model.refreshSmartFolderCounts()
        XCTAssertTrue(firstCount.isCancelled, "Superseded smartFolderCountTask must be cancelled")
        await model.smartFolderCountTask?.value
    }

    // MARK: - Helpers

    private func makeDefaults(_ name: String = #function) -> UserDefaults {
        let (defaults, suite) = ThrowawayDefaults.make("ReaderS727ToS730Tests.\(name)")
        addTeardownBlock { ThrowawayDefaults.discard(suite) }
        return defaults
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

    private func writeImageOnlyPDF(to url: URL, pageCount: Int) throws {
        var bounds = CGRect(x: 0, y: 0, width: 60, height: 60)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        for _ in 0..<pageCount {
            pdf.beginPDFPage(nil)
            pdf.fill(bounds.insetBy(dx: 10, dy: 10))
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }

    private func makeSolidCGImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.7, green: 0.7, blue: 0.7, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }
}
