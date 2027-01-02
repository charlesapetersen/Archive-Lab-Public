import Foundation

/// A desktop extension can narrow current CLI grants. It cannot establish or persist a grant.
package struct DesktopSelection: Sendable {
    let archivePaths: Set<Data>
    let notesPath: Data?
    let excludePaths: [String]

    package init(archives: [String], notes: String, exclusions: String, readOnly: String) throws {
        let archives = archives.filter { !$0.isEmpty }
        let trimmedNotes = Self.stripTrailingSlashes(notes)
        guard readOnly == "true", archives.count <= 64,
              archives.allSatisfy({ $0.utf8.first == 0x2F && !$0.utf8.contains(0) }),
              trimmedNotes.isEmpty || (trimmedNotes.utf8.first == 0x2F && !trimmedNotes.utf8.contains(0)
                                       && LocalFiles.isNotesLibrary(trimmedNotes)),
              exclusions.utf8.count <= Wire.requestLimit,
              let paths = try? JSONDecoder().decode([String].self, from: Data(exclusions.utf8)),
              paths.count <= 256 else { throw ReadFailure.invalidRequest }
        for path in paths { _ = try LocalFiles.components(path) }
        archivePaths = Set(archives.map(Self.canonicalize))
        notesPath = trimmedNotes.isEmpty ? nil : Self.canonicalize(trimmedNotes)
        excludePaths = paths
    }

    func includes(_ grant: Grant) -> Bool {
        let path = Self.canonicalize(grant.input.path)
        switch grant.input.kind {
        case .archive: return archivePaths.contains(path)
        case .notes: return notesPath == path
        }
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        var bytes = path.utf8[...]
        while bytes.count > 1 && bytes.last == 0x2F { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isCaseSensitiveVolume(for path: String) -> Bool {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        return (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames == true
    }

    static func canonicalize(_ path: String) -> Data {
        let trimmed = stripTrailingSlashes(path)
        let nfc = trimmed.precomposedStringWithCanonicalMapping
        let normalized = isCaseSensitiveVolume(for: trimmed)
            ? nfc
            : nfc.folding(options: [.caseInsensitive], locale: nil)
        return Data(normalized.utf8)
    }

    func cachePolicy(for grants: [Grant]) throws -> String {
        let selected = grants.filter(includes).map { $0.id.uuidString }.sorted()
        return Wire.sha(try Wire.encode([selected, excludePaths]))
    }
}
