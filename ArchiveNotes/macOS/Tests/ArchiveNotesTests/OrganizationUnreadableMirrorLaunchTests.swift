import Testing
import Foundation
@testable import ArchiveNotes
@testable import ArchiveNotesCore

/// S-296 (`W50.rc3-fresh-s296-verify`): launching against a fresh (empty) index when
/// `organization.json` is present on disk but undecodable (corrupt JSON, unsupported schema
/// version, truncated file) must never overwrite `organization.json` with an empty three-folder
/// graph. `load` must throw and fall back to read-only mode without writing to disk or SQLite.
///
/// Controls: a valid file adopts into a fresh index; a populated-index reload keeps its graph
/// and leaves an unreadable file alone; a missing file still seeds the system folders and writes.
@Suite("Unreadable organization.json preserved on fresh index launch (S-296)")
@MainActor
struct OrganizationUnreadableMirrorLaunchTests {

    private struct SeededStore {
        let dir: URL
        let root: URL
        let mirrorURL: URL
        let indexAURL: URL
        let budgetID: UUID
        let noteID: UUID
        let validBytes: Data
    }

    /// Populates a scratch library under index A with a `Budget` folder and one placement,
    /// flushes `organization.json`, and closes index A.
    private func makeSeededStore() async throws -> SeededStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrgUnreadableLaunch-\(UUID().uuidString)", isDirectory: true)
        let root = dir.appendingPathComponent("Library.archivenotes", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let indexAURL = dir.appendingPathComponent("indexA.sqlite3")
        let indexA = NotesIndex(url: indexAURL)
        try await indexA.open()
        let orgA = OrganizationStore(index: indexA, mirrorDebounce: .milliseconds(1))
        try await orgA.load(storeRoot: root)
        let budget = try await orgA.createFolder(name: "Budget")
        let noteID = UUID()
        try await orgA.addMembership(item: noteID, folder: budget.id)
        await orgA.flushPendingMirror()
        await indexA.close()

        let mirrorURL = root.appendingPathComponent("organization.json")
        let validBytes = try Data(contentsOf: mirrorURL)
        try #require(OrganizationFile.load(from: root)?.folders.contains { $0.id == budget.id } == true)
        return SeededStore(dir: dir, root: root, mirrorURL: mirrorURL, indexAURL: indexAURL,
                           budgetID: budget.id, noteID: noteID, validBytes: validBytes)
    }

    @Test("corrupt JSON in organization.json is never replaced by an empty graph on fresh-index launch")
    func corruptJSONSurvivesFreshIndexLaunch() async throws {
        let seeded = try await makeSeededStore()
        defer { try? FileManager.default.removeItem(at: seeded.dir) }

        let corruptBytes = Data("{ not json".utf8)
        try corruptBytes.write(to: seeded.mirrorURL, options: .atomic)

        let indexB = NotesIndex(url: seeded.dir.appendingPathComponent("indexB.sqlite3"))
        try await indexB.open()
        defer { Task { await indexB.close() } }
        let orgB = OrganizationStore(index: indexB, mirrorDebounce: .milliseconds(1))

        await #expect(throws: OrganizationError.unreadableMirror) {
            try await orgB.load(storeRoot: seeded.root)
        }
        await orgB.flushPendingMirror()

