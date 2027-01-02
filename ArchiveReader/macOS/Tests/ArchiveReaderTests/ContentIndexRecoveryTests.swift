import XCTest
import SQLite3
@testable import ArchiveReader

/// W23.m9 — `ContentIndex.open()` must be all-or-nothing.
///
/// `sqlite3_open_v2` is lazy: it hands back a live handle for a file it has not read yet, so a
/// corrupt/foreign cache file opens *successfully* and then fails on the first PRAGMA with
/// "file is not a database". Before this fix `open()` threw with `db` still non-nil, and since
/// `open()` short-circuits on `db != nil`, every later `open()` returned "success" without ever
/// completing setup — the index was poisoned until the process restarted, and because the corrupt
/// file is still there next launch, permanently.
///
/// All scratch: a `sqlite3` file under the test bundle's temp dir. No corpus, no app, no network.
final class ContentIndexRecoveryTests: XCTestCase {

    /// A scratch DB URL plus a cleanup closure covering the -wal/-shm sidecars.
    private func scratchURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ci-recovery-\(UUID().uuidString).sqlite3")
    }

    private func removeDB(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    /// 1 KiB of non-header bytes — enough that SQLite's header check fails outright (an *empty*
    /// file is a valid empty database, so it would not reproduce anything).
    private func writeGarbage(to url: URL) throws {
        try Data(repeating: 0x5A, count: 1024).write(to: url)
    }

    func testCacheWithHeadersInTheBodyIsInvalidatedAlongWithFreshnessStamps() async throws {
        let url = scratchURL()
        defer { removeDB(url) }
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        let sql = """
            CREATE TABLE files(path TEXT PRIMARY KEY, mtime REAL, inode INTEGER, size INTEGER, page_count INTEGER,
                has_text INTEGER, readable INTEGER, header_fields TEXT, user_fields TEXT, is_catalogue INTEGER);
            CREATE VIRTUAL TABLE fts USING fts5(body, classification, name, fields, path UNINDEXED);
            INSERT INTO files(path, mtime) VALUES('/memo.pdf', 42);
            INSERT INTO fts(rowid, body, path) VALUES(1, 'Google Gemini archival memorandum', '/memo.pdf');
            """
        XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        let index = ContentIndex(url: url)
        try await index.open()
        let dirty = await index.needsIndex(path: "/memo.pdf", mtime: 42)
        let stale = await index.search("Gemini")
        XCTAssertTrue(dirty)
        XCTAssertTrue(stale.isEmpty)
        try await index.upsert(path: "/memo.pdf", mtime: 42, name: "memo.pdf", classification: nil,
                               body: "archival memorandum", processingHeader: "Google Gemini")
        await index.close()
        try await index.open()
        let body = await index.search("memorandum")
        let stillDirty = await index.needsIndex(path: "/memo.pdf", mtime: 42)
        XCTAssertEqual(body, ["/memo.pdf"])
        XCTAssertFalse(stillDirty, "new schema stays warm after reopening")
        await index.close()
    }

    // MARK: - The half-open handle

    /// A setup failure must throw AND leave nothing behind, so the retry after the bad file is
    /// replaced actually opens. Pre-fix the second `open()` returned immediately (handle non-nil)
    /// and the `upsert` then failed with "file is not a database" — RED on the write below.
    func testSetupFailureLeavesNoHalfOpenHandle() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        try writeGarbage(to: url)
        let idx = ContentIndex(url: url)

        do {
            try await idx.open()
            XCTFail("open() must throw on a file that is not a database")
        } catch {
            // Expected: the first statement inside open() fails.
        }

        // The cache is disposable, so recovery in the real app is "replace the file and reopen".
        // Truncating to empty is a valid empty DB and needs no delete API.
        try Data().write(to: url)
        try await idx.open()                     // pre-fix: a no-op that "succeeds" on the dead handle
        try await idx.upsert(path: "/a.pdf", mtime: 1, name: "a.pdf",
                             classification: "Document Start", body: "Chafee budget memorandum")
        let hits = await idx.search("memorandum")
        XCTAssertEqual(hits, ["/a.pdf"], "a reopened index must be writable and searchable")
        await idx.close()
    }

    /// The narrower invariant on its own: after a failed `open()` the actor must behave as *closed*,
    /// not as open-but-broken. Reading through the public surface (a query that would need a handle)
    /// keeps this a behaviour check rather than a peek at a private field.
    func testFailedOpenLeavesTheIndexClosedNotPoisoned() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        try writeGarbage(to: url)
        let idx = ContentIndex(url: url)

        for attempt in 1...3 {
            do {
                try await idx.open()
                XCTFail("open() attempt \(attempt) must keep throwing while the file is corrupt")
            } catch {}
        }
        // Still corrupt, so every read degrades to empty — but it degrades *while reporting the
        // failure*, which is what the indexer's `Failure` state is built on.
        let count = await idx.indexedCount()
        XCTAssertEqual(count, 0)

        try Data().write(to: url)
        try await idx.open()
        try await idx.upsert(path: "/b.pdf", mtime: 2, name: "b.pdf", classification: nil, body: "recovered")
        let after = await idx.indexedCount()
        XCTAssertEqual(after, 1, "the third failed open must not have blocked recovery")
        await idx.close()
    }

    /// `close()` must also be re-entrant safe, and reopening after an explicit close must work —
    /// the same `discardHandle()` path the failure branch uses.
    func testCloseIsIdempotentAndReopenWorks() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        let idx = ContentIndex(url: url)
        try await idx.open()
        try await idx.upsert(path: "/a.pdf", mtime: 1, name: "a.pdf", classification: nil, body: "kept across a close")
        await idx.close()
        await idx.close()                        // second close must not touch a freed handle
        try await idx.open()
        let hits = await idx.search("kept")
        XCTAssertEqual(hits, ["/a.pdf"])
        await idx.close()
    }

    // MARK: S-768(2) — Corrupt/truncated WAL/SHM sidecars & SQLITE_BUSY contention

    /// S-768(2): Corrupt/truncated `-wal` and `-shm` sidecars never crash or poison `ContentIndex`;
    /// either SQLite discards the torn WAL tail preserving committed rows, or `open()` fails cleanly
    /// leaving the handle closed for recovery.
    func testCorruptAndTruncatedWALAndSHMSidecarsRecoverCleanly() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        let idx = ContentIndex(url: url)
        try await idx.open()
        try await idx.upsert(path: "/committed.pdf", mtime: 1, name: "committed.pdf",
                             classification: nil, body: "committedbeforewalcorrupt")
        await idx.close()

        let walURL = URL(fileURLWithPath: url.path + "-wal")
        let shmURL = URL(fileURLWithPath: url.path + "-shm")
        // Write a truncated WAL header (big-endian WAL magic 0x377f0682 + garbage) and corrupt SHM bytes.
        var badWAL = Data([0x37, 0x7F, 0x06, 0x82, 0x00, 0x2D, 0xE2, 0x18])
        badWAL.append(Data(repeating: 0xAA, count: 40))
        try badWAL.write(to: walURL)
        try Data(repeating: 0x55, count: 128).write(to: shmURL)

        let reopened = ContentIndex(url: url)
        let openFailed: Bool
        do {
            try await reopened.open()
            openFailed = false
        } catch {
            openFailed = true
        }
        if openFailed {
            // If SQLite rejected the corrupt sidecars, the handle must be closed and removing sidecars recovers.
            try? FileManager.default.removeItem(at: walURL)
            try? FileManager.default.removeItem(at: shmURL)
            try await reopened.open()
        }
        // In both branches, committed main-DB rows survive and subsequent writes must succeed (fatal if they throw).
        let hits = await reopened.search("committedbeforewalcorrupt")
        XCTAssertEqual(hits, ["/committed.pdf"], "previously committed row must survive WAL/SHM corruption")
        try await reopened.upsert(path: "/after-wal.pdf", mtime: 2, name: "after-wal.pdf",
                                  classification: nil, body: "postwalrecovery")
        let hits2 = await reopened.search("postwalrecovery")
        XCTAssertEqual(hits2, ["/after-wal.pdf"])
        await reopened.close()
    }

    /// S-768(2): Concurrent `BEGIN EXCLUSIVE` held past `sqlite3_busy_timeout` (3000 ms) fails
    /// `ContentIndex.open()` cleanly with `IndexError.sql`, leaves the handle closed, and succeeds
    /// once the exclusive lock is released.
    func testConcurrentBeginExclusiveContentionPastBusyTimeoutFailsCleanlyAndRecovers() async throws {
        let url = scratchURL(); defer { removeDB(url) }
        let seed = ContentIndex(url: url)
        try await seed.open()
        await seed.close()

        var locker: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &locker, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer {
            if let locker {
                _ = sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(locker)
            }
        }
        XCTAssertEqual(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)

        let contended = ContentIndex(url: url)
        do {
            try await contended.open()
            XCTFail("open() must fail with SQLITE_BUSY when another connection holds BEGIN EXCLUSIVE")
        } catch ContentIndex.IndexError.sql(let message) {
            XCTAssertTrue(message.lowercased().contains("locked") || message.lowercased().contains("busy"),
                          "expected locked/busy SQLite error, got: \(message)")
        }

        // Release the exclusive lock and confirm the same ContentIndex actor opens and writes cleanly.
        XCTAssertEqual(sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(locker)
        locker = nil

        try await contended.open()
        try await contended.upsert(path: "/after-busy.pdf", mtime: 1, name: "after-busy.pdf",
                                   classification: nil, body: "recoveredafterbusy")
        let hits = await contended.search("recoveredafterbusy")
        XCTAssertEqual(hits, ["/after-busy.pdf"])
        await contended.close()
    }
}
