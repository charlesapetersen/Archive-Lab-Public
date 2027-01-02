import XCTest
import ArchiveCore
@testable import ArchiveReader

/// W49.reader-batch-writes-async: a bulk Mark, edit, rename, undo or redo runs off the main actor in lanes, with a
/// count and Cancel, and leaves the same files, ledger and undo step as the inline loop did. Scratch files only.
@MainActor
final class TagBatchTests: XCTestCase {
    private var root: URL!
    private var savedLedger: URL!
    private var ledger: AuditLedger { .shared }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TagBatch-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Box"), withIntermediateDirectories: true)
        savedLedger = ledger.fileURL
        ledger.fileURL = root.appendingPathComponent("history.jsonl")
    }

    override func tearDown() async throws {
        ledger.fileURL = savedLedger
        try? FileManager.default.removeItem(at: root)
    }

    private func files(_ n: Int, tags: [String] = ["Unread", "Lincoln"]) throws -> [URL] {
        try (0..<n).map { i in
            let url = root.appendingPathComponent("Box").appendingPathComponent(String(format: "doc-%03d.pdf", i))
            try Data("scratch \(i)".utf8).write(to: url)
            try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
            return url
        }
    }

    private func tags(_ url: URL) -> Set<String> {
        Set(TagReading.read(URL(fileURLWithPath: url.path)).tagNames ?? [])
    }

    /// A model whose batches of more than 4 files run off the main actor, with every row selected.
    private func model() -> NavigationModel {
        let m = fixtureNavigationModel(pinnedTo: root)
        m.tagBatchInlineLimit = 4
        m.selection = Set(m.displayed.map(\.id))
        return m
    }

    /// The ledger's operations as written, markers included.
    private func ledgerOps() throws -> [String] {
        try String(contentsOf: ledger.fileURL, encoding: .utf8).split(separator: "\n").compactMap { line in
            (try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["op"] as? String
        }
    }

    func testLanesKeepEachFilesMembersTogetherAndInOrder() {
        // 0 and 2 share a path, 2 and 4 an inode (a hard link): one lane, in order. 1 and 3 stand alone.
        let keys: [[String]] = [["p:/a", "i:1:10"], ["p:/b"], ["p:/a", "i:1:11"], ["p:/c", "i:1:12"], ["p:/d", "i:1:11"]]
        XCTAssertEqual(TagBatch.lanes(keys), [[0, 2, 4], [1], [3]])
        XCTAssertEqual(TagBatch.lanes([]), [])
    }

    func testPoorOCRFlagChangeUsesTheBatchAndQuitFlush() async throws {
        let urls = try files(30)
        let m = model()
        let targets = m.selectedFiles
        XCTAssertEqual(targets.count, urls.count)
        XCTAssertTrue(m.setPoorOCR(true, on: targets))
        XCTAssertEqual(m.tagBatch?.total, urls.count)
        XCTAssertTrue(m.primaryArchiveIsBusy)
        XCTAssertTrue(m.refuseWhileTagBatchRuns())
        XCTAssertNotNil(m.tagBatchQuitFlush)
        XCTAssertFalse(m.setPoorOCR(false, on: targets))
        await m.tagBatchFinished()
        XCTAssertNil(m.tagBatch)
        XCTAssertNil(m.tagBatchQuitFlush)
        XCTAssertTrue(urls.allSatisfy { tags($0).contains(DocumentTags.poorOCRTag) })
        XCTAssertEqual(ledger.undoGroups(in: root).count, 1)

        m.tagBatchStopAfter = 0
        XCTAssertTrue(m.setPoorOCR(false, on: targets))
        let flush = try XCTUnwrap(m.tagBatchQuitFlush)
        flush()
        XCTAssertNil(m.tagBatch)
        XCTAssertTrue(urls.allSatisfy { tags($0).contains(DocumentTags.poorOCRTag) })
        XCTAssertEqual(ledger.undoGroups(in: root).count, 1)
    }

    func testALargeMarkRunsOffTheMainActorAsOneUndoStep() async throws {
        let urls = try files(30)
        let m = model()
        XCTAssertEqual(m.selectedFiles.count, 30)
        m.mark(.read)
        XCTAssertEqual(m.tagBatch?.total, 30, "the batch is running, not finished, when mark returns")
        XCTAssertEqual(m.undoDepth, 0, "no undo is offered while it runs")
        m.mark(.unread)
        XCTAssertEqual(m.statusMessage, "Wait for the tag change in progress to finish, or cancel it.")
        await m.tagBatchFinished()

        XCTAssertNil(m.tagBatch)
        for url in urls { XCTAssertEqual(tags(url), ["Read", "Lincoln"], url.lastPathComponent) }
        XCTAssertEqual(m.statusMessage, "Marked 30 Read.")
        XCTAssertTrue(m.selectedFiles.allSatisfy { $0.readState == .read }, "the rows show the writes")
        XCTAssertEqual(m.undoDepth, 1)
        // One action: its intent before every record, closed once after the last.
        let ops = try ledgerOps()
        XCTAssertEqual(ops.first, "actionIntent")
        XCTAssertEqual(ops.last, "actionDone")
        XCTAssertEqual(ops.filter { $0 == "readState" }.count, 30)
        XCTAssertEqual(ops.filter { $0 == "actionIntent" }.count, 1, "every file was declared in the one intent")

        m.undoLast()
        XCTAssertEqual(m.tagBatch?.title, "Undoing")
        await m.tagBatchFinished()
        for url in urls { XCTAssertEqual(tags(url), ["Unread", "Lincoln"], url.lastPathComponent) }
        XCTAssertTrue(m.statusMessage.hasPrefix("Undid 30 changes"), m.statusMessage)
        XCTAssertEqual(m.redoDepth, 1)

        m.redoLast()
        await m.tagBatchFinished()
        for url in urls { XCTAssertEqual(tags(url), ["Read", "Lincoln"], url.lastPathComponent) }
        XCTAssertEqual(m.undoDepth, 1, "the redone batch is one undo step again")
    }

    func testCancelStopsBeforeTheNextFileAndKeepsWhatWasWrittenAsOneStep() async throws {
        let urls = try files(40)
        let m = model()
        m.tagBatchStopAfter = 10
        m.applyEdit(.addSubject("Douglass"))
        await m.tagBatchFinished()

        let written = urls.filter { tags($0).contains("Douglass") }
        XCTAssertGreaterThanOrEqual(written.count, 10)
        XCTAssertLessThan(written.count, 40, "lanes stop before their next file")
        XCTAssertEqual(m.statusMessage,
                       "Edited \(written.count) files. Cancelled; \(40 - written.count) files left unchanged.")
        XCTAssertEqual(Set(m.nextUndoFileNames()), Set(written.map(\.lastPathComponent)))

        m.tagBatchStopAfter = nil
        m.undoLast()
        await m.tagBatchFinished()
        for url in urls { XCTAssertEqual(tags(url), ["Unread", "Lincoln"], url.lastPathComponent) }
        XCTAssertEqual(m.undoDepth, 0)
    }

    func testACancelledUndoKeepsTheRestAsAnUndoStepWithoutSpendingAnAttempt() async throws {
        let urls = try files(30)
        let m = model()
        m.tagBatchInlineLimit = 100
        m.mark(.read)                                   // inline
        XCTAssertNil(m.tagBatch)
        m.tagBatchInlineLimit = 4
        m.tagBatchStopAfter = 8
        m.undoLast()
        await m.tagBatchFinished()

        let undone = urls.filter { tags($0).contains("Unread") }
        XCTAssertGreaterThanOrEqual(undone.count, 8)
        XCTAssertLessThan(undone.count, 30)
        XCTAssertTrue(m.statusMessage.hasSuffix("were not undone. Undo again to finish."), m.statusMessage)
        XCTAssertEqual(m.undoDepth, 1, "the rest is the next undo step")
        XCTAssertEqual(m.nextUndoFileNames().count, 30 - undone.count)
        let kept = ledger.entries().filter { $0.retryOf != nil }
        XCTAssertEqual(kept.count, 30 - undone.count)
        XCTAssertTrue(kept.allSatisfy { $0.attempt == 1 }, "nothing was tried on them")

        m.tagBatchStopAfter = nil
        m.undoLast()
        await m.tagBatchFinished()
        for url in urls { XCTAssertEqual(tags(url), ["Unread", "Lincoln"], url.lastPathComponent) }
        XCTAssertEqual(m.statusMessage.contains("Cancelled"), false, m.statusMessage)
    }

    func testALargeRenameRunsOffTheMainActor() async throws {
        let urls = try files(12)
        let m = model()
        m.renameTag(from: "Lincoln", to: "Douglass")
        XCTAssertNotNil(m.tagBatch)
        await m.tagBatchFinished()
        for url in urls { XCTAssertEqual(tags(url), ["Unread", "Douglass"], url.lastPathComponent) }
        XCTAssertEqual(m.statusMessage, "Renamed “Lincoln” → “Douglass” on 12 files.")
        XCTAssertEqual(m.undoDepth, 1)
    }

    func testAQuitStopsTheBatchAndReportsItBeforeTheProcessEnds() async throws {
        let urls = try files(200)
        let m = model()
        m.mark(.read)
        XCTAssertNotNil(m.tagBatchQuitFlush)
        // The lanes run without the main actor: they make progress while it sleeps, and while a quit blocks it.
        for _ in 0..<500 where (m.tagBatchControl?.done ?? 0) < 5 { try await Task.sleep(for: .milliseconds(10)) }
        m.tagBatchQuitFlush?()                           // what willTerminate does, on the main thread
        XCTAssertNil(m.tagBatch)
        XCTAssertNil(m.tagBatchQuitFlush)
        let written = urls.filter { tags($0).contains("Read") }
        XCTAssertGreaterThanOrEqual(written.count, 5)
        XCTAssertEqual(m.statusMessage, "Marked \(written.count) Read." + NavigationModel.cancelledNote(200 - written.count))
        XCTAssertEqual(try ledgerOps().last, "actionDone", "the action is closed, not left as a barrier")
        XCTAssertEqual(m.undoDepth, 1)
        await m.tagBatchFinished()                       // the batch's own report then does nothing
        XCTAssertEqual(m.undoDepth, 1)
    }

    func testTriageDoesNotMoveOnWhileABatchRuns() async throws {
        _ = try files(12)
        let m = model()
        m.mark(.read)
        let before = m.selection
        m.markReadAndAdvance()
        XCTAssertEqual(m.selection, before, "a refused mark does not move the selection")
        XCTAssertEqual(m.statusMessage, "Wait for the tag change in progress to finish, or cancel it.")
        await m.tagBatchFinished()
    }

    func testAnImmediateCancelWritesNothingAndLeavesNoUndoStep() async throws {
        let urls = try files(10)
        let m = model()
        m.tagBatchStopAfter = 0                          // cancelled before the lanes can start
        m.mark(.read)
        m.cancelTagBatch()
        XCTAssertEqual(m.tagBatch?.cancelling, true)
        await m.tagBatchFinished()
        for url in urls { XCTAssertEqual(tags(url), ["Unread", "Lincoln"]) }
        XCTAssertEqual(m.statusMessage, "Marked 0 Read. Cancelled; 10 files left unchanged.")
        XCTAssertEqual(m.undoDepth, 0)
    }
    func testRetryTouchesOnlyFailedMembersAndRefusesAReplacement() throws {
        let urls = try files(3)
        let m = model()
        let successful = try TagWriter.setReadState(.read, on: urls[0])
        func refused(_ url: URL) -> TagBatchWrite {
            TagBatchWrite.attempt(url, identity: FileIdentity.capture(url), readStateOnly: true,
                                  write: { throw TagWriteError.coordinationFailed("temporary failure") },
                                  retry: { try TagWriter.setReadState(.read, on: url, expecting: $0) })
        }
        let failed = refused(urls[1])
        let replacement = refused(urls[2])
        try Data("replacement".utf8).write(to: urls[2], options: .atomic)
        try (urls[2] as NSURL).setResourceValue(["Unread", "Replacement"], forKey: .tagNamesKey)
        _ = try TagWriter.setReadState(.unread, on: urls[0]) // an intervening change to a successful member

        m.offerTagRetry([0: .wrote(successful), 1: failed, 2: replacement], root: m.rootStore.root)
        try XCTUnwrap(m.batchRetry)()
        XCTAssertEqual(tags(urls[0]), ["Unread", "Lincoln"])
        XCTAssertEqual(tags(urls[1]), ["Read", "Lincoln"])
        XCTAssertEqual(tags(urls[2]), ["Unread", "Replacement"])
        XCTAssertNil(m.batchRetry)
        XCTAssertEqual(ledger.undoGroups(in: root).last?.map(\.path), [urls[1].path])
    }

    func testRetryOmitsUnverifiedWritesAndCancelledMembers() throws {
        let url = try XCTUnwrap(files(1).first)
        let result = TagBatchWrite.attempt(url, identity: FileIdentity.capture(url),
                                          write: { throw TagWriteError.verificationFailed("uncertain") },
                                          retry: { _ in fatalError("An uncertain write must not be retried") })
        XCTAssertTrue(TagRetryMember.failedMembers([0: result]).isEmpty)
    }

    // MARK: S-767 — Real mid-batch failures and TagBatch.execute stale detection

    private func setUnreadable(_ url: URL, _ unreadable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: unreadable ? 0o000 : 0o600], ofItemAtPath: url.path)
    }

    /// S-767(2): Real background `mark`, `applyEdit`, and `renameTag` batches where member 3 of 5 fails
    /// (temporarily unreadable `0o000`, producing real `TagWriteError.unreadable`) complete the other 4
    /// members, offer targeted retry, and retry only member 3.
    func testRealMidBatchFailureAndTargetedRetryAcrossMarkApplyEditAndRenameTag() async throws {
        let urls = try files(5)
        let failedURL = urls[2]
        defer { try? setUnreadable(failedURL, false) }

        let m = model()
        m.tagBatchInlineLimit = 2  // 5 files runs on the real background TagBatch.execute path

        // 1. Real background `mark(.read)` with member 3 unreadable (0o000)
        try setUnreadable(failedURL, true)
        m.mark(.read)
        XCTAssertNotNil(m.tagBatch)
        await m.tagBatchFinished()
        try setUnreadable(failedURL, false)

        for (idx, url) in urls.enumerated() {
            if idx == 2 {
                XCTAssertEqual(tags(url), ["Unread", "Lincoln"], "unreadable member 3 must stay Unread")
            } else {
                XCTAssertEqual(tags(url), ["Read", "Lincoln"], "member \(idx) must be Read")
            }
        }
        XCTAssertNotNil(m.batchRetry, "retryable unreadable failure must offer batchRetry")

        // Intervening edit to member 0 must not be clobbered when retrying member 3.
        _ = try TagWriter.setReadState(.unread, on: urls[0])
        try XCTUnwrap(m.batchRetry)()
        await m.tagBatchFinished()
        XCTAssertEqual(tags(urls[0]), ["Unread", "Lincoln"], "retry must not re-touch already-succeeded member 0")
        XCTAssertEqual(tags(failedURL), ["Read", "Lincoln"], "retry must update previously failed member 3")

        // 2. Real background `applyEdit(.addSubject("Draft"))` with member 3 unreadable
        try setUnreadable(failedURL, true)
        m.applyEdit(.addSubject("Draft"))
        XCTAssertNotNil(m.tagBatch)
        await m.tagBatchFinished()
        try setUnreadable(failedURL, false)

        for (idx, url) in urls.enumerated() {
            XCTAssertEqual(tags(url).contains("Draft"), idx != 2, "applyEdit member \(idx)")
        }
        XCTAssertNotNil(m.batchRetry)
        // Intervening removal of "Draft" on member 0 must survive retry of member 3.
        _ = try TagWriter.apply(TagDelta(remove: ["Draft"]), to: urls[0])
        try XCTUnwrap(m.batchRetry)()
        await m.tagBatchFinished()
        XCTAssertFalse(tags(urls[0]).contains("Draft"), "applyEdit retry must not re-touch already-succeeded member 0")
        XCTAssertTrue(tags(failedURL).contains("Draft"), "applyEdit retry must update member 3")

        // 3. Real background `renameTag(from: "Lincoln", to: "Douglass")` with member 3 unreadable
        try setUnreadable(failedURL, true)
        m.renameTag(from: "Lincoln", to: "Douglass")
        XCTAssertNotNil(m.tagBatch)
        await m.tagBatchFinished()
        try setUnreadable(failedURL, false)

        for (idx, url) in urls.enumerated() {
            XCTAssertEqual(tags(url).contains("Douglass"), idx != 2, "renameTag member \(idx)")
            XCTAssertEqual(tags(url).contains("Lincoln"), idx == 2, "renameTag member \(idx) old token")
        }
        XCTAssertNotNil(m.batchRetry)
        // Intervening revert of member 0 back to "Lincoln" must survive retry of member 3.
        _ = try TagWriter.renameToken(from: "Douglass", to: "Lincoln", on: urls[0])
        try XCTUnwrap(m.batchRetry)()
        await m.tagBatchFinished()
        XCTAssertTrue(tags(urls[0]).contains("Lincoln"), "renameTag retry must not re-touch already-succeeded member 0")
        XCTAssertFalse(tags(urls[0]).contains("Douglass"))
        XCTAssertTrue(tags(failedURL).contains("Douglass"))
        XCTAssertFalse(tags(failedURL).contains("Lincoln"))
    }

    /// S-767(2): Real background batch where member 3 is unlinked before write completes the other 4
    /// members cleanly without crashing or blocking the batch.
    func testRealMidBatchUnlinkedMemberFailsWithoutBlockingPeers() async throws {
        let urls = try files(5)
        let m = model()
        m.tagBatchInlineLimit = 2
        try FileManager.default.removeItem(at: urls[2])

        m.mark(.read)
        XCTAssertNotNil(m.tagBatch)
        await m.tagBatchFinished()

        for (idx, url) in urls.enumerated() where idx != 2 {
            XCTAssertEqual(tags(url), ["Read", "Lincoln"], "surviving member \(idx) must be Read")
        }
        XCTAssertTrue(m.statusMessage.contains("1 could not update"), "status: \(m.statusMessage)")
    }

    /// S-767(2): `TagBatch.execute` detects an overtaken write (external tag mutation after the lane's
    /// write returned) and reports only that URL in `outcome.stale`.
    func testTagBatchExecuteDetectsOvertakenWriteAsStale() async throws {
        let urls = try files(2)
        let control = TagBatch.Control()
        let outcome = await TagBatch.execute(
            count: urls.count,
            keys: { TagBatch.keys(path: urls[$0].path, file: AuditLedger.fileNumber(urls[$0])) },
            group: UUID(),
            files: urls,
            control: control,
            written: { (w: TagBatchWrite) in w.result }
        ) { members, ctrl in
            var out: [(Int, TagBatchWrite)] = []
            for i in members {
                let url = urls[i]
                let write = TagBatchWrite.attempt(url, identity: FileIdentity.capture(url),
                                                  write: {
                    let result = try TagWriter.apply(TagDelta(add: ["BatchTag"]), to: url)
                    if i == 1 {
                        // External concurrent edit overtakes this lane's write before execute() finishes.
                        try (URL(fileURLWithPath: url.path) as NSURL)
                            .setResourceValue(["Unread", "Overtaken"], forKey: .tagNamesKey)
                    }
                    return result
                }, retry: { _ in fatalError("unused") })
                out.append((i, write))
                ctrl.step()
            }
            return out
        }

        XCTAssertEqual(outcome.results.count, 2)
        XCTAssertFalse(outcome.stale.contains(urls[0]), "untouched write must not be marked stale")
        XCTAssertTrue(outcome.stale.contains(urls[1]), "overtaken write must be reported in outcome.stale")
    }

}