        #expect(orgB.isReadOnlyMirror, "load must fall back to read-only mirror mode")
        #expect(try await indexB.allFolders().isEmpty, "fresh index must not be seeded with an empty graph")
        #expect(try Data(contentsOf: seeded.mirrorURL) == corruptBytes,
                "original unreadable organization.json bytes must survive byte-for-byte")
    }

    @Test("unsupported schema version in organization.json is never replaced on fresh-index launch")
    func unsupportedSchemaSurvivesFreshIndexLaunch() async throws {
        let seeded = try await makeSeededStore()
        defer { try? FileManager.default.removeItem(at: seeded.dir) }

        let originalJSON = try #require(String(data: seeded.validBytes, encoding: .utf8))
        let futureJSON = originalJSON.replacingOccurrences(of: "\"schema\" : 1", with: "\"schema\" : 2")
            .replacingOccurrences(of: "\"schema\":1", with: "\"schema\":2")
        try #require(futureJSON != originalJSON, "precondition: bumped schema version to 2")
        let futureBytes = Data(futureJSON.utf8)
        try futureBytes.write(to: seeded.mirrorURL, options: .atomic)
        try #require(OrganizationFile.load(from: seeded.root) == nil, "precondition: schema 2 is undecodable")

        let indexB = NotesIndex(url: seeded.dir.appendingPathComponent("indexB.sqlite3"))
        try await indexB.open()
        defer { Task { await indexB.close() } }
        let orgB = OrganizationStore(index: indexB, mirrorDebounce: .milliseconds(1))

        await #expect(throws: OrganizationError.unreadableMirror) {
            try await orgB.load(storeRoot: seeded.root)
        }
        await orgB.flushPendingMirror()

        #expect(orgB.isReadOnlyMirror, "load must fall back to read-only mirror mode")
        #expect(try await indexB.allFolders().isEmpty, "fresh index must not be seeded with an empty graph")
        #expect(try Data(contentsOf: seeded.mirrorURL) == futureBytes,
                "schema-2 organization.json bytes must survive byte-for-byte")
    }

    // MARK: - Populated index (S-635)

    /// A clean close leaves the index and the file in step. A file that cannot be read at the next launch is
    /// not replaced from the index; this Mac's folders stay on show, read-only, until the file is dealt with.
    @Test("an unreadable organization.json survives a relaunch on a populated index", arguments: [
        "{ not json", "", "{\"schema\" : 2, \"folders\" : [], \"memberships\" : [], \"assignments\" : []}",
    ])
    func unreadableMirrorSurvivesPopulatedIndexLaunch(text: String) async throws {
        let seeded = try await makeSeededStore()
        defer { try? FileManager.default.removeItem(at: seeded.dir) }
        let unreadable = Data(text.utf8)
        try unreadable.write(to: seeded.mirrorURL, options: .atomic)

        let index = NotesIndex(url: seeded.indexAURL)
        try await index.open()
        let org = OrganizationStore(index: index, mirrorDebounce: .milliseconds(1))
        await #expect(throws: OrganizationError.unreadableMirror) { try await org.load(storeRoot: seeded.root) }
        await org.flushPendingMirror()

        #expect(try Data(contentsOf: seeded.mirrorURL) == unreadable)
        #expect(org.isReadOnlyMirror)
        #expect(org.folders.contains { $0.id == seeded.budgetID }, "this Mac's folders stay on show")
        #expect(org.foldersContaining(item: seeded.noteID) == [seeded.budgetID])
        await #expect(throws: OrganizationError.readOnlyWhileIndexUnavailable) {
            _ = try await org.createFolder(name: "Refused")
        }

        // With the file moved away, the index's folders are published again.
        try FileManager.default.removeItem(at: seeded.mirrorURL)
        try await org.reloadAfterIndexRecovery()
        await org.flushPendingMirror()
        #expect(!org.isReadOnlyMirror)
        #expect(OrganizationFile.load(from: seeded.root)?.folders.contains { $0.id == seeded.budgetID } == true)
        await index.close()
    }

    /// The same, when this Mac also holds a change it never published: the file the change was made against is
    /// gone, so nothing in it can conflict.
    @Test("moving an unreadable organization.json away publishes folders this Mac had not saved yet")
    func unpublishedFoldersSurviveMovingTheUnreadableFileAway() async throws {
        let seeded = try await makeSeededStore()
        defer { try? FileManager.default.removeItem(at: seeded.dir) }
        let index = NotesIndex(url: seeded.indexAURL)
        try await index.open()
        var first: OrganizationStore? = OrganizationStore(index: index, mirrorDebounce: .seconds(30))
        try await #require(first).load(storeRoot: seeded.root)
        await first?.flushPendingMirror()
        let unpublished = try await #require(first).createFolder(name: "Not yet in the file")
        try #require(first?.isMirrorWritePending == true)
        try Data("{ not json".utf8).write(to: seeded.mirrorURL, options: .atomic)
        await first?.flushPendingMirror()
        await first?.drainMirrorForTermination()
        first = nil
        await index.close()

        let reopened = NotesIndex(url: seeded.indexAURL)
        try await reopened.open()
        let org = OrganizationStore(index: reopened, mirrorDebounce: .milliseconds(1))
        await #expect(throws: OrganizationError.unreadableMirror) { try await org.load(storeRoot: seeded.root) }
        #expect(org.folders.contains { $0.id == unpublished.id })

        try FileManager.default.removeItem(at: seeded.mirrorURL)
        try await org.reloadAfterIndexRecovery()
        await org.flushPendingMirror()
        #expect(!org.isReadOnlyMirror)
        let published = try #require(OrganizationFile.load(from: seeded.root)).folders.map(\.id)
        #expect(published.contains(unpublished.id) && published.contains(seeded.budgetID))
        await reopened.close()
    }

    @Test("Reload Library says why, then loads the folders once organization.json is restored")
    func reloadLibraryRecoversFromUnreadableMirror() async throws {
        let seeded = try await makeSeededStore()
        defer { try? FileManager.default.removeItem(at: seeded.dir) }
        let unreadable = Data("{ not json".utf8)
        try unreadable.write(to: seeded.mirrorURL, options: .atomic)
        let index = NotesIndex(url: seeded.indexAURL)
        try await index.open()
        let org = OrganizationStore(index: index, mirrorDebounce: .milliseconds(1))
        try? await org.load(storeRoot: seeded.root)
        try #require(org.isReadOnlyMirror)
        let model = NotesModel(organization: org, index: index, noteStore: NoteStore(root: seeded.root),
                               indexer: NotesIndexer(index: index))

        await model.reloadLibrary()
        await model.indexRecoveryTask?.value
        #expect(org.isReadOnlyMirror)
        #expect(model.statusMessage?.contains("organization.json couldn’t be read") == true)
        #expect(try Data(contentsOf: seeded.mirrorURL) == unreadable)

        try seeded.validBytes.write(to: seeded.mirrorURL, options: .atomic)
        await model.reloadLibrary()
        #expect(!org.isReadOnlyMirror)
        #expect(!model.mirrorReloadFailed)
        #expect(org.folders.contains { $0.id == seeded.budgetID })
        #expect(model.statusMessage?.contains("Folders were loaded.") == true)
        _ = try await org.createFolder(name: "Allowed again")
        await org.flushPendingMirror()
        await index.close()
    }

    // MARK: - Controls

    @Test("control: a valid organization.json adopts normally into a fresh index")
    func validMirrorAdoptsIntoFreshIndex() async throws {
        let seeded = try await makeSeededStore()
        defer { try? FileManager.default.removeItem(at: seeded.dir) }

        let indexB = NotesIndex(url: seeded.dir.appendingPathComponent("indexB.sqlite3"))
        try await indexB.open()
        defer { Task { await indexB.close() } }
        let orgB = OrganizationStore(index: indexB, mirrorDebounce: .milliseconds(1))

        try await orgB.load(storeRoot: seeded.root)
        await orgB.flushPendingMirror()

        #expect(!orgB.isReadOnlyMirror)
        #expect(orgB.folders.contains { $0.id == seeded.budgetID })
        #expect(orgB.foldersContaining(item: seeded.noteID) == [seeded.budgetID])
        #expect(try Data(contentsOf: seeded.mirrorURL) == seeded.validBytes)
    }

    @Test("control: a missing organization.json seeds the system folders and writes the mirror")
    func missingMirrorSeedsSystemFolders() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrgMissingSeed-\(UUID().uuidString)", isDirectory: true)
        let root = dir.appendingPathComponent("Library.archivenotes", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let index = NotesIndex(url: dir.appendingPathComponent("index.sqlite3"))
        try await index.open()
        defer { Task { await index.close() } }
        let org = OrganizationStore(index: index, mirrorDebounce: .milliseconds(1))

        try await org.load(storeRoot: root)
        await org.flushPendingMirror()

        #expect(!org.isReadOnlyMirror)
        let mirrorURL = root.appendingPathComponent("organization.json")
        #expect(FileManager.default.fileExists(atPath: mirrorURL.path))
        let loaded = try #require(OrganizationFile.load(from: root))
        #expect(loaded.folders.count == 3)
    }

    @Test("control: a populated index reload leaves an unreadable organization.json alone and keeps its graph")
    func populatedIndexReloadKeepsGraphWhenMirrorUnreadable() async throws {
        let seeded = try await makeSeededStore()
        defer { try? FileManager.default.removeItem(at: seeded.dir) }

        let indexA = NotesIndex(url: seeded.indexAURL)
        try await indexA.open()
        defer { Task { await indexA.close() } }
        let orgA = OrganizationStore(index: indexA, mirrorDebounce: .milliseconds(1))
        try await orgA.load(storeRoot: seeded.root)
        await orgA.flushPendingMirror()

        let corruptBytes = Data("{ not json".utf8)
        try corruptBytes.write(to: seeded.mirrorURL, options: .atomic)

        #expect(try await orgA.reloadFromMirrorIfChanged() == .unchanged)
        #expect(orgA.folders.contains { $0.id == seeded.budgetID })
        #expect(orgA.foldersContaining(item: seeded.noteID) == [seeded.budgetID])
        #expect(try Data(contentsOf: seeded.mirrorURL) == corruptBytes)
    }
}
