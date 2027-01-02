import ArchiveCore
import XCTest
@testable import ArchiveReader

@MainActor
final class CatalogueEditJournalTests: XCTestCase {
    func testReopenOffersVerifiedMemberEvenWhenAnotherMemberIsUncertain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let rootID = UUID()
        let identities = ["First.pdf", "Second.pdf"].reduce(into: [String: CatalogueReader.PDFIdentity]()) {
            $0[$1] = .init(fileID: UUID(), contentRevision: UUID(), pageCount: 1)
        }
        let bytes = TestPDFBuilder.textPDFData(pages: ["Catalogue journal test"])
        for (path, identity) in identities {
            try writePair(bytes, path: path, identity: identity, under: root)
        }
        let url = root.appendingPathComponent("local-history.jsonl")
        let journal = CatalogueEditJournal(url: url)
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: rootID, mode: .adopted) { _, occurrence in
            identities[occurrence.relativePath]
        }
        let writer = CatalogueWriter(reader: reader)
        func facts(_ path: String) throws -> ItemFacts.FileFacts {
            try reader.snapshot(.init(relativePDFPaths: [path], isComplete: false)).facts(at: path).file.get()
        }
        let first = try facts("First.pdf")
        let second = try facts("Second.pdf")
        let firstEdit = CatalogueEditJournal.Operation(title: "Flag Change")
        let interruptedEdit = CatalogueEditJournal.Operation(title: "Quality Change")
        try journal.withSession { session in
            for file in [first, second] {
                let occurrence = file.pair.occurrence
                try session.record(.intent(firstEdit, occurrence))
                let receipt = try writer.save([.init(.file(.flagged), .set(.flag(true)))], basedOn: file)
                try session.record(.result(firstEdit.id, occurrence, .changed(XCTUnwrap(receipt.inverse))))
            }
            try session.record(.intent(interruptedEdit, second.pair.occurrence))
            // A process interrupted after its intention might never record the result.
        }

        let reopened = CatalogueEditJournal(url: url)
        XCTAssertEqual(try reopened.read().undo?.title, "Flag Change")
        XCTAssertEqual(try reopened.read().uncertainCount, 1)
        try reopened.withSession { session in
            let undo = try XCTUnwrap(session.history.next(redo: false))
            XCTAssertEqual(undo.inverses.map(\.occurrence), [first.pair.occurrence])
            let inverse = try XCTUnwrap(undo.inverses.first)
            let attempt = CatalogueEditJournal.Operation(direction: .undo(undo.operation.id), title: undo.operation.title)
            try session.record(.intent(attempt, inverse.occurrence))
            let receipt = try writer.reverse(inverse, basedOn: facts("First.pdf"))
            try session.record(.result(attempt.id, inverse.occurrence, .changed(XCTUnwrap(receipt.inverse))))
        }

        XCTAssertNil(try reopened.read().undo)
        XCTAssertEqual(try reopened.read().redo?.title, "Flag Change")
        XCTAssertNil(try facts("First.pdf").pair.record.fileFields.flagged)
        guard case .value(true)? = try facts("Second.pdf").pair.record.fileFields.flagged?.current else {
            return XCTFail("Undo touched the uncertain file.")
        }
        for path in identities.keys {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes)
        }
    }

    func testBulkReplayPreservesReceiptOrderAndClearsRedoOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-bulk-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let rootID = UUID()
        let identity = CatalogueReader.PDFIdentity(fileID: UUID(), contentRevision: UUID(), pageCount: 1)
        let path = "Fixture.pdf"
        try writePair(TestPDFBuilder.textPDFData(pages: ["Scratch"]), path: path, identity: identity, under: root)
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: rootID, mode: .adopted) { _, _ in identity }
        let file = try reader.snapshot(.init(relativePDFPaths: [path], isComplete: false)).facts(at: path).file.get()
        let receipt = try CatalogueWriter(reader: reader).save([.init(.file(.flagged), .set(.flag(true)))], basedOn: file)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let inverse = try XCTUnwrap(receipt.inverse)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(inverse)) as? [String: Any])
        let edit = CatalogueEditJournal.Operation(title: "Bulk edit")
        let undo = CatalogueEditJournal.Operation(direction: .undo(edit.id), title: "Bulk undo")
        var events: [CatalogueEditJournal.Event] = []
        let count = 3_000
        for index in 0..<count {
            let occurrence = CatalogueEditJournal.Occurrence(rootInstanceID: rootID, relativePath: "Page \(index).pdf")
            payload["occurrence"] = try JSONSerialization.jsonObject(with: encoder.encode(occurrence))
            let member = try decoder.decode(CatalogueWriter.Inverse.self, from: JSONSerialization.data(withJSONObject: payload))
            events += [.intent(edit, occurrence), .result(edit.id, occurrence, .changed(member))]
        }
        let occurrences = events.compactMap { event -> CatalogueEditJournal.Occurrence? in
            if case let .intent(_, occurrence) = event { return occurrence }
            return nil
        }
        for occurrence in occurrences.dropLast(2).reversed() {
            events += [.intent(undo, occurrence), .result(undo.id, occurrence, .unchanged)]
        }
        // One actual redo receipt, then new verified work ends that redo branch.
        events += [.intent(undo, inverse.occurrence), .result(undo.id, inverse.occurrence, .changed(inverse))]
        let replacement = CatalogueEditJournal.Operation(title: "New edit")
        events += [.intent(replacement, inverse.occurrence), .result(replacement.id, inverse.occurrence, .changed(inverse))]
        let undoReplacement = CatalogueEditJournal.Operation(direction: .undo(replacement.id), title: "Consume new edit")
        events += [.intent(undoReplacement, inverse.occurrence), .result(undoReplacement.id, inverse.occurrence, .unchanged)]
        let url = root.appendingPathComponent("history.jsonseq")
        var data = Data()
        for event in events {
            data.append(0x1E)
            data.append(try encoder.encode(event))
            data.append(0x0A)
        }
        try data.write(to: url)
        let journal = CatalogueEditJournal(url: url)
        let start = ContinuousClock.now
        try journal.withSession { session in
            XCTAssertNil(session.history.next(redo: true))
            XCTAssertEqual(session.history.next(redo: false)?.inverses.map(\.occurrence), Array(occurrences.suffix(2)))
            XCTAssertEqual(session.history.heads.uncertainCount, 0)
        }
        print("W52 S-718 replay 3000 edited and reversed journal members: \(start.duration(to: .now))")
    }

    func testTornJournalFragmentCanBeFollowedByAValidResult() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-torn-\(UUID()).jsonseq")
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = CatalogueEditJournal(url: url)
        XCTAssertEqual(try journal.read().uncertainCount, 0)
        let operation = CatalogueEditJournal.Operation(title: "Interrupted")
        let occurrence = CatalogueEditJournal.Occurrence(rootInstanceID: UUID(), relativePath: "Scratch.pdf")
        let encoder = JSONEncoder()
        var data = Data([0x1E])
        data.append(try encoder.encode(CatalogueEditJournal.Event.intent(operation, occurrence)))
        data.append(0x0A)
        data.append(0x1E)
        data.append(contentsOf: "{incomplete".utf8)
        data.append(Data(repeating: 0x20, count: 70_000))
        try data.write(to: url)
        XCTAssertEqual(try journal.read().uncertainCount, 1)

        try journal.withSession { session in
            try session.record(.result(operation.id, occurrence, .unchanged))
        }
        XCTAssertEqual(try journal.read().uncertainCount, 0)

        data.append(0x0A)  // with its final newline the malformed record must fail closed
        try data.write(to: url)
        XCTAssertThrowsError(try journal.read())
    }

    func testRunBatchThousandFileBulkEditFlushesInChunksAndReplaysCleanly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-measure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let rootID = UUID()
        let count = 1_000
        let bytes = TestPDFBuilder.textPDFData(pages: ["Scratch measurement page"])
        var identities: [String: CatalogueReader.PDFIdentity] = [:]
        var paths: [String] = []
        paths.reserveCapacity(count)
        for index in 0..<count {
            let path = String(format: "Page-%04d.pdf", index)
            let identity = CatalogueReader.PDFIdentity(fileID: UUID(), contentRevision: UUID(), pageCount: 1)
            identities[path] = identity
            paths.append(path)
            try writePair(bytes, path: path, identity: identity, under: root)
        }
        let lookup = identities
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: rootID, mode: .adopted) { _, occurrence in
            lookup[occurrence.relativePath]
        }
        let snapshot = reader.snapshot(.init(relativePDFPaths: paths, isComplete: true))
        let files = try paths.map { try snapshot.facts(at: $0).file.get() }
        let writer = CatalogueWriter(reader: reader)
        let url = root.appendingPathComponent("measure-history.jsonseq")
        let journal = CatalogueEditJournal(url: url)
        let operation = CatalogueEditJournal.Operation(title: "Flag Change")

        var writeDuration = Duration.zero
        var flushes = 0
        let totalStart = ContinuousClock.now
        try journal.withSession { session in
            try session.runBatch(operation, items: files, occurrence: { $0.pair.occurrence }) { file in
                let t0 = ContinuousClock.now
                let receipt = try writer.save([.init(.file(.flagged), .set(.flag(true)))], basedOn: file)
                writeDuration += t0.duration(to: .now)
                return .changed(try XCTUnwrap(receipt.inverse))
            }
            flushes = session.flushCount
        }
        let totalDuration = totalStart.duration(to: .now)
        let journalDuration = totalDuration - writeDuration
        let expectedFlushes = (count + CatalogueEditJournal.Session.defaultFlushBatchSize - 1)
            / CatalogueEditJournal.Session.defaultFlushBatchSize + 1
        XCTAssertEqual(flushes, expectedFlushes)
        print("W52 S-718 batched 1000-file bulk edit: total=\(totalDuration) write=\(writeDuration) journal=\(journalDuration) flushes=\(flushes)")

        let reopened = CatalogueEditJournal(url: url)
        let heads = try reopened.read()
        XCTAssertEqual(heads.undo?.title, "Flag Change")
        XCTAssertEqual(heads.uncertainCount, 0)
        try reopened.withSession { session in
            let group = try XCTUnwrap(session.history.next(redo: false))
            XCTAssertEqual(group.inverses.map(\.occurrence.relativePath), paths)
        }
    }

    func testRunBatchInterruptionPreservesCompletedAndUnstartedChunks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-interrupt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let rootID = UUID()
        let paths = (0..<5).map { "Doc-\($0).pdf" }
        var identities: [String: CatalogueReader.PDFIdentity] = [:]
        let bytes = TestPDFBuilder.textPDFData(pages: ["Interrupt test"])
        for path in paths {
            let identity = CatalogueReader.PDFIdentity(fileID: UUID(), contentRevision: UUID(), pageCount: 1)
            identities[path] = identity
            try writePair(bytes, path: path, identity: identity, under: root)
        }
        let lookup = identities
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: rootID, mode: .adopted) { _, occurrence in
            lookup[occurrence.relativePath]
        }
        let writer = CatalogueWriter(reader: reader)
        func facts(_ path: String) throws -> ItemFacts.FileFacts {
            try reader.snapshot(.init(relativePDFPaths: [path], isComplete: false)).facts(at: path).file.get()
        }
        let url = root.appendingPathComponent("interrupt-history.jsonseq")
        let journal = CatalogueEditJournal(url: url)

        // First edit succeeds across all 5 files.
        let initialOp = CatalogueEditJournal.Operation(title: "Initial Flag")
        let initialFiles = try paths.map(facts)
        try journal.withSession { session in
            try session.runBatch(initialOp, items: initialFiles, batchSize: 3, occurrence: { $0.pair.occurrence }) { file in
                let receipt = try writer.save([.init(.file(.flagged), .set(.flag(true)))], basedOn: file)
                return .changed(try XCTUnwrap(receipt.inverse))
            }
            XCTAssertEqual(session.flushCount, 3)  // 2 chunk intent flushes + 1 closing flush
        }

        // Second edit aborts mid-way through chunk 1 (at Doc-1.pdf): Doc-0 finished, Doc-1 & Doc-2 had
        // durable intents without results, and chunk 2 (Doc-3 & Doc-4) never recorded intents.
        struct SimulatedCrash: Error {}
        let secondOp = CatalogueEditJournal.Operation(title: "Interrupted Clear")
        let refreshedFiles = try paths.map(facts)
        XCTAssertThrowsError(try journal.withSession { session in
            try session.runBatch(secondOp, items: refreshedFiles, batchSize: 3, occurrence: { $0.pair.occurrence }) { file in
                if file.pair.occurrence.relativePath == "Doc-1.pdf" { throw SimulatedCrash() }
                let receipt = try writer.save([.init(.file(.flagged), .set(.flag(false)))], basedOn: file)
                return .changed(try XCTUnwrap(receipt.inverse))
            }
        })

        let reopened = CatalogueEditJournal(url: url)
        let heads = try reopened.read()
        XCTAssertEqual(heads.uncertainCount, 2)  // Doc-1 and Doc-2 only
        XCTAssertEqual(heads.undo?.title, "Interrupted Clear")
        try reopened.withSession { session in
            // Newest undoable group has Doc-0's verified change.
            let secondUndo = try XCTUnwrap(session.history.next(redo: false))
            XCTAssertEqual(secondUndo.inverses.map(\.occurrence.relativePath), ["Doc-0.pdf"])
            // Undo Doc-0, then check that Initial Flag still offers Doc-0, Doc-3, Doc-4 (not uncertain Doc-1/Doc-2).
            let undoSecond = CatalogueEditJournal.Operation(direction: .undo(secondUndo.operation.id), title: secondUndo.operation.title)
            try session.runBatch(undoSecond, items: secondUndo.inverses, occurrence: \.occurrence) { inverse in
                let receipt = try writer.reverse(inverse, basedOn: facts(inverse.occurrence.relativePath))
                return .changed(try XCTUnwrap(receipt.inverse))
            }
            let firstUndo = try XCTUnwrap(session.history.next(redo: false))
            XCTAssertEqual(firstUndo.operation.id, initialOp.id)
            XCTAssertEqual(firstUndo.inverses.map(\.occurrence.relativePath), ["Doc-0.pdf", "Doc-3.pdf", "Doc-4.pdf"])
        }
        for path in paths {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes)
        }
    }

    func testRunBatchSplitsDuplicateOccurrencesAcrossChunks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-dup-\(UUID()).jsonseq")
        defer { try? FileManager.default.removeItem(at: url) }
        let rootID = UUID()
        let occA = CatalogueEditJournal.Occurrence(rootInstanceID: rootID, relativePath: "A.pdf")
        let occB = CatalogueEditJournal.Occurrence(rootInstanceID: rootID, relativePath: "B.pdf")
        let op = CatalogueEditJournal.Operation(title: "Repeated Occurrence")
        let journal = CatalogueEditJournal(url: url)
        var visited: [String] = []
        try journal.withSession { session in
            try session.runBatch(op, items: [occA, occB, occA], batchSize: 64, occurrence: { $0 }) { occ in
                visited.append(occ.relativePath)
                return .unchanged
            }
            // Split into [A, B] and [A]: 2 intent flushes + 1 closing flush = 3.
            XCTAssertEqual(session.flushCount, 3)
        }
        XCTAssertEqual(visited, ["A.pdf", "B.pdf", "A.pdf"])
        XCTAssertEqual(try journal.read().uncertainCount, 0)
    }

    func testRunBatchSingleFileFlushesIntentAndResult() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-single-\(UUID()).jsonseq")
        defer { try? FileManager.default.removeItem(at: url) }
        let occ = CatalogueEditJournal.Occurrence(rootInstanceID: UUID(), relativePath: "Single.pdf")
        let op = CatalogueEditJournal.Operation(title: "Single Edit")
        let journal = CatalogueEditJournal(url: url)
        try journal.withSession { session in
            try session.runBatch(op, items: [occ], occurrence: { $0 }) { _ in
                XCTAssertEqual(session.flushCount, 1)  // intent already flushed before write begins
                return .unchanged
            }
            XCTAssertEqual(session.flushCount, 2)  // result flushed at end of batch
        }
        XCTAssertEqual(try journal.read().uncertainCount, 0)
    }

    func testPowerLossAfterChunkIntentFlushFailsClosedForActiveChunkOnly() throws {
        // Simulate power loss where chunk 1 (committed + flushed) and chunk 2's intents (flushed)
        // reached storage, but chunk 2's buffered results did not.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-powerloss-\(UUID()).jsonseq")
        defer { try? FileManager.default.removeItem(at: url) }
        let rootID = UUID()
        let occs = (0..<6).map { CatalogueEditJournal.Occurrence(rootInstanceID: rootID, relativePath: "File-\($0).pdf") }
        let op = CatalogueEditJournal.Operation(title: "Bulk Edit")
        let journal = CatalogueEditJournal(url: url)
        try journal.withSession { session in
            // Chunk 1 intents + results, flushed together when chunk 2 intents flush.
            try session.record(occs[0..<3].map { .intent(op, $0) })
            for occ in occs[0..<3] {
                try session.recordBuffered(.result(op.id, occ, .unchanged))
            }
            // Chunk 2 intents flush both chunk 1 results and chunk 2 intents; power loss drops chunk 2 results.
            try session.record(occs[3..<6].map { .intent(op, $0) })
            XCTAssertEqual(session.flushCount, 2)
        }
        let heads = try CatalogueEditJournal(url: url).read()
        XCTAssertEqual(heads.uncertainCount, 3)  // Only chunk 2 (occs 3..<6) is uncertain; chunk 1 is settled.
    }

    // MARK: S-767(4) — Corrupt leading byte, flock contention, uncertain recovery, partial reverse, split-doc drift & CatalogueSaveFinish

    func testCorruptLeadingByteFailsClosedAndRefreshCatalogueEditHistorySurfacesError() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-corrupt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        // Direct journal check: missing 0x1E record separator on byte 0 must fail closed.
        let directURL = root.appendingPathComponent("bad-lead.jsonseq")
        try Data("{\"not\": \"jsonseq\"}\n".utf8).write(to: directURL)
        XCTAssertThrowsError(try CatalogueEditJournal(url: directURL).read()) { error in
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
            XCTAssertEqual((error as NSError).code, CocoaError.fileReadCorruptFile.rawValue)
        }

        // End-to-end NavigationModel.refreshCatalogueEditHistory surfacing read failure.
        _ = try RootMarker.ensure(at: root, kind: .reader, name: "Scratch")
        let bytes = TestPDFBuilder.textPDFData(pages: ["Adopted corrupt journal test"])
        let identity = CatalogueReader.PDFIdentity(fileID: UUID(), contentRevision: UUID(), pageCount: 1)
        try writePair(bytes, path: "Doc.pdf", identity: identity, under: root)

        let indexer = ContentIndexer(url: root.appendingPathComponent("content.sqlite3"))
        let model = NavigationModel(defaults: fixtureDefaults(), indexer: indexer, workspaceCacheDirectory: root)
        defer { model.library.start(scope: nil) }
        XCTAssertNil(model.rootStore.setRoot(root))
        model.setCatalogueMode(true)
        for _ in 0..<200 where model.catalogueReader == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let reader = try XCTUnwrap(model.catalogueReader)
        let journal = CatalogueEditJournal(rootID: reader.rootInstanceID)
        try FileManager.default.createDirectory(at: journal.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: journal.url) }
        try Data("corrupt-leading-byte\n".utf8).write(to: journal.url)

        model.refreshCatalogueEditHistory(force: true)
        for _ in 0..<200 where model.catalogueEditFeedback == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.catalogueEditFeedback, "Catalogue edit history could not be read.")
    }

    func testWithSessionRefusesContendedFlock() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-flock-\(UUID()).jsonseq")
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)

        let journal = CatalogueEditJournal(url: url)
        XCTAssertThrowsError(try journal.withSession { _ in }) { error in
            guard let posix = error as? POSIXError else {
                return XCTFail("Expected POSIXError on contended flock, got \(error)")
            }
            XCTAssertTrue(posix.code == .EWOULDBLOCK || posix.code == .EAGAIN, "unexpected POSIX code: \(posix.code)")
        }

        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        try journal.withSession { session in
            XCTAssertEqual(session.history.heads.uncertainCount, 0)
        }
    }

    func testUncertainRecoveryOutcomeBlocksOnlyAffectedOccurrence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-uncertain-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let rootID = UUID()
        let identities = ["First.pdf", "Second.pdf"].reduce(into: [String: CatalogueReader.PDFIdentity]()) {
            $0[$1] = .init(fileID: UUID(), contentRevision: UUID(), pageCount: 1)
        }
        let bytes = TestPDFBuilder.textPDFData(pages: ["Uncertain recovery test"])
        for (path, identity) in identities {
            try writePair(bytes, path: path, identity: identity, under: root)
        }
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: rootID, mode: .adopted) { _, occ in
            identities[occ.relativePath]
        }
        let writer = CatalogueWriter(reader: reader)
        let url = root.appendingPathComponent("uncertain.jsonseq")
        let journal = CatalogueEditJournal(url: url)
        let first = try reader.snapshot(.init(relativePDFPaths: ["First.pdf"], isComplete: false)).facts(at: "First.pdf").file.get()
        let second = try reader.snapshot(.init(relativePDFPaths: ["Second.pdf"], isComplete: false)).facts(at: "Second.pdf").file.get()

        let edit1 = CatalogueEditJournal.Operation(title: "Initial Flag")
        let edit2 = CatalogueEditJournal.Operation(title: "Recovery Required")
        try journal.withSession { session in
            for file in [first, second] {
                try session.record(.intent(edit1, file.pair.occurrence))
                let receipt = try writer.save([.init(.file(.flagged), .set(.flag(true)))], basedOn: file)
                try session.record(.result(edit1.id, file.pair.occurrence, .changed(try XCTUnwrap(receipt.inverse))))
            }
            // Simulate CatalogueWriter.Failure.recoveryRequired recording .uncertain for Second.pdf.
            try session.record(.intent(edit2, second.pair.occurrence))
            try session.record(.result(edit2.id, second.pair.occurrence, .uncertain("Second.pdf.recovery")))
        }

        let reopened = CatalogueEditJournal(url: url)
        XCTAssertEqual(try reopened.read().uncertainCount, 1)
        try reopened.withSession { session in
            let nextUndo = try XCTUnwrap(session.history.next(redo: false))
            XCTAssertEqual(nextUndo.inverses.map(\.occurrence.relativePath), ["First.pdf"],
                           "uncertain outcome must block older undo for Second.pdf while keeping First.pdf undoable")
        }
    }

    func testMultiFileReversePartialFailureReversesUnchangedPeerAndPreservesBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-partial-rev-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let rootID = UUID()
        let identities = ["A.pdf", "B.pdf"].reduce(into: [String: CatalogueReader.PDFIdentity]()) {
            $0[$1] = .init(fileID: UUID(), contentRevision: UUID(), pageCount: 1)
        }
        let bytes = TestPDFBuilder.textPDFData(pages: ["Partial reverse test"])
        for (path, identity) in identities {
            try writePair(bytes, path: path, identity: identity, under: root)
        }
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: rootID, mode: .adopted) { _, occ in
            identities[occ.relativePath]
        }
        let writer = CatalogueWriter(reader: reader)
        func facts(_ path: String) throws -> ItemFacts.FileFacts {
            try reader.snapshot(.init(relativePDFPaths: [path], isComplete: false)).facts(at: path).file.get()
        }
        let url = root.appendingPathComponent("partial-reverse.jsonseq")
        let journal = CatalogueEditJournal(url: url)
        let editOp = CatalogueEditJournal.Operation(title: "Flag Both")
        try journal.withSession { session in
            for path in ["A.pdf", "B.pdf"] {
                let f = try facts(path)
                try session.record(.intent(editOp, f.pair.occurrence))
                let r = try writer.save([.init(.file(.flagged), .set(.flag(true)))], basedOn: f)
                try session.record(.result(editOp.id, f.pair.occurrence, .changed(try XCTUnwrap(r.inverse))))
            }
        }

        // Externally modify B.pdf's flagged field so reversing editOp on B.pdf conflicts/refuses.
        _ = try writer.save([.init(.file(.flagged), .set(.flag(false)))], basedOn: try facts("B.pdf"))

        var reversedCount = 0
        var refusedCount = 0
        try journal.withSession { session in
            let group = try XCTUnwrap(session.history.next(redo: false))
            let undoOp = CatalogueEditJournal.Operation(direction: .undo(group.operation.id), title: group.operation.title)
            try session.runBatch(undoOp, items: Array(group.inverses.reversed()), occurrence: \.occurrence) { inverse in
                do {
                    let receipt = try writer.reverse(inverse, basedOn: try facts(inverse.occurrence.relativePath))
                    reversedCount += 1
                    return .changed(try XCTUnwrap(receipt.inverse))
                } catch {
                    refusedCount += 1
                    return .refused(String(describing: error))
                }
            }
        }

        XCTAssertEqual(reversedCount, 1)
        XCTAssertEqual(refusedCount, 1)
        XCTAssertNil(try facts("A.pdf").pair.record.fileFields.flagged, "unchanged peer A.pdf must be undone")
        if case .value(false)? = try facts("B.pdf").pair.record.fileFields.flagged?.current {
            // expected: external edit on B.pdf preserved
        } else {
            XCTFail("conflicting peer B.pdf must keep its newer value")
        }
        for path in identities.keys {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes)
        }
    }

    func testCatalogueEditPlanMemberStillRefersDetectsSplitDocDrift() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-journal-drift-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let rootID = UUID()
        let fileID = UUID()
        let contentRev = UUID()
        let identity = CatalogueReader.PDFIdentity(fileID: fileID, contentRevision: contentRev, pageCount: 2)
        let docA = UUID(), docB = UUID()
        let page0ID = UUID(), page1ID = UUID()
        let path = "TwoPage.pdf"
        try TestPDFBuilder.textPDFData(pages: ["Page 1", "Page 2"]).write(to: root.appendingPathComponent(path))
        let companionURL = root.appendingPathComponent(CatalogueRecord.companionFilename(forPDFFilename: path))

        func writeCompanion(split: Bool) throws {
            let docsJSON = split
                ? """
                  [{"id":"\(docA)","ownerFileID":"\(fileID)","fields":{}},
                   {"id":"\(docB)","ownerFileID":"\(fileID)","fields":{}}]
                  """
                : """
                  [{"id":"\(docA)","ownerFileID":"\(fileID)","fields":{}}]
                  """
            let page0Doc = split ? docB : docA
            try Data("""
                {"schema":1,"fileID":"\(fileID)","contentRevision":"\(contentRev)",
                 "revision":"\(UUID())","parents":[],
                 "pages":[{"id":"\(page0ID)","physicalIndex":0,"documentID":"\(page0Doc)","role":"searchable"},
                          {"id":"\(page1ID)","physicalIndex":1,"documentID":"\(docA)","role":"searchable"}],
                 "documents":\(docsJSON),"fileFields":{}}
                """.utf8).write(to: companionURL)
        }

        try writeCompanion(split: false)
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: rootID, mode: .adopted) { _, _ in identity }
        let snap1 = reader.snapshot(.init(relativePDFPaths: [path], isComplete: false))
        let facts1 = try snap1.facts(at: path).file.get()
        let page0 = try XCTUnwrap(facts1.pair.record.pages.first { $0.physicalIndex == 0 })

        let wholeMember = CatalogueEditPlan.Member(source: facts1, page: nil, document: docA)
        let pageMember = CatalogueEditPlan.Member(source: facts1, page: page0, document: docA)
        XCTAssertTrue(wholeMember.stillRefers(to: fileID, in: snap1))
        XCTAssertTrue(pageMember.stillRefers(to: fileID, in: snap1))

        // Split the file into two documents and reassign page 0 to docB.
        try writeCompanion(split: true)
        let snap2 = reader.snapshot(.init(relativePDFPaths: [path], isComplete: false))
        XCTAssertFalse(wholeMember.stillRefers(to: fileID, in: snap2),
                       "whole-file member must reject a record that split into multiple documents")
        XCTAssertFalse(pageMember.stillRefers(to: fileID, in: snap2),
                       "page member must reject a page reassigned to a different document")
    }

    func testCatalogueSaveFinishFiresAtMostOnce() {
        var calls = 0
        let finish = CatalogueSaveFinish { calls += 1 }
        finish.fire()
        finish.fire()
        XCTAssertEqual(calls, 1, "CatalogueSaveFinish must run once even if both caughtUp and timeout fire")
    }

    private func writePair(_ pdf: Data, path: String, identity: CatalogueReader.PDFIdentity, under root: URL) throws {
        let id = UUID()
        try pdf.write(to: root.appendingPathComponent(path))
        try Data("""
            {"schema":1,"fileID":"\(identity.fileID)","contentRevision":"\(identity.contentRevision)",
             "revision":"\(UUID())","parents":[],"pages":[{"id":"\(UUID())","physicalIndex":0,
             "documentID":"\(id)","role":"searchable"}],
             "documents":[{"id":"\(id)","ownerFileID":"\(identity.fileID)","fields":{}}],"fileFields":{}}
            """.utf8).write(to: root.appendingPathComponent(CatalogueRecord.companionFilename(forPDFFilename: path)))
    }
}
