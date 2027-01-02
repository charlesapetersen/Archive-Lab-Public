import os
import XCTest
@testable import ArchiveReader
@testable import ArchiveCore

/// S-150 — a prune that has already decided to delete must not remove the row of a file a newer
/// snapshot has put back.
///
/// Each test holds a prune at its last database hop (`pruneDeleteHold`), lets the file return and a
/// new indexing pass finish (it skips the unchanged row), then releases the prune. The controls keep
/// the file absent or excluded and require the row to go, so the fence cannot pass by never deleting.
/// Scratch index files only; no PDF, no corpus.
@MainActor
final class ContentIndexerPruneFenceTests: XCTestCase {

    private let root = "/scratch/fence-root"
    private var keep: String { "\(root)/keep.pdf" }
    private var gone: String { "\(root)/sub/gone.pdf" }

    /// Holds one task until released, and reports when it has arrived.
    private final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var arrived = false
        private var release: CheckedContinuation<Void, Never>?
        private var released = false

        func wait() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                arrived = true
                if released { lock.unlock(); c.resume(); return }
                release = c
                lock.unlock()
            }
        }

        var hasArrived: Bool { lock.lock(); defer { lock.unlock() }; return arrived }

        func open() {
            lock.lock()
            released = true
            let c = release; release = nil
            lock.unlock()
            c?.resume()
        }
    }

    private var urls: [URL] = []
    private var indexers: [ContentIndexer] = []

    override func tearDown() async throws {
        for ix in indexers { await ix.closeForTesting() }
        for url in urls {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
            }
        }
        indexers = []; urls = []
        try await super.tearDown()
    }

    private func makeIndexer() -> ContentIndexer {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cix-fence-\(UUID().uuidString).sqlite3")
        urls.append(url)
        // Readable rows with a stable stamp, so a returning file is skipped as unchanged; an unreadable
        // row is extracted again every pass, which would hide the late delete.
        let ix = ContentIndexer(url: url, extractPDFForTesting: { _ in
            ExtractedContent(fullBody: "fencedword", strippedBody: "fencedword", classification: nil, pageCount: 1)
        })
        indexers.append(ix)
        return ix
    }

    /// A file at a path that need not exist; the injected extractor reads it.
    private func file(_ path: String) -> ArchiveFile {
        let url = URL(fileURLWithPath: path)
        return ArchiveFile(url: url, name: url.lastPathComponent, fileType: "PDF",
                           tags: DocumentTags.parse(raw: [], labelNumber: nil),
                           contentModified: Date(timeIntervalSince1970: 1))
    }

    /// The indexed paths, required to agree with what a text search finds.
    private func rows(_ ix: ContentIndexer, line: UInt = #line) async -> Set<String> {
        let indexed = Set(await ix.formatStatuses(for: [keep, gone]).keys.map(\.string))
        let hits = Set(await ix.search("fencedword"))
        XCTAssertEqual(indexed, hits, "search must find exactly the indexed rows", line: line)
        return indexed
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    /// Index `files` and wait until that pass has finished.
    private func indexAndWait(_ ix: ContentIndexer, _ files: [String]) async {
        let before = ix.completedPassesForTesting
        ix.startIndexing(files.map(file))
        let finished = await waitUntil { ix.completedPassesForTesting > before && ix.isIdleForTesting }
        XCTAssertTrue(finished, "the indexing pass must finish")
    }

    /// Bring both rows in, then make `gone`'s absence pending (the first of the two emissions).
    private func primedIndexer() async -> ContentIndexer {
        let ix = makeIndexer()
        await indexAndWait(ix, [keep, gone])
        let initial = await rows(ix)
        XCTAssertEqual(initial, [keep, gone], "both files must be indexed first")
        await indexAndWait(ix, [keep])
        ix.pruneIfSettled(currentPaths: [keep], rootPrefix: root)
        await ix.inFlightPruneTask?.value
        let afterOne = await rows(ix)
        XCTAssertEqual(afterOne, [keep, gone], "one absence must not prune")
        return ix
    }

    /// Start the confirming emission and hold it just before its delete.
    private func heldConfirmingPrune(_ ix: ContentIndexer) async -> (Hold, Task<Void, Never>?) {
        let hold = Hold()
        ix.pruneDeleteHold = { await hold.wait() }
        ix.startIndexing([file(keep)])
        ix.pruneIfSettled(currentPaths: [keep], rootPrefix: root)
        let task = ix.inFlightPruneTask
        ix.pruneDeleteHold = nil
        let arrived = await waitUntil { hold.hasArrived }
        XCTAssertTrue(arrived, "the confirming prune must reach its delete")
        return (hold, task)
    }

    /// The file comes back while the confirmed prune waits to delete: its row must survive. The newer
    /// snapshot is not settled (a revalidating or degraded pass), so it indexes without pruning and
    /// nothing cancels the held task.
    func testHeldPruneKeepsARowThatCameBack() async {
        let ix = await primedIndexer()
        let (hold, held) = await heldConfirmingPrune(ix)

        await indexAndWait(ix, [keep, gone])                       // back, unchanged: skipped

        hold.open()
        await held?.value
        let after = await rows(ix)
        XCTAssertEqual(after, [keep, gone], "a late prune must not drop the row of a file that is back")
    }

    /// The same return in a settled snapshot: its own prune emission supersedes the held one.
    func testHeldPruneKeepsARowThatCameBackInASettledSnapshot() async {
        let ix = await primedIndexer()
        let (hold, held) = await heldConfirmingPrune(ix)

        await indexAndWait(ix, [keep, gone])
        ix.pruneIfSettled(currentPaths: [keep, gone], rootPrefix: root)
        await ix.inFlightPruneTask?.value

        hold.open()
        await held?.value
        let after = await rows(ix)
        XCTAssertEqual(after, [keep, gone])
    }

    /// The file comes back in one unsettled snapshot and is missing from the next, which failed to reach
    /// it: the row the first one kept must still survive, so the fence checks every newer set.
    func testHeldPruneKeepsARowListedByAnyNewerSnapshot() async {
        let ix = await primedIndexer()
        let (hold, held) = await heldConfirmingPrune(ix)

        await indexAndWait(ix, [keep, gone])                       // back, unchanged: skipped
        await indexAndWait(ix, [keep])                             // a degraded pass that missed it

        hold.open()
        await held?.value
        let after = await rows(ix)
        XCTAssertEqual(after, [keep, gone], "a set that listed the file after the decision keeps its row")
    }

    /// Control: the file stays absent through a newer snapshot, so the held prune still evicts it.
    func testHeldPruneStillEvictsARowThatStaysAbsent() async {
        let ix = await primedIndexer()
        let (hold, held) = await heldConfirmingPrune(ix)

        await indexAndWait(ix, [keep])                             // a newer snapshot, still absent

        hold.open()
        await held?.value
        let after = await rows(ix)
        XCTAssertEqual(after, [keep], "an absent file's row must still be pruned")
    }

    /// An exclusion is reversed while its prune waits to delete: the re-included row must survive.
    func testHeldExclusionPruneKeepsAReincludedRow() async {
        let ix = makeIndexer()
        await indexAndWait(ix, [keep, gone])

        let hold = Hold()
        ix.pruneDeleteHold = { await hold.wait() }
        ix.pruneExcluded(prefixes: ["\(root)/sub"])
        let held = ix.excludedPruneTask
        ix.pruneDeleteHold = nil
        let arrived = await waitUntil { hold.hasArrived }
        XCTAssertTrue(arrived, "the exclusion prune must reach its delete")

        await indexAndWait(ix, [keep])                             // the excluded list
        await indexAndWait(ix, [keep, gone])                       // re-included, unchanged: skipped

        hold.open()
        await held?.value
        let after = await rows(ix)
        XCTAssertEqual(after, [keep, gone], "a late exclusion prune must not drop a re-included row")
    }

    /// Control: the folder stays excluded, before and after a newer snapshot, and its row goes.
    func testHeldExclusionPruneStillEvictsAnExcludedRow() async {
        for refresh in [false, true] {
            let ix = makeIndexer()
            await indexAndWait(ix, [keep, gone])

            let hold = Hold()
            ix.pruneDeleteHold = { await hold.wait() }
            ix.pruneExcluded(prefixes: ["\(root)/sub"])
            let held = ix.excludedPruneTask
            ix.pruneDeleteHold = nil
            let arrived = await waitUntil { hold.hasArrived }
            XCTAssertTrue(arrived)
            if refresh { await indexAndWait(ix, [keep]) }

            hold.open()
            await held?.value
            let after = await rows(ix)
            XCTAssertEqual(after, [keep], "a still-excluded row must be pruned (newer snapshot: \(refresh))")
        }
    }

    /// The model with one archive: re-including a folder while its exclusion prune waits to delete must keep
    /// its rows. Only the multi-archive model handed the exclusion change to indexing, so with one archive
    /// nothing listed the folder again and nothing indexed it again either.
    func testReincludingAFolderInOneArchiveKeepsItsRows() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("PruneFence-\(UUID())")
        let sub = scratch.appendingPathComponent("Sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let a = scratch.appendingPathComponent("a.pdf"), b = sub.appendingPathComponent("b.pdf")
        for url in [a, b] {
            try Data("fixture".utf8).write(to: url)
            try (url as NSURL).setResourceValue(["Unread"], forKey: .tagNamesKey)
        }
        let defaults = fixtureDefaults(pinnedTo: scratch)
        let ix = ContentIndexer(url: scratch.appendingPathComponent("index.sqlite3"), extractPDFForTesting: { _ in
            ExtractedContent(fullBody: "fencedword", strippedBody: "fencedword", classification: nil, pageCount: 1)
        })
        let model = NavigationModel(defaults: defaults, indexer: ix)
        XCTAssertFalse(model.hasAdditionalArchives)
        func hits() async -> Set<String> { Set(await ix.search("fencedword")) }
        let indexed = await waitUntil { await hits() == [a.path, b.path] }
        XCTAssertTrue(indexed, "both scratch files must be indexed first")

        let hold = Hold()
        ix.pruneDeleteHold = { await hold.wait() }
        model.excludedFolders.add("Sub")
        let arrived = await waitUntil { hold.hasArrived }
        XCTAssertTrue(arrived, "the exclusion prune must reach its delete")
        ix.pruneDeleteHold = nil
        let held = ix.excludedPruneTask

        let passes = ix.completedPassesForTesting
        model.excludedFolders.remove("Sub")
        let reindexed = await waitUntil { ix.completedPassesForTesting > passes && ix.isIdleForTesting }
        XCTAssertTrue(reindexed, "re-including the folder must start an indexing pass")
        hold.open()
        await held?.value
        let after = await hits()
        XCTAssertEqual(after, [a.path, b.path], "the re-included file must stay searchable")
        await ix.closeForTesting()
    }

    // MARK: S-768(1) — End-to-end NavigationModel + ArchiveLibrary + SQLite ContentIndexer prune-gate tests

    private func writeRealPDF(_ url: URL, text: String, tags: [String] = ["Unread"]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TestPDFBuilder.write(pages: [text], to: url)
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
    }

    private func indexFilesAndWait(_ ix: ContentIndexer, _ files: [ArchiveFile]) async {
        let before = ix.completedPassesForTesting
        ix.startIndexing(files)
        let ok = await waitUntil(timeout: 8) { ix.completedPassesForTesting > before && ix.isIdleForTesting }
        XCTAssertTrue(ok, "indexing pass did not finish in time")
    }

    /// S-768(1): Real end-to-end `NavigationModel` + `ArchiveLibrary` + SQLite `ContentIndexer`:
    /// two consecutive degraded/empty passes (unreadable subfolder, unreadable root, vanished root,
    /// broken symlink root) must keep populated FTS5 rows intact.
    func testEndToEndDegradedAndEmptyPassesPreservePopulatedFTSRows() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PruneE2E-Degraded-\(UUID())")
        let archive = base.appendingPathComponent("Archive", isDirectory: true)
        let sub = archive.appendingPathComponent("Sub", isDirectory: true)
        let movedAside = base.appendingPathComponent("ArchiveMovedAside", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sub.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: movedAside.path)
            try? FileManager.default.removeItem(at: base)
        }

        let keepPDF = archive.appendingPathComponent("keep.pdf")
        let subPDF = sub.appendingPathComponent("sub.pdf")
        try writeRealPDF(keepPDF, text: "uniquedegradedtoken keep")
        try writeRealPDF(subPDF, text: "uniquedegradedtoken sub")

        let dbURL = base.appendingPathComponent("content.sqlite3")
        let ix = ContentIndexer(url: dbURL)
        let model = NavigationModel(defaults: fixtureDefaults(pinnedTo: archive), indexer: ix, workspaceCacheDirectory: base)
        defer { model.library.start(scope: nil) }

        let expected: Set<String> = [
            CorpusWalker.discoveredPathPrefix(for: keepPDF) ?? keepPDF.path,
            CorpusWalker.discoveredPathPrefix(for: subPDF) ?? subPDF.path,
        ]
        let populated = await waitUntil(timeout: 8) { Set(await ix.search("uniquedegradedtoken")) == expected }
        XCTAssertTrue(populated, "both real PDFs must be indexed into FTS5 first")

        func runTwoRescans(_ label: String) async {
            for pass in 1...2 {
                let startCount = model.library.filesRevision
                model.library.rescan()
                // Wait until the requested scan finishes (phase leaves .scanning and settles or degrades).
                let finished = await waitUntil(timeout: 5) {
                    !model.library.phase.isScanning && (model.library.filesRevision != startCount || !model.library.phase.isSettled)
                }
                XCTAssertTrue(finished, "\(label) pass \(pass): rescan must complete")
                await ix.inFlightPruneTask?.value
            }
            let surviving = Set(await ix.search("uniquedegradedtoken"))
            XCTAssertEqual(surviving, expected, "\(label): degraded/empty passes must keep populated FTS5 rows")
        }

        // 1. 0o000 subfolder
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sub.path)
        await runTwoRescans("0o000 subfolder")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sub.path)

        // 2. 0o000 root
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        await runTwoRescans("0o000 root")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.path)

        // 3. Vanished / unmounted root
        try FileManager.default.moveItem(at: archive, to: movedAside)
        await runTwoRescans("vanished root")

        // 4. Broken symlink at root path
        try FileManager.default.createSymbolicLink(atPath: archive.path, withDestinationPath: base.appendingPathComponent("NoSuchTarget").path)
        await runTwoRescans("broken symlink root")

        await ix.closeForTesting()
    }

    /// S-768(1): Secondary workspace archive prunes a deleted PDF after two settled rescans without
    /// touching the primary archive's FTS5 rows.
    func testEndToEndSecondaryWorkspaceArchivePrunesDeletedFileWithoutTouchingPrimary() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PruneE2E-Workspace-\(UUID())")
        let primary = base.appendingPathComponent("Primary", isDirectory: true)
        let secondary = base.appendingPathComponent("Secondary", isDirectory: true)
        let cacheDir = base.appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let pKeep = primary.appendingPathComponent("p-keep.pdf")
        let pOther = primary.appendingPathComponent("p-other.pdf")
        let sKeep = secondary.appendingPathComponent("s-keep.pdf")
        let sGone = secondary.appendingPathComponent("s-gone.pdf")
        for url in [pKeep, pOther, sKeep, sGone] {
            try writeRealPDF(url, text: "workspaceprunetoken \(url.lastPathComponent)")
        }

        let primaryIx = ContentIndexer(url: cacheDir.appendingPathComponent("primary.sqlite3"))
        let model = NavigationModel(defaults: fixtureDefaults(pinnedTo: primary), indexer: primaryIx, workspaceCacheDirectory: cacheDir)
        defer {
            model.library.start(scope: nil)
            for root in model.workspaceRoots { root.library.start(scope: nil) }
        }
        model.addArchive(secondary)

        let secondaryEntry = try XCTUnwrap(model.workspaceRoots.dropFirst().first)
        let pExpected: Set<String> = [
            CorpusWalker.discoveredPathPrefix(for: pKeep) ?? pKeep.path,
            CorpusWalker.discoveredPathPrefix(for: pOther) ?? pOther.path,
        ]
        let sKeepPath = CorpusWalker.discoveredPathPrefix(for: sKeep) ?? sKeep.path
        let sGonePath = CorpusWalker.discoveredPathPrefix(for: sGone) ?? sGone.path

        let primed = await waitUntil(timeout: 8) {
            let pHits = Set(await primaryIx.search("workspaceprunetoken"))
            let sHits = Set(await secondaryEntry.indexer.search("workspaceprunetoken"))
            return pHits == pExpected && sHits == [sKeepPath, sGonePath]
        }
        XCTAssertTrue(primed, "both primary and secondary workspace archives must index cleanly")

        // Delete sGone from secondary archive and run two full settled rescans on secondary.
        try FileManager.default.removeItem(at: sGone)
        for pass in 1...2 {
            let passesBefore = secondaryEntry.indexer.completedPassesForTesting
            secondaryEntry.library.rescan()
            let finished = await waitUntil(timeout: 5) {
                secondaryEntry.indexer.completedPassesForTesting > passesBefore
                    && secondaryEntry.library.phase.isSettled
                    && secondaryEntry.library.files.count == 1
            }
            XCTAssertTrue(finished, "secondary rescan pass \(pass) must complete")
            await secondaryEntry.indexer.inFlightPruneTask?.value
            if pass == 1 {
                let afterPass1 = Set(await secondaryEntry.indexer.search("workspaceprunetoken"))
                XCTAssertEqual(afterPass1, [sKeepPath, sGonePath],
                               "deleted file must survive the first settled pass (two-emission prune gate)")
            }
        }

        let pruned = await waitUntil(timeout: 5) {
            Set(await secondaryEntry.indexer.search("workspaceprunetoken")) == [sKeepPath]
        }
        XCTAssertTrue(pruned, "deleted file in secondary archive must be pruned after two settled passes")
        let primaryAfter = Set(await primaryIx.search("workspaceprunetoken"))
        XCTAssertEqual(primaryAfter, pExpected, "primary archive rows must remain untouched")
        await primaryIx.closeForTesting()
        await secondaryEntry.indexer.closeForTesting()
    }

    /// S-768(1): Component-boundary scoping (`isUnder`) ensures pruning `/Archive` never evicts rows
    /// under sibling `/ArchiveBox`, and honors the two-emission confirmation gate.
    func testEndToEndComponentBoundaryPrefixDoesNotPruneSiblingArchiveBox() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PruneE2E-Boundary-\(UUID())")
        let archive = base.appendingPathComponent("Archive", isDirectory: true)
        let archiveBox = base.appendingPathComponent("ArchiveBox", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let keepPDF = archive.appendingPathComponent("keep.pdf")
        let gonePDF = archive.appendingPathComponent("gone.pdf")
        let siblingPDF = archiveBox.appendingPathComponent("sibling.pdf")
        for url in [keepPDF, gonePDF, siblingPDF] {
            try writeRealPDF(url, text: "boundarytoken \(url.lastPathComponent)")
        }

        let ix = ContentIndexer(url: base.appendingPathComponent("boundary.sqlite3"))
        let rows = [keepPDF, gonePDF, siblingPDF].map {
            ArchiveFile(url: $0, name: $0.lastPathComponent, fileType: "pdf",
                        tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                        contentModified: Date(timeIntervalSince1970: 1))
        }
        await indexFilesAndWait(ix, rows)
        let initialHits = Set(await ix.search("boundarytoken"))
        XCTAssertEqual(initialHits, [keepPDF.path, gonePDF.path, siblingPDF.path])

        // Pass 1: single absence must NOT prune yet.
        ix.pruneIfSettled(currentPaths: [keepPDF.path], rootPrefix: archive.path)
        await ix.inFlightPruneTask?.value
        let afterPass1 = Set(await ix.search("boundarytoken"))
        XCTAssertEqual(afterPass1, [keepPDF.path, gonePDF.path, siblingPDF.path],
                       "Archive/gone.pdf must survive the first absence pass")

        // Pass 2: second consecutive absence prunes Archive/gone.pdf but never ArchiveBox/sibling.pdf.
        ix.pruneIfSettled(currentPaths: [keepPDF.path], rootPrefix: archive.path)
        await ix.inFlightPruneTask?.value

        let afterHits = Set(await ix.search("boundarytoken"))
        XCTAssertEqual(afterHits, [keepPDF.path, siblingPDF.path],
                       "pruning Archive must evict Archive/gone.pdf but preserve ArchiveBox/sibling.pdf")
        await ix.closeForTesting()
    }

    /// S-768(1): Real `setRootCache` root switch mid-index pauses root A in-flight after extraction
    /// has started, switches to root B, releases root A, and verifies root B's scoped index has no A rows.
    func testEndToEndSetRootCacheSwitchMidIndexIsolatesNewRoot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PruneE2E-RootSwitch-\(UUID())")
        let rootA = base.appendingPathComponent("RootA", isDirectory: true)
        let rootB = base.appendingPathComponent("RootB", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var filesA: [ArchiveFile] = []
        for i in 0..<3 {
            let url = rootA.appendingPathComponent("a-\(i).pdf")
            try writeRealPDF(url, text: "roottokenA doc \(i)")
            filesA.append(ArchiveFile(url: url, name: url.lastPathComponent, fileType: "pdf",
                                      tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                                      contentModified: Date(timeIntervalSince1970: 1)))
        }
        var filesB: [ArchiveFile] = []
        for i in 0..<2 {
            let url = rootB.appendingPathComponent("b-\(i).pdf")
            try writeRealPDF(url, text: "roottokenB doc \(i)")
            filesB.append(ArchiveFile(url: url, name: url.lastPathComponent, fileType: "pdf",
                                      tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                                      contentModified: Date(timeIntervalSince1970: 1)))
        }

        let scopeA = ReaderRootCacheScope(markerGUID: UUID(), identity: try XCTUnwrap(ReaderRootIdentity.capture(rootA)), rootPath: rootA.path)
        let scopeB = ReaderRootCacheScope(markerGUID: UUID(), identity: try XCTUnwrap(ReaderRootIdentity.capture(rootB)), rootPath: rootB.path)
        let enteredA = OSAllocatedUnfairLock(initialState: false)
        let releaseA = DispatchSemaphore(value: 0)
        let aPathPrefix = rootA.path
        let ix = ContentIndexer(url: base.appendingPathComponent("scoped.sqlite3"),
                                extractPDFForTesting: { url in
            if url.path.hasPrefix(aPathPrefix) {
                enteredA.withLock { $0 = true }
                _ = releaseA.wait(timeout: .now() + 5)
                return ExtractedContent(fullBody: "roottokenA", strippedBody: "roottokenA", classification: nil, pageCount: 1)
            }
            return ExtractedContent(fullBody: "roottokenB", strippedBody: "roottokenB", classification: nil, pageCount: 1)
        })

        ix.setRootCache(scopeA)
        ix.startIndexing(filesA)
        // Wait asynchronously (without blocking MainActor) until root A's pass is mid-extraction.
        let startedA = await waitUntil(timeout: 5) { enteredA.withLock { $0 } }
        XCTAssertTrue(startedA, "root A pass must begin extracting before switch")
        ix.setRootCache(scopeB)
        for _ in 0..<filesA.count { releaseA.signal() }
        await indexFilesAndWait(ix, filesB)

        let hitsB = Set(await ix.search("roottokenB"))
        let hitsA = Set(await ix.search("roottokenA"))
        XCTAssertEqual(hitsB, Set(filesB.map(\.path)), "root B files must be indexed in scope B")
        XCTAssertTrue(hitsA.isEmpty, "root A rows must not leak into scope B's index")
        await ix.closeForTesting()
    }

    /// S-768(1): Local -> dataless -> local transitions purge stale OCR rows when a file becomes
    /// dataless and re-index cleanly once it is local again.
    func testEndToEndLocalToDatalessToLocalTransitionsPurgeAndReindex() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PruneE2E-Dataless-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        let pdf = base.appendingPathComponent("doc.pdf")
        try writeRealPDF(pdf, text: "datalesstransitiontoken")

        let ix = ContentIndexer(url: base.appendingPathComponent("dataless.sqlite3"))
        let localRow = ArchiveFile(url: pdf, name: "doc.pdf", fileType: "pdf",
                                   tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                                   contentModified: Date(timeIntervalSince1970: 1), isDataless: false)
        let datalessRow = ArchiveFile(url: pdf, name: "doc.pdf", fileType: "pdf",
                                      tags: DocumentTags.parse(raw: ["Unread"], labelNumber: nil),
                                      contentModified: Date(timeIntervalSince1970: 1), isDataless: true)

        await indexFilesAndWait(ix, [localRow])
        let firstHits = await ix.search("datalesstransitiontoken")
        XCTAssertEqual(firstHits, [pdf.path])

        await indexFilesAndWait(ix, [datalessRow])
        let datalessHits = await ix.search("datalesstransitiontoken")
        XCTAssertTrue(datalessHits.isEmpty, "transition to dataless must purge stale OCR row")

        await indexFilesAndWait(ix, [localRow])
        let restoredHits = await ix.search("datalesstransitiontoken")
        XCTAssertEqual(restoredHits, [pdf.path], "transition back to local must re-index the PDF")
        await ix.closeForTesting()
    }

    /// S-768(1): Excluding the only populated folder evicts its rows via `pruneExcluded` without
    /// failing or corrupting the index when `filesToIndex` becomes empty, and re-including restores them.
    func testEndToEndExcludingOnlyPopulatedFolderEvictsAndReindexesCleanly() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PruneE2E-OnlyFolder-\(UUID())")
        let onlyBox = base.appendingPathComponent("OnlyBox", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let pdf = onlyBox.appendingPathComponent("sole.pdf")
        try writeRealPDF(pdf, text: "onlyfoldertoken")

        let ix = ContentIndexer(url: base.appendingPathComponent("onlyfolder.sqlite3"))
        let model = NavigationModel(defaults: fixtureDefaults(pinnedTo: base), indexer: ix, workspaceCacheDirectory: base)
        defer { model.library.start(scope: nil) }

        let pdfPath = CorpusWalker.discoveredPathPrefix(for: pdf) ?? pdf.path
        let indexed = await waitUntil(timeout: 8) { await ix.search("onlyfoldertoken") == [pdfPath] }
        XCTAssertTrue(indexed, "sole populated folder must index initially")

        model.excludedFolders.add("OnlyBox")
        let evicted = await waitUntil(timeout: 5) {
            await ix.excludedPruneTask?.value
            return await ix.search("onlyfoldertoken").isEmpty
        }
        XCTAssertTrue(evicted, "excluding the only populated folder must evict its FTS5 row")
        XCTAssertNil(ix.failure, "empty filesToIndex after excluding sole folder must not fail the indexer")

        model.excludedFolders.remove("OnlyBox")
        let restored = await waitUntil(timeout: 8) { await ix.search("onlyfoldertoken") == [pdfPath] }
        XCTAssertTrue(restored, "re-including the sole folder must re-index its PDF")
        await ix.closeForTesting()
    }
}
