import Foundation
import ArchiveCore

/// The single folder the user granted to Reader.
///
/// Closed Beta no longer assigns meaning to a folder name or searches for a companion tree by name.
/// Explicit source links remain usable because they carry their own relative path.
struct ReaderArchiveLayout: Equatable, Sendable {
    let grantedRoot: URL
    let mainRoot: URL
    let jpegRoot: URL
    let needsCommonParentGrant: Bool

    init(grantedRoot: URL) {
        self.grantedRoot = grantedRoot
        mainRoot = grantedRoot
        jpegRoot = grantedRoot
        needsCommonParentGrant = false
    }

    static func isSupportedImage(_ pathExtension: String) -> Bool {
        JPEGPartnerIndex.isSupportedImageExtension(pathExtension)
    }

    static func isContained(_ url: URL, inRootPath rootPath: String) -> Bool {
        // The bookmark can retain a symlink spelling while CorpusWalker reports the resolved spelling.
        // Compare both through realpath when available, so a valid linked root stays writable and a
        // symlink that escapes MAIN cannot widen the tag-write boundary.
        let path = CorpusWalker.discoveredPathPrefix(for: url)
            ?? url.withUnsafeFileSystemRepresentation { raw in raw.map(String.init(cString:)) ?? url.path }
        let rootURL = ExactFileURL.make(rootPath, isDirectory: true)
        let resolvedRoot = CorpusWalker.discoveredPathPrefix(for: rootURL) ?? rootPath
        return isContained(path: path, underRootPath: resolvedRoot)
    }

    /// Byte-exact path containment. Swift string equality and prefix checks consider canonically
    /// equivalent Unicode spellings equal, while the filesystem may hold them as distinct paths.
    static func isContained(path: String, underRootPath rootPath: String) -> Bool {
        let slash: UInt8 = 0x2f
        var prefix = Array(rootPath.utf8)
        if prefix.last != slash { prefix.append(slash) }
        let pathBytes = Array(path.utf8)
        guard pathBytes.count > prefix.count, pathBytes.starts(with: prefix) else { return false }
        let relative = pathBytes.dropFirst(prefix.count)
        return !relative.isEmpty
            && !relative.split(separator: slash).contains { $0 == [0x2e] || $0 == [0x2e, 0x2e] }
    }
}

/// `ReaderArchiveLayout.isContained` for many files at one moment (S-723). `realpath` walks every component of a path,
/// so asking it for each file and each root of a large selection held the main thread; here a root and a folder are
/// resolved once each, and a file costs one `lstat`. The answers are the same: only a folder already resolved lends
/// its spelling, and a name that is itself a link is always resolved in full, so a link out of MAIN stays outside.
///
/// Make one per batch and drop it with the batch: a folder replaced by a link afterwards is not seen.
final class ReaderContainmentBatch {
    /// `realpath`, for tests to count.
    @TaskLocal static var resolver: @Sendable (URL) -> String? = { CorpusWalker.discoveredPathPrefix(for: $0) }

    private let resolve = ReaderContainmentBatch.resolver
    private var roots: [UTF8Key: String] = [:]
    private var folders: [UTF8Key: String?] = [:]
    private var last: (raw: UTF8Key, resolved: String?)?   // one file is asked about for several roots in a row

    func isContained(_ url: URL, inRootPath rootPath: String) -> Bool {
        let raw = url.withUnsafeFileSystemRepresentation { $0.map(String.init(cString:)) }
        let path = raw.flatMap { resolvedPath(of: url, raw: $0) } ?? raw ?? url.path
        return ReaderArchiveLayout.isContained(path: path, underRootPath: resolvedRoot(rootPath))
    }

    private func resolvedRoot(_ rootPath: String) -> String {
        let key = UTF8Key(rootPath)
        if let known = roots[key] { return known }
        let resolved = resolve(ExactFileURL.make(rootPath, isDirectory: true)) ?? rootPath
        roots[key] = resolved
        return resolved
    }

    /// `url`'s path with every link in it followed, or nil where nothing is there. The last name keeps the spelling
    /// it was asked in, which on a case-insensitive volume may not be the one on disk; containment does not read it.
    func resolvedPath(of url: URL) -> String? {
        url.withUnsafeFileSystemRepresentation { $0.map(String.init(cString:)) }.flatMap { resolvedPath(of: url, raw: $0) }
    }

    private func resolvedPath(of url: URL, raw: String) -> String? {
        let key = UTF8Key(raw)
        if let last, last.raw == key { return last.resolved }
        let resolved = resolvePath(of: url, raw: raw)
        last = (key, resolved)
        return resolved
    }

    private func resolvePath(of url: URL, raw: String) -> String? {
        let bytes = raw.utf8
        guard let slash = bytes.lastIndex(of: 0x2f) else { return resolve(url) }
        let name = raw[bytes.index(after: slash)...]
        guard !name.isEmpty, name != ".", name != ".." else { return resolve(url) }
        var info = stat()
        guard lstat(raw, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT != S_IFLNK else { return resolve(url) }
        let folder = slash == bytes.startIndex ? "/" : String(raw[..<slash])
        let key = UTF8Key(folder)
        let resolved: String?
        if let known = folders[key] {
            resolved = known
        } else {
            resolved = resolve(ExactFileURL.make(folder, isDirectory: true))
            folders[key] = .some(resolved)
        }
        guard let resolved else { return resolve(url) }
        return resolved.utf8.last == 0x2f ? resolved + name : resolved + "/" + name
    }
}
