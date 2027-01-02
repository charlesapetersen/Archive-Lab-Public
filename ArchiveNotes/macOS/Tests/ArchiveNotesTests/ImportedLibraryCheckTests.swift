import ArchiveNotesCore
import Foundation
import Testing
@testable import ArchiveNotes

/// Reads an externally imported `.archivenotes` library with the app's own code, and writes nothing to it.
/// Run it with `TEST_RUNNER_ARCHIVE_NOTES_IMPORT_CHECK=<library>`; `…_EDITOR_EVERY=1` puts every note through the editor.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ARCHIVE_NOTES_IMPORT_CHECK"] != nil,
                "set ARCHIVE_NOTES_IMPORT_CHECK to a library to check"))
struct ImportedLibraryCheckTests {
    private static let env = ProcessInfo.processInfo.environment

    private func report(_ what: String, _ bad: [String], of total: Int) {
        print("IMPORT CHECK \(what): \(bad.count) of \(total) differ \(bad.prefix(12))")
        #expect(bad.isEmpty, "\(what): \(bad.count) of \(total)")
    }

    @Test func theAppReadsEveryNoteAndWouldSaveItUnchanged() throws {
        let library = URL(fileURLWithPath: Self.env["ARCHIVE_NOTES_IMPORT_CHECK"]!)
        let every = Int(Self.env["ARCHIVE_NOTES_IMPORT_EDITOR_EVERY"] ?? "") ?? 20
        let homes = try FileManager.default.contentsOfDirectory(at: library.appendingPathComponent("items"), includingPropertiesForKeys: nil)
            .sorted { $0.path < $1.path }
        try #require(!homes.isEmpty)
        var front: [String] = [], blocks: [String] = [], editor: [String] = [], failed: [String] = [], again: [String] = []
        var ids = Set<UUID>(), edited = 0
        for (n, home) in homes.enumerated() {
            try autoreleasepool {
                let name = home.lastPathComponent
                let file = try #require(try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
                    .first { $0.pathExtension == "md" })
                let text = try String(contentsOf: file, encoding: .utf8)
                guard let item = try? FrontMatterCodec.decode(text), let end = text.range(of: "\n---\n") else { front.append(name); return }
                let body = String(text[end.upperBound...])
                ids.insert(item.id)
                if FrontMatterCodec.encode(item) != text || item.id.uuidString.lowercased() != name { front.append(name) }
                let parsed = BlockParser.parse(body)
                if BlockParser.serialize(leadingText: parsed.leadingText, blocks: parsed.blocks) != body { blocks.append(name) }
                guard n % every == 0 else { return }
                edited += 1
                let styled = MarkdownBridge.parseWithStatus(markdown: body)
                if styled.failed { failed.append(name) }
                let saved = MarkdownBridge.serialize(styled.attributed)
                if saved != body { editor.append(name) }
                if MarkdownBridge.serialize(MarkdownBridge.parse(markdown: saved)) != saved { again.append(name) }
                if let out = Self.env["ARCHIVE_NOTES_IMPORT_SAVED"], saved != body {
                    try saved.write(toFile: "\(out)/\(name).md", atomically: true, encoding: .utf8)
                }
            }
        }
        report("front matter", front, of: homes.count)
        report("source blocks", blocks, of: homes.count)
        report("editor could not read", failed, of: edited)
        report("editor save changes the file", editor, of: edited)
        report("second editor save changes it again", again, of: edited)

        let graph = try #require(OrganizationFile.load(from: library))
        let folders = Set(graph.folders.map(\.id))
        #expect(graph.memberships.allSatisfy { folders.contains($0.folderId) && ids.contains($0.itemId) })
        print("IMPORT CHECK folders \(folders.count), filings \(graph.memberships.count), notes \(ids.count)")
    }
}
