import XCTest
import ArchiveCore
import os
@testable import ArchiveReader

/// W52.reader-s723-perf-realpath-audit-and-folder-dating: what a large selection, an undo refresh and a move of the
/// selection ask of the disk, counted (a time depends on the machine), and that the answers are the ones asked file by
/// file. Scratch files only.
@MainActor
final class ReaderPathStormTests: XCTestCase {
    private var root: URL!
    private var savedLedger: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PathStorm-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Box"), withIntermediateDirectories: true)
        savedLedger = AuditLedger.shared.fileURL
        AuditLedger.shared.fileURL = root.appendingPathComponent("history.jsonl")
    }

    override func tearDown() async throws {
        AuditLedger.shared.fileURL = savedLedger
        try? FileManager.default.removeItem(at: root)
    }

    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func file(_ path: String, tags: [String] = ["Unread", "S"]) throws -> URL {
        let url = root.appendingPathComponent(path)
        try Data("x".utf8).write(to: url)
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
        return url
    }

    private func resolutions(_ body: () -> Void) -> Int {
        let count = OSAllocatedUnfairLock(initialState: 0)
        ReaderContainmentBatch.$resolver.withValue({ url in
            count.withLock { $0 += 1 }
            return CorpusWalker.discoveredPathPrefix(for: url)
        }, operation: body)
        return count.withLock { $0 }
    }

    // MARK: S-723

    func testASelectionResolvesEachFolderOnceAndNotEachFile() throws {
        for i in 0..<60 { try file("Box/\(i).pdf") }
        let model = fixtureNavigationModel(pinnedTo: root)
        let files = model.library.files
        XCTAssertEqual(files.count, 60, "precondition")
        var kept = 0
        XCTAssertLessThan(resolutions { kept = model.reverifyCacheRows(files).files.count }, 10)
        XCTAssertEqual(kept, 60)
        XCTAssertLessThan(resolutions { kept = model.reverifyCacheRows(files, readState: true).files.count }, 10)
        XCTAssertEqual(kept, 60)
        XCTAssertLessThan(resolutions { kept = model.affectedFileCount(forTag: "S") }, 10)
        XCTAssertEqual(kept, 60)
        XCTAssertLessThan(resolutions {
            kept = NavigationModel.tagInventory(files, catalogue: false, mainRoot: root.path).entry(for: "S")?.itemCount ?? 0
        }, 10)
        XCTAssertEqual(kept, 60)
        XCTAssertLessThan(resolutions { kept = model.grantedLiveDocuments(files.map(\.path)).count }, 10)
        XCTAssertEqual(kept, 60)
    }

    func testABatchAnswersAsEachFileDoesAlone() throws {
        let main = try folder("Main"), box = try folder("Main/Caf\u{e9}"), outside = try folder("Main 2")
        let fm = FileManager.default
        let links = root.appendingPathComponent("Linked")
        try fm.createSymbolicLink(at: links, withDestinationURL: main)
        try file("Main/Caf\u{e9}/in.pdf"); try file("Main 2/out.pdf")
        try fm.createSymbolicLink(at: box.appendingPathComponent("escapes.pdf"),
                                  withDestinationURL: outside.appendingPathComponent("out.pdf"))
        try fm.createSymbolicLink(at: outside.appendingPathComponent("enters.pdf"),
                                  withDestinationURL: box.appendingPathComponent("in.pdf"))
        try fm.createSymbolicLink(at: box.appendingPathComponent("dangling.pdf"),
                                  withDestinationURL: root.appendingPathComponent("nowhere.pdf"))
        try fm.createSymbolicLink(at: main.appendingPathComponent("Away"), withDestinationURL: outside)
        let paths = ["Main", "Main/", "Main 2", "Main/Caf\u{e9}/in.pdf", "Main/Cafe\u{301}/in.pdf", "Main/caf\u{e9}/IN.pdf",
                     "Main/Caf\u{e9}/escapes.pdf", "Main/Caf\u{e9}/dangling.pdf", "Main/Caf\u{e9}/missing.pdf",
                     "Main/Away/out.pdf", "Main/Away/enters.pdf", "Main/Away", "Main 2/out.pdf", "Main 2/enters.pdf",
                     "Linked/Caf\u{e9}/in.pdf", "Linked/Caf\u{e9}/escapes.pdf", "Linked", "Main/../Main 2/out.pdf",
                     "Main 2/../Main/Caf\u{e9}/in.pdf", "Main/.", "Main/Gone/x.pdf", "Main/Caf\u{e9}/.."]
        let batch = ReaderContainmentBatch()
        for rootPath in [main.path, links.path, main.path + "/", outside.path, "/", root.path + "/None"] {
            for path in paths {
                let url = URL(fileURLWithPath: root.path + "/" + path), exact = ExactFileURL.make(root.path + "/" + path)
                for asked in [url, exact] {
                    XCTAssertEqual(batch.isContained(asked, inRootPath: rootPath),
                                   ReaderArchiveLayout.isContained(asked, inRootPath: rootPath), "\(path) in \(rootPath)")
                    XCTAssertEqual(batch.resolvedPath(of: asked) == nil,
                                   CorpusWalker.discoveredPathPrefix(for: asked) == nil, path)
                }
            }
        }
        XCTAssertFalse(batch.isContained(box.appendingPathComponent("escapes.pdf"), inRootPath: main.path),
                       "a link out of MAIN is outside it")
        XCTAssertFalse(batch.isContained(main.appendingPathComponent("Away/out.pdf"), inRootPath: main.path))
        XCTAssertTrue(batch.isContained(links.appendingPathComponent("Caf\u{e9}/in.pdf"), inRootPath: main.path))
    }

    // MARK: S-724

    func testAnotherArchivesHistoryIsNotLookedForThroughItsBookmarks() throws {
        let here = try folder("Here")
        _ = try folder("Other")
        let urls = try (0..<20).map { try file("Other/\($0).pdf") }
        for url in urls { _ = try TagWriter.apply(TagDelta(add: ["T"]), to: url) }
        let ledger = AuditLedger(fileURL: AuditLedger.shared.fileURL)
        XCTAssertTrue(ledger.undoGroups(in: here).isEmpty)
        XCTAssertEqual(ledger.bookmarkResolutionCount, 0, "each file is where it was recorded")

        for url in urls { try FileManager.default.removeItem(at: url) }
        XCTAssertTrue(ledger.undoGroups(in: here).isEmpty)
        XCTAssertLessThanOrEqual(ledger.bookmarkResolutionCount, 20)
        let once = ledger.bookmarkResolutionCount
        for _ in 0..<3 { XCTAssertTrue(ledger.undoGroups(in: here).isEmpty) }
        XCTAssertEqual(ledger.bookmarkResolutionCount, once, "a deleted file is looked for once")
        _ = ledger.undoGroups(in: try folder("Third"))
        _ = ledger.undoGroups(in: here)
        XCTAssertGreaterThan(ledger.bookmarkResolutionCount, once, "and again once other folders have been open")
        let twice = ledger.bookmarkResolutionCount
        ledger.notFoundLifetime = .zero
        _ = ledger.undoGroups(in: here)
        XCTAssertEqual(ledger.bookmarkResolutionCount, twice + once, "and again in time: its disk may be back")
    }

    func testAFileMovedIntoAndOutOfTheArchiveIsFollowed() throws {
        let here = try folder("Here"), other = try folder("Other")
        let url = try file("Other/a.pdf")
        for tag in ["T", "U", "V"] { _ = try TagWriter.apply(TagDelta(add: [tag]), to: url) }
        let ledger = AuditLedger(fileURL: AuditLedger.shared.fileURL)
        XCTAssertTrue(ledger.undoGroups(in: here).isEmpty)
        let inside = here.appendingPathComponent("a.pdf")
        try FileManager.default.moveItem(at: url, to: inside)
        for _ in 0..<3 { XCTAssertEqual(ledger.undoGroups(in: here).count, 3, "moved in: its history is offered") }
        XCTAssertEqual(ledger.bookmarkResolutionCount, 1, "three lines about one file")
        let again = here.appendingPathComponent("b.pdf")
        try FileManager.default.moveItem(at: inside, to: again)
        XCTAssertEqual(ledger.undoGroups(in: here).count, 3, "moved again: looked for again")
        try FileManager.default.moveItem(at: again, to: other.appendingPathComponent("c.pdf"))
        XCTAssertTrue(ledger.undoGroups(in: here).isEmpty, "moved out again")
    }

    func testAnUnprovenActionCostsARefreshOneFileAndIsProvenWhenItsFilesAgree() throws {
        let urls = try (0..<20).map { try file("Box/\($0).pdf") }
        AuditLedger.withContext(group: UUID(), files: urls) {
            for url in urls { _ = try? TagWriter.apply(TagDelta(add: ["Bulk"]), to: url) }
        }
        let shared = AuditLedger.shared.fileURL
        var lines = try Data(contentsOf: shared).split(separator: 0x0A)
        lines.removeLast()   // `actionDone`: the app died before it
        try Data(lines.joined(separator: [0x0A]) + [0x0A]).write(to: shared)
        // The records are read newest first, so the first file is the last one checked.
        try (urls[0] as NSURL).setResourceValue(["Unread", "S", "Bulk", "Finder"], forKey: .tagNamesKey)
        let ledger = AuditLedger(fileURL: shared)
        XCTAssertTrue(ledger.undoGroups(in: root).isEmpty)
        XCTAssertEqual(ledger.proofReadCount, 20)
        for _ in 0..<5 { XCTAssertTrue(ledger.undoGroups(in: root).isEmpty) }
        XCTAssertEqual(ledger.proofReadCount, 25)
        try (urls[0] as NSURL).setResourceValue(["Unread", "S", "Bulk"], forKey: .tagNamesKey)
        XCTAssertEqual(ledger.undoGroups(in: root).count, 1)
        XCTAssertEqual(ledger.proofReadCount, 45, "every file is read before an action is proven")
    }

    // MARK: S-725

    /// `covered` as it was before, each name against every run.
    private func coveredByName(_ target: ContainerEditTarget, _ file: ContainerFile, _ names: [String]) -> Int {
        switch target {
        case .directory: return names.count
        case let .run(start, level):
            return names.filter { name in
                ContainerResolver.liveRuns(at: name, in: file.runs).contains { $0.start == start && $0.level == level }
            }.count
        case let .newRun(start, level):
            let end = file.runs.filter { $0.level <= level && ContainerOrder.precedes(start, $0.start) }.map(\.start)
                .min(by: ContainerOrder.precedes)
            return names.filter { name in
                ContainerOrder.atOrBefore(start, name) && end.map { ContainerOrder.precedes(name, $0) } ?? true
            }.count
        }
    }

    func testAFileCountIsTheSameByEveryRoute() {
        struct Seeded: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        var random = Seeded(state: 725)
        let stems = ["IMG_2", "IMG_10", "img_3", "IMG_02", "Caf\u{e9} 1", "Cafe\u{301} 2", "box", "Box 9", "a", "Z", "10", "9"]
        for _ in 0..<300 {
            let names = (0..<Int.random(in: 0...14, using: &random)).map { _ in
                stems.randomElement(using: &random)! + ["", "a", "-1", "-12"].randomElement(using: &random)! + ".pdf"
            }
            let starts = names + stems.map { $0 + ".pdf" }
            let runs = (0..<Int.random(in: 0...8, using: &random)).map { _ in
                ContainerRun(start: starts.randomElement(using: &random)!,
                             level: ContainerLevel.allCases.randomElement(using: &random)!, fields: ContainerFieldSet())
            }
            let file = ContainerFile(runs: runs)
            let sorted = names.sorted(by: ContainerOrder.precedes)
            var targets: [ContainerEditTarget] = [.directory]
            for start in starts {
                for level in ContainerLevel.allCases {
                    targets += [.run(start: start, level: level), .newRun(start: start, level: level)]
                }
            }
            for target in targets {
                let expected = coveredByName(target, file, names)
                XCTAssertEqual(ContainerEdits.covered(by: target, in: file, fileNames: names), expected, "\(target) \(file.runs)")
                XCTAssertEqual(ContainerEdits.covered(by: target, in: file, sortedNames: sorted), expected, "\(target) \(file.runs)")
            }
        }
    }

    func testTheEditorCountsFilesListedInAnyOrder() throws {
        let box = root.appendingPathComponent("Box")
        let value = { ContainerFieldSet([.folder: ContainerValue($0, source: .user, at: Date())]) }
        try ContainerFileStore.write(ContainerFile(runs: [ContainerRun(start: "2.pdf", level: .folder, fields: value("A")),
                                                          ContainerRun(start: "10.pdf", level: .folder, fields: value("B"))]),
                                     directory: box, expecting: nil)
        let paths = ["12", "3", "1", "10", "2", "11", "9"].map { box.path + "/" + $0 + ".pdf" }
        let catalog = ContainerCatalog.build(treeRoot: root, rootPath: root.path, filePaths: paths)
        XCTAssertEqual(catalog.editor(forPath: paths[1])?.scopes[.folder], "the folder from “2.pdf” on, 3 listed files")
        XCTAssertEqual(catalog.editor(forPath: paths[0])?.scopes[.folder], "the folder from “10.pdf” on, 3 listed files")
    }

    // MARK: S-726

    func testReceiptsFindTheirRowsAmongFilesOfTheSameNameAndEitherSpelling() throws {
        _ = try RootMarker.ensure(at: root, kind: .reader, name: "Scratch")
        let guid = try XCTUnwrap(try RootMarker.read(at: root)).guid
        for name in ["A", "B", "B/A"] { _ = try folder(name) }
        let decomposed = "Cafe\u{301}.pdf"
        for path in ["A/1.pdf", "B/1.pdf", "B/A/1.pdf", "A/\(decomposed)", "A/2.pdf"] { try file(path) }
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("PathStormSupport-\(UUID())")
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        func receipt(_ path: String) throws -> UUID {
            let id = UUID()
            try ImproveOCRReceipt(operationID: id, key: try .init(rootGUID: guid, root: root, file: root.appendingPathComponent(path)),
                                  textPages: [1], beforeSHA256: String(repeating: "a", count: 64),
                                  afterSHA256: String(repeating: "b", count: 64), outcome: .published).write(to: support)
            return id
        }
        let one = try receipt("A/1.pdf"), nested = try receipt("B/A/1.pdf"), accented = try receipt("A/Caf\u{e9}.pdf")
        let unlisted = try receipt("A/2.pdf"), gone = try receipt("B/1.pdf")
        try FileManager.default.removeItem(at: root.appendingPathComponent("B/1.pdf"))
        let rows = ["B/A/1.pdf", "A/1.pdf", "A/\(decomposed)"].map { path -> ArchiveFile in
            let url = ExactFileURL.make(root.path + "/" + path)
            return ArchiveFile(url: url, name: url.lastPathComponent, fileType: "PDF",
                               tags: DocumentTags.parse(raw: [], labelNumber: nil), contentModified: nil)
        }
        let (defaults, suite) = ThrowawayDefaults.make("PathStorm-\(UUID().uuidString)")
        defer { ThrowawayDefaults.discard(suite) }
        let scan = ImproveOCRReceiptInbox(defaults: defaults).scan(in: support, skipping: [], archives: [(root, rows)])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: (scan.refresh[0] ?? []).map { ($0.id, $0.path) }),
                       [one: rows[1].path, nested: rows[0].path, accented: rows[2].path])
        XCTAssertEqual(scan.gone[0] ?? [], [gone])
        XCTAssertEqual(scan.notHere, [unlisted])
        XCTAssertTrue(scan.invalid.isEmpty)
    }
}
