import XCTest
import SQLite3
import os
import ArchiveCore
@testable import ArchiveReader

/// W26.idx — the durable discovery cache. Every fixture is a disposable SQLite file under /tmp;
/// these tests never point the index or the walker at the owner's corpus.
final class LibraryIndexTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("LibraryIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func makeIndex(_ name: String = "index.sqlite3") -> LibraryIndex {
        LibraryIndex(url: scratch.appendingPathComponent(name))
    }

    private func root(path: String? = nil, guid: UUID = UUID()) -> LibraryIndexRoot {
        LibraryIndexRoot(path: path ?? scratch.appendingPathComponent("corpus").path,
                         markerGUID: guid)
    }

    private func entry(path: String, tags: [String], label: Int? = nil,
                       mtime: TimeInterval = 10, ctime: TimeInterval = 20,
                       size: Int64 = 30, inode: UInt64 = 40,
                       isDataless: Bool = false) -> CorpusEntry {
        let fingerprint = CorpusFileFingerprint(mtime: mtime, ctime: ctime, size: size,
                                                inode: inode, isDataless: isDataless)
        let url = path.withCString {
            URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil)
        }
        return CorpusEntry(url: url, tagNames: tags, labelNumber: label,
                           contentModified: Date(timeIntervalSince1970: mtime),
                           contentTypeIdentifier: "com.adobe.pdf", isDataless: isDataless,
                           fingerprint: fingerprint)
    }

    private func completeVerdict(at date: Date = Date(timeIntervalSince1970: 1_000),
                                 filesSeen: Int) -> LibraryIndexScanVerdict {
        LibraryIndexScanVerdict(finishedAt: date, filesSeen: filesSeen, directoryErrors: 0,
                                outcome: "complete", absenceIsAuthoritative: true)
    }

    func testCleanScanRoundTripsEveryRegularFileAndRawMetadata() async throws {
        let index = makeIndex()
        let identity = root()
        let composed = identity.path + "/caf\u{e9}.pdf"
        let decomposed = identity.path + "/cafe\u{301}.pdf"
        XCTAssertEqual(composed, decomposed, "precondition: Swift String uses canonical equality")
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8),
                          "precondition: the filesystem spellings are byte-distinct")

        let scan = try await index.beginScan(root: identity)
        let rows = [
            entry(path: composed, tags: ["Unread", "Subject/Z", "P2"], label: 6,
                  mtime: 11, ctime: 12, size: 13, inode: 14),
            entry(path: decomposed, tags: [], mtime: 21, ctime: 22, size: 23, inode: 24,
                  isDataless: true),
        ]
        let finished = Date(timeIntervalSince1970: 2_000)
        try await index.completeScan(scan, entries: rows,
                                     verdict: completeVerdict(at: finished, filesSeen: rows.count))

        let snapshot = try await index.snapshot(for: identity)
        XCTAssertEqual(snapshot.entries.count, 2,
                       "canonically equivalent but byte-distinct paths must not collapse in memory")
        XCTAssertEqual(Set(snapshot.entries.values.map { $0.corpusEntry().url }).count, 2,
                       "reconstructed warm URLs must retain the two filesystem spellings")
        XCTAssertEqual(snapshot.asOf, finished)

        let tagged = try XCTUnwrap(snapshot.entries[LibraryIndexPath(composed)])
        XCTAssertEqual(tagged.tagNames, ["Unread", "Subject/Z", "P2"],
                       "the cache stores raw tag order, never parsed facets")
        XCTAssertEqual(tagged.labelNumber, 6)
        XCTAssertTrue(tagged.tracked)
        XCTAssertTrue(tagged.verified)
        XCTAssertEqual(tagged.fingerprint,
                       CorpusFileFingerprint(mtime: 11, ctime: 12, size: 13, inode: 14,
                                             isDataless: false))

        let untagged = try XCTUnwrap(snapshot.entries[LibraryIndexPath(decomposed)])
        XCTAssertEqual(untagged.tagNames, [])
        XCTAssertFalse(untagged.tracked, "all regular files are persisted, not only visible rows")
        XCTAssertTrue(untagged.fingerprint.isDataless)
        await index.close()
    }

    func testStartedOrPartialScanKeepsRowsButRevokesCurrencyAndVerification() async throws {
        let index = makeIndex()
        let identity = root()
        let kept = identity.path + "/kept.pdf"
        let unseen = identity.path + "/unseen.pdf"

        let first = try await index.beginScan(root: identity)
        try await index.completeScan(first,
                                     entries: [entry(path: kept, tags: ["Unread"]),
                                               entry(path: unseen, tags: ["Read"])],
                                     verdict: completeVerdict(filesSeen: 2))

        let interrupted = try await index.beginScan(root: identity)
        var snapshot = try await index.snapshot(for: identity)
        XCTAssertNil(snapshot.asOf, "an unfinished newest scan cannot claim a settled timestamp")
        XCTAssertEqual(snapshot.entries.count, 2)
        XCTAssertTrue(snapshot.entries.values.allSatisfy { !$0.verified },
                      "carried rows become unverified before filesystem work begins")

        let partial = LibraryIndexScanVerdict(finishedAt: Date(), filesSeen: 1, directoryErrors: 1,
                                              outcome: "partial", absenceIsAuthoritative: false)
        try await index.completeScan(interrupted,
                                     entries: [entry(path: kept, tags: ["Read"], ctime: 99)],
                                     verdict: partial)
        snapshot = try await index.snapshot(for: identity)
        XCTAssertNil(snapshot.asOf)
        XCTAssertEqual(Set(snapshot.entries.values.map(\.path)), Set([kept, unseen]),
                       "absence from a partial scan is never a deletion")
        XCTAssertEqual(snapshot.entries[LibraryIndexPath(kept)]?.tagNames, ["Read"])
        XCTAssertTrue(snapshot.entries.values.allSatisfy { !$0.verified })
        await index.close()
    }

    func testNextCleanScanMakesAbsenceAuthoritativeAndVerifiesSurvivors() async throws {
        let index = makeIndex()
        let identity = root()
        let survivor = identity.path + "/survivor.pdf"
        let removed = identity.path + "/removed.pdf"

        let first = try await index.beginScan(root: identity)
        try await index.completeScan(first,
                                     entries: [entry(path: survivor, tags: ["Unread"]),
                                               entry(path: removed, tags: ["Read"])],
                                     verdict: completeVerdict(filesSeen: 2))

        let second = try await index.beginScan(root: identity)
        try await index.completeScan(second,
                                     entries: [entry(path: survivor, tags: ["Read"], ctime: 90)],
                                     verdict: completeVerdict(filesSeen: 1))

        let snapshot = try await index.snapshot(for: identity)
        XCTAssertEqual(Array(snapshot.entries.values.map(\.path)), [survivor])
        XCTAssertEqual(snapshot.entries[LibraryIndexPath(survivor)]?.tagNames, ["Read"])
        XCTAssertEqual(snapshot.entries[LibraryIndexPath(survivor)]?.verified, true)
        XCTAssertNotNil(snapshot.asOf)
        await index.close()
    }

    func testPathAndMarkerGUIDTogetherDefineRootIdentity() async throws {
        let index = makeIndex()
        let sharedPath = scratch.appendingPathComponent("mounted-here").path
        let firstRoot = root(path: sharedPath, guid: UUID())
        let replacementRoot = root(path: sharedPath, guid: UUID())

        let first = try await index.beginScan(root: firstRoot)
        try await index.completeScan(first,
                                     entries: [entry(path: sharedPath + "/first.pdf", tags: ["Read"])],
                                     verdict: completeVerdict(filesSeen: 1))
        let replacement = try await index.beginScan(root: replacementRoot)
        try await index.completeScan(replacement,
                                     entries: [entry(path: sharedPath + "/replacement.pdf",
                                                     tags: ["Unread"])],
                                     verdict: completeVerdict(filesSeen: 1))

        let firstSnapshot = try await index.snapshot(for: firstRoot)
        let replacementSnapshot = try await index.snapshot(for: replacementRoot)
        XCTAssertEqual(firstSnapshot.entries.values.map(\.name), ["first.pdf"])
        XCTAssertEqual(replacementSnapshot.entries.values.map(\.name), ["replacement.pdf"])
        await index.close()
    }

    func testParentAndNestedRootsPersistTheSameAbsoluteFileIndependently() async throws {
        let index = makeIndex()
        let parent = root(path: scratch.appendingPathComponent("corpus").path, guid: UUID())
        let nested = root(path: parent.path + "/Nested", guid: UUID())
        let sharedFile = nested.path + "/shared.pdf"

        let parentScan = try await index.beginScan(root: parent)
        try await index.completeScan(parentScan,
                                     entries: [entry(path: sharedFile, tags: ["Read"], ctime: 41)],
                                     verdict: completeVerdict(filesSeen: 1))
        let nestedScan = try await index.beginScan(root: nested)
        try await index.completeScan(nestedScan,
                                     entries: [entry(path: sharedFile, tags: ["Unread"], ctime: 42)],
                                     verdict: completeVerdict(filesSeen: 1))

        let parentSnapshot = try await index.snapshot(for: parent)
        let nestedSnapshot = try await index.snapshot(for: nested)
        XCTAssertEqual(parentSnapshot.entries[LibraryIndexPath(sharedFile)]?.tagNames, ["Read"])
        XCTAssertEqual(parentSnapshot.entries[LibraryIndexPath(sharedFile)]?.fingerprint.ctime, 41)
        XCTAssertEqual(nestedSnapshot.entries[LibraryIndexPath(sharedFile)]?.tagNames, ["Unread"])
        XCTAssertEqual(nestedSnapshot.entries[LibraryIndexPath(sharedFile)]?.fingerprint.ctime, 42)
        await index.close()
    }

    func testJPEGPartnerTableWarmStartsAndIncompleteWalkRevokesAbsence() async throws {
        let identity = root()
        let jpegRoot = scratch.appendingPathComponent("JPEGS", isDirectory: true)
        let jpeg = jpegRoot.appendingPathComponent("Relocated Collection/scan.HEIC")
        try FileManager.default.createDirectory(at: jpeg.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("scratch image".utf8).write(to: jpeg)

        let freshScan = CorpusWalker.scanFingerprints(root: jpegRoot)
        let freshIndex = JPEGPartnerIndex(jpegRoot: jpegRoot, scan: freshScan)
        XCTAssertTrue(freshIndex.isClean)
        let dbURL = scratch.appendingPathComponent("jpeg-library-index.sqlite3")
        let index = LibraryIndex(url: dbURL)
        let loaded = try await index.revalidatedJPEGPartnerIndex(
            for: identity, jpegRoot: jpegRoot, scan: freshScan)

        XCTAssertEqual(loaded.candidates.count, 1)
        XCTAssertEqual(loaded.candidates.first?.path, freshIndex.candidates.first?.path)
        XCTAssertEqual(loaded.candidates.first?.collectionContext, "Relocated Collection")
        let pdf = scratch.appendingPathComponent("MAIN/Old Collection/scan.pdf")
        XCTAssertEqual(loaded.resolve(pdfURL: pdf, mainRoot: scratch.appendingPathComponent("MAIN")),
                       .match(URL(fileURLWithPath: try XCTUnwrap(freshIndex.candidates.first?.path))))

        await index.close()
        let warm = LibraryIndex(url: dbURL)
        let warmIndex = try await warm.revalidatedJPEGPartnerIndex(
            for: identity, jpegRoot: jpegRoot, scan: freshScan)
        XCTAssertEqual(warmIndex.candidates, loaded.candidates,
                       "the stem/path/context/fingerprint table survives a fresh LibraryIndex")

        try Data("replacement bytes changed size".utf8).write(to: jpeg)
        let changedScan = CorpusWalker.scanFingerprints(root: jpegRoot)
        let refreshed = try await warm.revalidatedJPEGPartnerIndex(
            for: identity, jpegRoot: jpegRoot, scan: changedScan)
        XCTAssertNotEqual(refreshed.candidates.first?.fingerprint, loaded.candidates.first?.fingerprint,
                          "a changed file fingerprint replaces the warm stem row")

        let incompleteScan = CorpusFingerprintScanResult(
            entries: changedScan.entries,
            unreadable: [],
            directoryErrors: [CorpusReadFailure(url: jpegRoot, reason: "scratch denial")],
            filesSeen: changedScan.filesSeen,
            vanishedMidScan: changedScan.vanishedMidScan,
            rootUnreadable: false,
            cancelled: false
        )
        let afterPartial = try await warm.revalidatedJPEGPartnerIndex(
            for: identity, jpegRoot: jpegRoot, scan: incompleteScan)
        XCTAssertEqual(afterPartial.resolve(pdfURL: pdf,
                                             mainRoot: scratch.appendingPathComponent("MAIN")), .unknown,
                       "a partial pass is unknown even though prior clean rows remain cached")

        let afterRepair = try await warm.revalidatedJPEGPartnerIndex(
            for: identity, jpegRoot: jpegRoot, scan: changedScan)
        XCTAssertEqual(afterRepair.resolve(pdfURL: pdf,
                                            mainRoot: scratch.appendingPathComponent("MAIN")),
                       .match(try XCTUnwrap(changedScan.entries.first?.url)),
                       "the next clean pass restores the authoritative index")
        await warm.close()
    }

    func testInterruptedJPEGReplacementNeedsACleanRetry() async throws {
        let identity = root()
        let jpegRoot = scratch.appendingPathComponent("JPEGS", isDirectory: true)
        let dbURL = scratch.appendingPathComponent("jpeg-interrupted.sqlite3")
        let index = LibraryIndex(url: dbURL)
        let candidates = (0..<501).map { i in
            JPEGPartnerCandidate(stem: "Scan \(i)", path: jpegRoot.appendingPathComponent("Scan \(i).jpg").path,
                                 collectionContext: "",
                                 fingerprint: CorpusFileFingerprint(mtime: 1, ctime: 1, size: 1,
                                                                    inode: UInt64(i), isDataless: false))
        }
        let fresh = JPEGPartnerIndex(jpegRootPath: jpegRoot.path, candidates: candidates,
                                     isClean: true, filesSeen: candidates.count)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        do {
            _ = try await index.revalidatedJPEGPartnerIndex(for: identity, jpegRoot: jpegRoot, fresh: fresh,
                                                           isCancelled: {
                checks.withLock { count in count += 1; return count >= 4 }
            })
            XCTFail("The scratch rebuild should stop after committing its first insert batch")
        } catch is CancellationError {
            // Inspect the persisted marker after an interruption between commits.
        }
        await index.close()
        do {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
            defer { sqlite3_close(db) }
            var read: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT clean, (SELECT count(*) FROM jpeg_partner) FROM jpeg_partner_scan;",
                                             -1, &read, nil), SQLITE_OK)
            defer { sqlite3_finalize(read) }
            XCTAssertEqual(sqlite3_step(read), SQLITE_ROW)
            XCTAssertEqual(sqlite3_column_int(read, 0), 0)
            let partialCount = Int(sqlite3_column_int(read, 1))
            XCTAssertGreaterThan(partialCount, 0)
            XCTAssertLessThan(partialCount, candidates.count)
        }
        let restored = try await index.revalidatedJPEGPartnerIndex(for: identity, jpegRoot: jpegRoot, fresh: fresh)
        let warm = try await index.revalidatedJPEGPartnerIndex(for: identity, jpegRoot: jpegRoot, fresh: fresh)
        XCTAssertEqual(restored, fresh)
        XCTAssertEqual(warm, fresh)
        await index.close()
    }

    func testByteExactContainmentRejectsSiblingsAndTraversal() {
        let root = LibraryIndexPath("/archive/root")
        XCTAssertTrue(LibraryIndexPath("/archive/root/report.pdf").isContained(in: root))
        XCTAssertTrue(LibraryIndexPath("/archive/root").isContained(in: root))
        XCTAssertFalse(LibraryIndexPath("/archive/rootbox/report.pdf").isContained(in: root))
        XCTAssertFalse(LibraryIndexPath("/archive/root/../outside.pdf").isContained(in: root))
        XCTAssertFalse(LibraryIndexPath("archive/root/report.pdf").isContained(in: root))

        let composedRoot = LibraryIndexPath("/archive/caf\u{e9}")
        let decomposedChild = LibraryIndexPath("/archive/cafe\u{301}/report.pdf")
        XCTAssertFalse(decomposedChild.isContained(in: composedRoot),
                       "canonical Unicode equivalence must not cross a cache trust boundary")
    }

    func testSnapshotThrowsRatherThanPresentingRowsBeforeASQLiteStepErrorAsClean() async throws {
        let index = makeIndex()
        let identity = root()
        let scan = try await index.beginScan(root: identity)
        let oversizedTag = String(repeating: "x", count: 4_096)
        try await index.completeScan(
            scan,
            entries: [entry(path: identity.path + "/large.pdf", tags: ["Unread", oversizedTag])],
            verdict: completeVerdict(filesSeen: 1)
        )

        let oldLimit = try await index.setLengthLimitForTesting(512)
        do {
            _ = try await index.snapshot(for: identity)
            XCTFail("a failed entry step must not return a partial/current snapshot")
        } catch {
            XCTAssertTrue(error is LibraryIndex.IndexError)
        }
        _ = try await index.setLengthLimitForTesting(oldLimit)
        await index.close()
    }

    func testCancellationStopsAtBatchBoundaryAndLeavesAnHonestUnfinishedScan() async throws {
        let firstBatchCommitted = DispatchSemaphore(value: 0)
        let letActorContinue = DispatchSemaphore(value: 0)
        let index = LibraryIndex(
            url: scratch.appendingPathComponent("cancel.sqlite3"),
            batchDidCommitForTesting: { batch in
                guard batch == 0 else { return }
                firstBatchCommitted.signal()
                _ = letActorContinue.wait(timeout: .now() + 10)
            }
        )
        let identity = root()
        let scan = try await index.beginScan(root: identity)
        let rows = (0..<1_001).map { number in
            entry(path: identity.path + "/\(number).pdf", tags: ["Unread"], inode: UInt64(number + 1))
        }
        let verdict = completeVerdict(filesSeen: rows.count)

        let commit = Task {
            try await index.completeScan(scan, entries: rows, verdict: verdict)
        }
        XCTAssertEqual(firstBatchCommitted.wait(timeout: .now() + 10), .success,
                       "the test must cancel while a corpus-scale commit is between batches")
        commit.cancel()
        letActorContinue.signal()

        do {
            try await commit.value
            XCTFail("the superseded commit must observe cancellation before another batch")
        } catch is CancellationError {
            // Required result.
        }

        let snapshot = try await index.snapshot(for: identity)
        XCTAssertEqual(snapshot.entries.count, 500,
                       "at most the already-committed batch may remain in the disposable cache")
        XCTAssertNil(snapshot.asOf, "a canceled rewrite must never claim a settled timestamp")
        XCTAssertTrue(snapshot.entries.values.allSatisfy { !$0.verified },
                      "partial rows remain cache hints, never authoritative filesystem truth")
        await index.close()
    }

    // MARK: S-768(2) — WAL/SHM corruption, SQLITE_BUSY contention & ArchiveLibrary cold-scan fallback

    /// S-768(2): Corrupt/truncated `-wal` and `-shm` sidecars in `LibraryIndex` recover cleanly or
    /// fail closed, and concurrent `BEGIN EXCLUSIVE` past `sqlite3_busy_timeout` (3000 ms) fails
    /// cleanly and recovers once released.
    func testCorruptWALAndSHMSidecarsAndBeginExclusiveBusyTimeout() async throws {
        let dbURL = scratch.appendingPathComponent("wal-busy.sqlite3")
        let identity = root()
        let index = LibraryIndex(url: dbURL)
        let scan = try await index.beginScan(root: identity)
        let rows = [entry(path: identity.path + "/a.pdf", tags: ["Unread"], inode: 101)]
        try await index.completeScan(scan, entries: rows, verdict: completeVerdict(filesSeen: 1))
        await index.close()

        // 1. Corrupt/truncated -wal and -shm sidecars.
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
        var badWAL = Data([0x37, 0x7F, 0x06, 0x82, 0x00, 0x2D, 0xE2, 0x18])
        badWAL.append(Data(repeating: 0xCC, count: 40))
        try badWAL.write(to: walURL)
        try Data(repeating: 0x33, count: 128).write(to: shmURL)

        let reopened = LibraryIndex(url: dbURL)
        do {
            let snap = try await reopened.snapshot(for: identity)
            XCTAssertEqual(snap.entries.count, 1)
        } catch {
            try? FileManager.default.removeItem(at: walURL)
            try? FileManager.default.removeItem(at: shmURL)
            let snap = try await reopened.snapshot(for: identity)
            XCTAssertEqual(snap.entries.count, 1)
        }
        await reopened.close()

        // 2. Concurrent BEGIN EXCLUSIVE past 3000 ms busy_timeout.
        var locker: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &locker, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer {
            if let locker {
                _ = sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(locker)
            }
        }
        XCTAssertEqual(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)

        let contended = LibraryIndex(url: dbURL)
        do {
            _ = try await contended.beginScan(root: identity)
            XCTFail("beginScan must fail with SQLITE_BUSY under BEGIN EXCLUSIVE")
        } catch LibraryIndex.IndexError.sql(let message) {
            XCTAssertTrue(message.lowercased().contains("locked") || message.lowercased().contains("busy"),
                          "expected locked/busy error, got: \(message)")
        }

        XCTAssertEqual(sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(locker)
        locker = nil

        let recoveredScan = try await contended.beginScan(root: identity)
        try await contended.completeScan(recoveredScan, entries: rows, verdict: completeVerdict(filesSeen: 1))
        let recoveredSnap = try await contended.snapshot(for: identity)
        XCTAssertEqual(recoveredSnap.entries.count, 1)
        await contended.close()
    }

    /// S-768(2): `ArchiveLibrary` falls back cleanly to a cold `beginScan` when `library-index-v1.sqlite3`
    /// is corrupt, read-only, or locked under `BEGIN EXCLUSIVE`.
    @MainActor
    func testArchiveLibraryFallsBackToColdScanOnCorruptReadOnlyAndLockedDB() async throws {
        let archive = scratch.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        for name in ["one.pdf", "two.pdf"] {
            let pdf = archive.appendingPathComponent(name)
            try Data("PDF-\(name)".utf8).write(to: pdf)
            try (pdf as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)
        }

        func verifyColdFallback(indexURL: URL, label: String) async {
            let library = ArchiveLibrary(libraryIndexURL: indexURL,
                                         catalogueCacheDirectory: nil,
                                         defaults: fixtureDefaults())
            defer { library.start(scope: nil) }
            library.start(scope: archive)
            let deadline = Date().addingTimeInterval(10)
            while (!library.phase.isSettled || library.files.count < 2) && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(library.phase.isSettled, "\(label): library must settle via cold beginScan")
            XCTAssertEqual(library.files.count, 2, "\(label): cold beginScan must discover both scratch PDFs")
            XCTAssertTrue(library.files.allSatisfy { !$0.provenance.isCache },
                          "\(label): rows must come from live disk scan, not warm cache")
        }

        // 1. Corrupt DB
        let corruptURL = scratch.appendingPathComponent("corrupt-lib.sqlite3")
        try Data(repeating: 0x5A, count: 1024).write(to: corruptURL)
        await verifyColdFallback(indexURL: corruptURL, label: "corrupt DB")

        // 2. Read-only DB in a read-only directory (cannot open RW or create -wal/-shm)
        let roDir = scratch.appendingPathComponent("ro-index-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        let roURL = roDir.appendingPathComponent("readonly-lib.sqlite3")
        let seedRO = LibraryIndex(url: roURL)
        _ = try await seedRO.snapshot(for: LibraryIndexRoot(path: archive.path, markerGUID: UUID()))
        await seedRO.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: roURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: roURL.path)
        }
        await verifyColdFallback(indexURL: roURL, label: "read-only DB")

        // 3. Locked DB via BEGIN EXCLUSIVE
        let lockedURL = scratch.appendingPathComponent("locked-lib.sqlite3")
        let seedLocked = LibraryIndex(url: lockedURL)
        _ = try await seedLocked.snapshot(for: LibraryIndexRoot(path: archive.path, markerGUID: UUID()))
        await seedLocked.close()

        var locker: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(lockedURL.path, &locker, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer {
            if let locker {
                _ = sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(locker)
            }
        }
        XCTAssertEqual(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        await verifyColdFallback(indexURL: lockedURL, label: "locked DB")
    }
}
