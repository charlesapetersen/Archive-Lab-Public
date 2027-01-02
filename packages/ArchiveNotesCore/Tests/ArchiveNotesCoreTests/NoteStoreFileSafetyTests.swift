@testable import ArchiveNotesCore
import Darwin
import Foundation
import Testing

/// S-636, S-637 and S-638 (`W52.notes-s635-org-store-and-notestore-safety`): sending an entry to the
/// Finder's Trash stays inside the library, a rename that changes only case keeps the plain name, a broken
/// link among a note's assets does not stop a copy, and a dropped index closes its database.
struct NoteStoreFileSafetyTests {
    private struct Fixture {
        let base: URL
        let root: URL
        let outside: URL
        let finderTrash: URL
        let store: NoteStore

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("NoteStoreFileSafety-\(UUID())", isDirectory: true)
            root = base.appendingPathComponent("Library", isDirectory: true)
            outside = base.appendingPathComponent("Outside", isDirectory: true)
            finderTrash = base.appendingPathComponent("FinderTrash", isDirectory: true)
            for dir in [root, outside, finderTrash] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            store = NoteStore(root: root, finderTrashForTesting: finderTrash)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }

        /// Move `path` out of the library and leave a symbolic link to it in its place.
        func standIn(_ path: URL, as name: String) throws -> URL {
            let moved = outside.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.moveItem(at: path, to: moved)
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: moved)
            return moved
        }

        func names(_ dir: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        }
    }

    private func item(title: String = "Interview") -> Item {
        Item(id: UUID(), kind: .note, title: title, dateUncertain: false, tags: [], zotero: [], roundup: false,
             created: Date(), modified: Date(), schema: 1, blocks: [], unknownFrontMatter: [],
             trailingBodyRaw: "Original text.")
    }

    // MARK: - S-636

    @Test func emptyFromTrashRefusesAStandInTrashFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        _ = try await fixture.store.create(note)
        try await fixture.store.delete(note.id)
        let moved = try fixture.standIn(await fixture.store.trashDir(), as: "Trash")
        await #expect(throws: NoteStore.StoreError.self) { try await fixture.store.emptyFromTrash(note.id) }
        #expect(try fixture.names(moved) == [note.id.uuidString.lowercased()])
        #expect(try fixture.names(fixture.finderTrash).isEmpty)
    }

    @Test func deleteTemplateRefusesAStandInTemplatesFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let template = item(title: "Form")
        _ = try await fixture.store.createTemplate(template)
        let moved = try fixture.standIn(await fixture.store.templatesDir(), as: "Templates")
        await #expect(throws: NoteStore.StoreError.self) { try await fixture.store.deleteTemplate(template.id) }
        #expect(try fixture.names(moved) == [template.id.uuidString.lowercased()])
        #expect(try fixture.names(fixture.finderTrash).isEmpty)
    }

    /// A stray `items/<uuid>` with no note in it is cleared before a put-back, but not through a link.
    @Test func putBackRefusesAStandInItemsFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        _ = try await fixture.store.create(note)
        try await fixture.store.delete(note.id)
        let stray = await fixture.store.itemDir(note.id)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        try Data("scan".utf8).write(to: stray.appendingPathComponent("scan.pdf"))
        let moved = try fixture.standIn(stray.deletingLastPathComponent(), as: "items")
        await #expect(throws: NoteStore.StoreError.self) { _ = try await fixture.store.putBack(note.id) }
        #expect(try fixture.names(moved) == [note.id.uuidString.lowercased()])
        #expect(try fixture.names(fixture.finderTrash).isEmpty)
        #expect(await fixture.store.isTrashed(note.id))
    }

    /// The containing folder is exchanged for a link after the first check, while the delete is under way.
    @Test func deleteTemplateRefusesAFolderSwappedDuringTheDelete() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let template = item(title: "Form")
        _ = try await fixture.store.createTemplate(template)
        let templates = await fixture.store.templatesDir()
        let moved = fixture.outside.appendingPathComponent("Templates", isDirectory: true)
        await fixture.store.setLibrarySwapHookForTesting(chosen: templates.appendingPathComponent(template.id.uuidString.lowercased())) {
            try! FileManager.default.moveItem(at: templates, to: moved)
            try! FileManager.default.createSymbolicLink(at: templates, withDestinationURL: moved)
        }
        await #expect(throws: NoteStore.StoreError.self) { try await fixture.store.deleteTemplate(template.id) }
        #expect(await fixture.store.librarySwapFiredForTesting, "the swap never ran")
        #expect(try fixture.names(moved) == [template.id.uuidString.lowercased()])
        #expect(try fixture.names(fixture.finderTrash).isEmpty)
    }

    /// The exchange comes after the last check, so the move itself takes the wrong folder: the
    /// delete is reported as failed, and that folder is whole in the Trash.
    @Test func aFolderSwappedAtTheMoveIsReported() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let template = item(title: "Form")
        _ = try await fixture.store.createTemplate(template)
        let templates = await fixture.store.templatesDir()
        let name = template.id.uuidString.lowercased()
        let moved = fixture.outside.appendingPathComponent("Aside", isDirectory: true)
        let other = fixture.outside.appendingPathComponent("Other", isDirectory: true)
        let keepsake = other.appendingPathComponent(name).appendingPathComponent("keep.txt")
        try FileManager.default.createDirectory(at: keepsake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: keepsake)
        let chosen = await fixture.store.templateDir(template.id).appendingPathComponent("move")
        await fixture.store.setLibrarySwapHookForTesting(chosen: chosen) {
            try! FileManager.default.moveItem(at: templates, to: moved)
            try! FileManager.default.createSymbolicLink(at: templates, withDestinationURL: other)
        }
        let error = await #expect(throws: NoteStore.StoreError.self) { try await fixture.store.deleteTemplate(template.id) }
        #expect(error?.localizedDescription.contains("Put Back") == true)
        #expect(await fixture.store.librarySwapFiredForTesting, "the swap never ran")
        #expect(try fixture.names(moved) == [name], "the template itself was not deleted")
        let trashed = try #require(try fixture.names(fixture.finderTrash).first)
        #expect(try fixture.names(fixture.finderTrash.appendingPathComponent(trashed)) == ["keep.txt"])
    }

    @Test func ordinaryDeletesStillReachTheFinderTrash() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item(), template = item(title: "Form")
        _ = try await fixture.store.create(note)
        _ = try await fixture.store.createTemplate(template)
        try await fixture.store.delete(note.id)
        try await fixture.store.emptyFromTrash(note.id)
        try await fixture.store.deleteTemplate(template.id)
        #expect(try fixture.names(fixture.finderTrash).count == 2)
        #expect(await !fixture.store.isTrashed(note.id))
    }

    @Test(arguments: ["../escaped.png", "sub/a.png", "", ".", "..", "/", "a\0.png"])
    func importAssetRefusesANameThatIsNotOneComponent(name: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        _ = try await fixture.store.create(note)
        await #expect(throws: NoteStore.StoreError.self) {
            _ = try await fixture.store.importAsset(Data("png".utf8), preferredName: name, into: note.id)
        }
        #expect(try fixture.names(await fixture.store.itemDir(note.id)) == ["Interview.md", "assets"])
        #expect(try fixture.names(await fixture.store.assetsDir(note.id)).isEmpty)
    }

    // MARK: - S-637

    @Test func caseOnlyRenameKeepsThePlainName() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var note = item(title: "draft")
        _ = try await fixture.store.create(note)
        note.title = "Draft"
        let ref = try await fixture.store.save(note)
        #expect(ref.url.lastPathComponent == "Draft.md")
        #expect(try fixture.names(await fixture.store.itemDir(note.id)) == ["Draft.md", "assets"])
        #expect(try await fixture.store.load(note.id).title == "Draft")
    }

    /// Another file at the new name, even a hard link to the same note, is still never replaced.
    @Test(arguments: [false, true])
    func renameOntoAnotherFileStillTakesANumberedName(linked: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var note = item(title: "draft")
        let first = try await fixture.store.create(note)
        let dir = await fixture.store.itemDir(note.id)
        let other = dir.appendingPathComponent("Final.md")
        if linked {
            try FileManager.default.linkItem(at: first.url, to: other)
        } else {
            try Data("someone else's".utf8).write(to: other)
        }
        let before = try Data(contentsOf: other)
        // With two names for one file, the note may load from either; `final` differs from both.
        note.title = linked ? "final" : "Final"
        _ = try await fixture.store.save(note)
        #expect(try fixture.names(dir).filter { $0.hasSuffix(".md") }.count == 2, "no file was replaced")
        // Which of two names for one file the note loads from depends on the directory's order.
        if !linked {
            #expect(try fixture.names(dir).contains("Final (2).md"))
            #expect(try Data(contentsOf: other) == before)
        }
    }

    /// A hard link under an unrelated name, as some backup tools make, does not turn a case change into a collision.
    @Test(arguments: ["caf\u{E9}", "cafe\u{301}"])
    func caseOnlyRenameIgnoresAnUnrelatedHardLink(title: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var note = item(title: title)
        let ref = try await fixture.store.create(note)
        try FileManager.default.linkItem(at: ref.url, to: fixture.outside.appendingPathComponent("backup.md"))
        try FileManager.default.linkItem(at: ref.url, to: ref.url.deletingLastPathComponent().appendingPathComponent("backup.bin"))
        note.title = title.capitalized
        #expect(try await fixture.store.save(note).url.lastPathComponent == title.capitalized + ".md")
    }

    private func addOddAssets(_ assets: URL) throws {
        try Data("png".utf8).write(to: assets.appendingPathComponent("a.png"))
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: assets.appendingPathComponent("gone.png").path,
                                  withDestinationPath: "missing.png")
        try fm.createSymbolicLink(atPath: assets.appendingPathComponent("gone-absolute.png").path,
                                  withDestinationPath: assets.appendingPathComponent("missing.png").path)
        try fm.createSymbolicLink(atPath: assets.appendingPathComponent("loop").path, withDestinationPath: "loop")
    }

    /// A named pipe holds nothing to copy, so it is left out rather than ending the copy.
    @Test func duplicateLeavesOutANamedPipe() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        _ = try await fixture.store.create(note)
        let assets = await fixture.store.assetsDir(note.id)
        try Data("png".utf8).write(to: assets.appendingPathComponent("a.png"))
        try #require(mkfifo(assets.appendingPathComponent("pipe").path, 0o644) == 0)
        let copy = try await fixture.store.duplicate(note.id)
        #expect(try fixture.names(await fixture.store.assetsDir(copy.item.id)) == ["a.png"])
    }

    @Test func duplicateCopiesPastBrokenLinks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        _ = try await fixture.store.create(note)
        try addOddAssets(await fixture.store.assetsDir(note.id))
        let copy = try await fixture.store.duplicate(note.id)
        let assets = await fixture.store.assetsDir(copy.item.id)
        #expect(try fixture.names(assets) == ["a.png", "gone-absolute.png", "gone.png", "loop"])
        #expect(try Data(contentsOf: assets.appendingPathComponent("a.png")) == Data("png".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(
            atPath: assets.appendingPathComponent("gone.png").path) == "missing.png")
    }

    @Test func conflictRecoveryKeepsTheDraftPastBrokenLinks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        let ref = try await fixture.store.create(note)
        try addOddAssets(await fixture.store.assetsDir(note.id))
        let text = try String(contentsOf: ref.url, encoding: .utf8)
        try text.replacingOccurrences(of: "Original text.", with: "Outside text.")
            .write(to: ref.url, atomically: true, encoding: .utf8)
        let saved = try await fixture.store.saveBody("My text.", basedOn: "Original text.", for: note.id)
        let draft = try #require(saved.recoveredDraft)
        #expect(try await fixture.store.load(draft.item.id).trailingBodyRaw?.contains("My text.") == true)
        #expect(try fixture.names(await fixture.store.assetsDir(draft.item.id)).contains("a.png"))
    }

    @Test func aDuplicateThatFailsLeavesNoFolderBehind() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        _ = try await fixture.store.create(note)
        let assets = await fixture.store.assetsDir(note.id)
        try Data("png".utf8).write(to: assets.appendingPathComponent("a.png"))
        let sealed = assets.appendingPathComponent("sealed.png")
        try Data("png".utf8).write(to: sealed)
        try #require(chmod(sealed.path, 0) == 0)
        await #expect(throws: (any Error).self) { _ = try await fixture.store.duplicate(note.id) }
        let items = fixture.root.appendingPathComponent("items", isDirectory: true)
        #expect(try fixture.names(items) == [note.id.uuidString.lowercased()])
        #expect(try fixture.names(assets) == ["a.png", "sealed.png"])
    }

    /// A failed copy takes back only what it made: a file that arrived in the new folder meanwhile stays.
    @Test func aDuplicateThatFailsKeepsAFileItDidNotMake() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let note = item()
        _ = try await fixture.store.create(note)
        let assets = await fixture.store.assetsDir(note.id)
        let sealed = assets.appendingPathComponent("sealed.png")
        try Data("png".utf8).write(to: sealed)
        try #require(chmod(sealed.path, 0) == 0)
        let items = fixture.root.appendingPathComponent("items", isDirectory: true)
        let own = note.id.uuidString.lowercased()
        await fixture.store.setLibrarySwapHookForTesting(chosen: items) {
            for name in try! FileManager.default.contentsOfDirectory(atPath: items.path) where name != own {
                try! Data("theirs".utf8).write(to: items.appendingPathComponent(name).appendingPathComponent("theirs.txt"))
            }
        }
        await #expect(throws: (any Error).self) { _ = try await fixture.store.duplicate(note.id) }
        #expect(await fixture.store.librarySwapFiredForTesting)
        let left = try #require(try fixture.names(items).first { $0 != own })
        #expect(try fixture.names(items.appendingPathComponent(left)) == ["theirs.txt"])
    }

    // MARK: - S-638

    /// How many of this process's descriptors are open on a file below `dir`.
    private func openDescriptors(below dir: URL) -> Int {
        guard let real = realpath(dir.path, nil) else { return -1 }
        defer { free(real) }
        let prefix = String(cString: real) + "/"
        return (0..<getdtablesize()).reduce(0) { count, fd in
            var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return count }
            return count + (String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self).hasPrefix(prefix) ? 1 : 0)
        }
    }

    private func useIndex(at url: URL, below dir: URL) async throws {
        let index = NotesIndex(url: url)
        try await index.open()
        #expect(try await index.allFolders().isEmpty)
        #expect(openDescriptors(below: dir) > 0)
    }

    @Test func aDroppedIndexClosesItsDatabase() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for n in 0..<3 {
            try await useIndex(at: fixture.base.appendingPathComponent("index-\(n).sqlite3"), below: fixture.base)
        }
        #expect(openDescriptors(below: fixture.base) == 0)
    }
}
