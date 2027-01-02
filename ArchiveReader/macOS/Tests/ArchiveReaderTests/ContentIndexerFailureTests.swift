import SQLite3
import XCTest
@testable import ArchiveReader
@testable import ArchiveCore

/// W23.m9 (failure mode 1) — the indexing driver must not report a clean finish over an index it
/// could not open or could not fully write.
///
/// Before this fix `launch()` did `try? await idx.open()` and every batch write was `try?` too: a
/// dead index produced a pass that extracted every PDF in the library, threw all of it away, cleared
/// `progress` and left an idle status bar. Search then returned `[]` — which in the UI is
/// indistinguishable from "no matches" — and the format-health count read 0, i.e. "nothing needs
/// attention". The driver now carries a typed `Failure` the status bar shows.
///
/// All scratch: a garbage `sqlite3` file under the test bundle's temp dir, and `ArchiveFile`s whose
/// paths need not exist (an unreadable file is a legitimate row: `readable = false`). No corpus.
@MainActor
final class ContentIndexerFailureTests: XCTestCase {

    private func scratchURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cix-\(UUID().uuidString).sqlite3")
    }

    private func removeDB(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    /// 1 KiB of non-header bytes: SQLite opens the file, then fails on the first statement.
    private func writeGarbage(to url: URL) throws {
        try Data(repeating: 0x5A, count: 1024).write(to: url)
    }

    private func file(_ path: String) -> ArchiveFile {
        let url = URL(fileURLWithPath: path)
        return ArchiveFile(url: url, name: url.lastPathComponent, fileType: "PDF",
                           tags: DocumentTags.parse(raw: [], labelNumber: nil),
                           contentModified: Date(timeIntervalSince1970: 1))
    }

    /// Poll a main-actor condition — the pass runs detached, so its completion is observed, not awaited.
    private func wait(_ label: String, timeout: TimeInterval = 5,
                      until condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for \(label)")
    }

    // MARK: - Queries

    /// A query over an unopenable index must record `unavailable` rather than quietly answering "none".
    func testQueryOnUnopenableIndexReportsUnavailable() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        try writeGarbage(to: url)
        let indexer = ContentIndexer(url: url)

        let hits = await indexer.search("chafee")
        XCTAssertTrue(hits.isEmpty)
        guard case .unavailable = indexer.failure else {
            return XCTFail("expected .unavailable, got \(String(describing: indexer.failure))")
        }
        XCTAssertFalse(indexer.failure?.message.isEmpty ?? true, "the status bar needs a line to show")
    }

    /// Format health goes through the same seam: a 0 count over a dead index would read as
    /// "nothing needs attention".
    func testFormatHealthOnUnopenableIndexReportsUnavailable() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        try writeGarbage(to: url)
        let indexer = ContentIndexer(url: url)

        let statuses = await indexer.formatStatuses(for: ["/corpus/a.pdf"])
        let count = await indexer.needsAttentionCount(among: ["/corpus/a.pdf"])
        XCTAssertTrue(statuses.isEmpty)
        XCTAssertEqual(count, 0)
        guard case .unavailable = indexer.failure else {
            return XCTFail("expected .unavailable, got \(String(describing: indexer.failure))")
        }
    }

    /// A healthy index must stay healthy-looking — no false alarm in the status bar.
    func testHealthyQueryLeavesNoFailure() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        let indexer = ContentIndexer(url: url)
        let hits = await indexer.search("chafee")
        XCTAssertTrue(hits.isEmpty)          // empty index, genuinely no matches
        XCTAssertNil(indexer.failure)
    }

    // MARK: - Passes

    /// An indexing pass over an unopenable index must end in `unavailable`, not in a clean idle.
    func testPassOnUnopenableIndexReportsUnavailable() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        try writeGarbage(to: url)
        let indexer = ContentIndexer(url: url)

        indexer.startIndexing([file("/corpus/a.pdf"), file("/corpus/b.pdf")])
        await wait("the pass to report a failure") { indexer.failure != nil }
        guard case .unavailable = indexer.failure else {
            return XCTFail("expected .unavailable, got \(String(describing: indexer.failure))")
        }
        XCTAssertNil(indexer.progress, "a failed pass must still settle the progress indicator")
    }

    /// The recovery arc end to end: a dead index reports unavailable; once the file is replaced a
    /// pass succeeds, writes its rows, and clears the failure. (Both halves matter — a flag that
    /// never clears would put a permanent warning in the status bar.)
    func testSuccessfulPassAfterRecoveryClearsTheFailure() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        try writeGarbage(to: url)
        let indexer = ContentIndexer(url: url)

        _ = await indexer.search("chafee")
        XCTAssertNotNil(indexer.failure, "precondition: the corrupt file is reported")

        // Replace the bad file (truncating to empty is a valid empty DB — no delete API needed).
        try Data().write(to: url)
        indexer.startIndexing([file("/corpus/a.pdf")])
        await wait("the pass to clear the failure") { indexer.failure == nil && indexer.progress == nil }

        // And it really wrote: the row is there, flagged unreadable (the path doesn't exist).
        let statuses = await indexer.formatStatuses(for: ["/corpus/a.pdf"])
        XCTAssertEqual(statuses[UTF8Key("/corpus/a.pdf")], .unreadable)
        XCTAssertNil(indexer.failure)
    }

    /// The outcome → published-state mapping, checked directly. There is no portable way to make
    /// SQLite fail a *write* on demand (short of corrupting an open file, which is undefined
    /// behaviour), so the `.rowsDropped` count from the two flush sites is verified here rather than
    /// through a forced mid-pass failure.
    func testOutcomeMapsToTheStateTheStatusBarShows() {
        XCTAssertNil(ContentIndexer.Outcome.ok.failure, "a clean pass must clear an earlier failure")
        XCTAssertEqual(ContentIndexer.Outcome.rowsDropped(500).failure, .incomplete(rows: 500))
        XCTAssertEqual(ContentIndexer.Outcome.couldNotOpen("file is not a database").failure,
                       .unavailable(detail: "file is not a database"))
    }

    /// `Failure` messages are what the status bar renders — they must be non-empty and singular/plural
    /// correct, since a "1 files missing" line is the kind of thing nobody re-reads.
    func testFailureMessagesReadCorrectly() {
        XCTAssertTrue(ContentIndexer.Failure.incomplete(rows: 1).message.contains("1 file missing"))
        XCTAssertTrue(ContentIndexer.Failure.incomplete(rows: 7).message.contains("7 files missing"))
        XCTAssertFalse(ContentIndexer.Failure.unavailable(detail: "file is not a database").message.isEmpty)
        XCTAssertTrue(ContentIndexer.Failure.unavailable(detail: "file is not a database")
            .detail.contains("file is not a database"), "the SQLite reason belongs in the tooltip")
    }

    // MARK: S-768(2) — SQLite RAISE(ABORT) trigger-injected mid-pass write failures

    private func execSQL(_ sql: String, at url: URL) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if let errMsg {
            let msg = String(cString: errMsg)
            sqlite3_free(errMsg)
            XCTFail("sqlite3_exec failed (\(rc)): \(msg)")
        }
        XCTAssertEqual(rc, SQLITE_OK)
    }

    /// S-768(2): A real mid-pass `upsertBatch` SQLite write failure on the second row of a multi-row
    /// batch rolls back the entire batch (no partial commit of row 1), surfaces `.incomplete(rows: 2)`,
    /// and clears once the fault is removed.
    func testTriggerInjectedUpsertBatchFailureSurfacesIncompleteAndRecovers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cix-trig-upsert-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdf1 = dir.appendingPathComponent("doc1.pdf")
        let pdf2 = dir.appendingPathComponent("doc2.pdf")
        try TestPDFBuilder.write(pages: ["triggerupserttoken1"], to: pdf1)
        try TestPDFBuilder.write(pages: ["triggerupserttoken2"], to: pdf2)
        let dbURL = dir.appendingPathComponent("index.sqlite3")

        // Initialize schema first, then inject a BEFORE INSERT trigger that aborts only on doc2.pdf.
        let seed = ContentIndex(url: dbURL)
        try await seed.open()
        await seed.close()
        execSQL("CREATE TRIGGER fail_upsert BEFORE INSERT ON files WHEN NEW.path LIKE '%doc2.pdf' BEGIN SELECT RAISE(ABORT, 'injected upsert failure'); END;", at: dbURL)

        let indexer = ContentIndexer(url: dbURL)
        let rows = [pdf1, pdf2].map {
            ArchiveFile(url: $0, name: $0.lastPathComponent, fileType: "pdf",
                        tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                        contentModified: Date(timeIntervalSince1970: 1))
        }
        indexer.startIndexing(rows)
        await wait("upsertBatch trigger failure to surface") { indexer.failure != nil && indexer.progress == nil }
        XCTAssertEqual(indexer.failure, .incomplete(rows: 2))
        // Immediately verify doc1.pdf was rolled back rather than partially committed.
        let partialHits = await indexer.search("triggerupserttoken1")
        XCTAssertTrue(partialHits.isEmpty, "rolled-back batch must not leave doc1.pdf partially committed")

        // Drop the trigger and re-index: failure clears and both PDFs become searchable.
        execSQL("DROP TRIGGER fail_upsert;", at: dbURL)
        indexer.startIndexing(rows)
        await wait("recovery pass to clear failure") { indexer.failure == nil && indexer.progress == nil }
        let hits1 = await indexer.search("triggerupserttoken1")
        let hits2 = await indexer.search("triggerupserttoken2")
        XCTAssertEqual(hits1, [pdf1.path])
        XCTAssertEqual(hits2, [pdf2.path])
        await indexer.closeForTesting()
    }

    /// S-768(2): A real mid-pass `deletePaths` SQLite failure during dataless purge (via
    /// `BEFORE DELETE ON files` `RAISE(ABORT)` trigger) surfaces `.incomplete(rows:)`.
    func testTriggerInjectedDeletePathsFailureOnDatalessPurgeSurfacesIncomplete() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cix-trig-delete-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdf = dir.appendingPathComponent("doc.pdf")
        try TestPDFBuilder.write(pages: ["triggerdeletetoken"], to: pdf)
        let dbURL = dir.appendingPathComponent("index.sqlite3")

        let indexer = ContentIndexer(url: dbURL)
        let localRow = ArchiveFile(url: pdf, name: "doc.pdf", fileType: "pdf",
                                   tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                                   contentModified: Date(timeIntervalSince1970: 1), isDataless: false)
        let datalessRow = ArchiveFile(url: pdf, name: "doc.pdf", fileType: "pdf",
                                      tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                                      contentModified: Date(timeIntervalSince1970: 1), isDataless: true)

        let passesBefore = indexer.completedPassesForTesting
        indexer.startIndexing([localRow])
        await wait("initial index") { indexer.completedPassesForTesting > passesBefore && indexer.isIdleForTesting }
        let initialHits = await indexer.search("triggerdeletetoken")
        XCTAssertEqual(initialHits, [pdf.path])

        execSQL("CREATE TRIGGER fail_delete BEFORE DELETE ON files BEGIN SELECT RAISE(ABORT, 'injected delete failure'); END;", at: dbURL)
        let passes2 = indexer.completedPassesForTesting
        indexer.startIndexing([datalessRow])
        await wait("deletePaths trigger failure") { indexer.completedPassesForTesting > passes2 && indexer.isIdleForTesting }
        XCTAssertEqual(indexer.failure, .incomplete(rows: 1))

        execSQL("DROP TRIGGER fail_delete;", at: dbURL)
        let passes3 = indexer.completedPassesForTesting
        indexer.startIndexing([datalessRow])
        await wait("dataless purge recovery") { indexer.completedPassesForTesting > passes3 && indexer.isIdleForTesting }
        XCTAssertNil(indexer.failure)
        let afterHits = await indexer.search("triggerdeletetoken")
        XCTAssertTrue(afterHits.isEmpty)
        await indexer.closeForTesting()
    }

    /// S-768(2): A real `syncCatalogue` SQLite failure on the second document of a multi-document
    /// transaction throws `IndexError.sql`, rolls back the earlier insert cleanly, and recovers once dropped.
    func testTriggerInjectedSyncCatalogueFailureThrowsAndRollsBack() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        let idx = ContentIndex(url: url)
        try await idx.open()
        let doc1ID = UUID(), doc2ID = UUID()
        execSQL("CREATE TRIGGER fail_cat BEFORE INSERT ON catalogue_documents WHEN NEW.document_id = '\(doc2ID.uuidString)' BEGIN SELECT RAISE(ABORT, 'injected catalogue failure'); END;", at: url)

        let docs: [UTF8Key: [UUID: CatalogueIndexedDocument]] = [
            UTF8Key("/scratch/adopted1.pdf"): [
                doc1ID: CatalogueIndexedDocument(companionSHA256: Data([0x01]), fields: "cataloguefieldtoken1")
            ],
            UTF8Key("/scratch/adopted2.pdf"): [
                doc2ID: CatalogueIndexedDocument(companionSHA256: Data([0x02]), fields: "cataloguefieldtoken2")
            ],
        ]
        let adopting: Set<UTF8Key> = [UTF8Key("/scratch/adopted1.pdf"), UTF8Key("/scratch/adopted2.pdf")]
        do {
            _ = try await idx.syncCatalogue(docs, adopting: adopting, returningToLegacy: [])
            XCTFail("syncCatalogue must throw when second catalogue_documents insert is aborted by trigger")
        } catch ContentIndex.IndexError.sql(let message) {
            XCTAssertTrue(message.contains("injected catalogue failure"), "unexpected error: \(message)")
        }

        // Immediately verify the rolled-back transaction left zero partial rows.
        let pathsAfterFailure = await idx.existingCataloguePaths()
        XCTAssertTrue(pathsAfterFailure.isEmpty, "rolled-back syncCatalogue must not leave adopted1.pdf committed")

        execSQL("DROP TRIGGER fail_cat;", at: url)
        let synced = try await idx.syncCatalogue(docs, adopting: adopting, returningToLegacy: [])
        XCTAssertGreaterThan(synced, 0)
        await idx.close()
    }
}
