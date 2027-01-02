import ArchiveCore
import Foundation
import ProcessorCore

/// Read-only auto-detection of Archive Reader's configured library root (W50.beta2-proc-r8-wizard-reader-output, F24).
/// Never writes to Archive Reader's preferences or any archive folder.
enum ArchiveReaderRootLocator {
    static let readerBundleID = "com.archivelabapp.reader"
    static let recentFoldersKey = "ar.recentArchiveFolders"
    static let rootBookmarkKey = "archiveRootBookmark"

    private struct RecentFolderEntry: Decodable {
        let path: String
    }

    /// Standard macOS locations for Archive Reader's preference plist (sandboxed container first, then non-sandboxed).
    static func defaultPreferenceURLs(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            homeDirectory
                .appendingPathComponent("Library/Containers/\(readerBundleID)/Data/Library/Preferences/\(readerBundleID).plist"),
            homeDirectory
                .appendingPathComponent("Library/Preferences/\(readerBundleID).plist"),
        ]
    }

    /// Detects Archive Reader's active or most recent library root directory, if it exists on disk.
    nonisolated static func detect(
        preferenceURLs: [URL]? = nil,
        fileManager: FileManager = .default
    ) -> URL? {
        #if DEBUG
        if let override = ProcessorUITestConfiguration.detectedReaderRoot {
            return isExistingDirectory(override, fileManager: fileManager) ? override : nil
        }
        if ProcessorUITestConfiguration.isActive {
            // Never leak the host machine's real Archive Reader library into an unattended UI test.
            return nil
        }
        #endif
        let urls = preferenceURLs ?? defaultPreferenceURLs()
        for plistURL in urls {
            guard let dict = NSDictionary(contentsOf: plistURL) as? [String: Any] else { continue }
            if let found = detect(in: dict, fileManager: fileManager) {
                return found
            }
        }
        return nil
    }

    /// Pure parser over an Archive Reader preferences dictionary, testable without touching user Library files.
    nonisolated static func detect(
        in preferences: [String: Any],
        fileManager: FileManager = .default
    ) -> URL? {
        // 1. Prefer the active Archive Reader root (`archiveRootBookmark`) when resolvable without UI/mounting.
        if let bookmarkData = preferences[rootBookmarkKey] as? Data {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                let standardized = resolved.standardizedFileURL
                if isExistingDirectory(standardized, fileManager: fileManager) {
                    return standardized
                }
            }
        }

        // 2. Fall back to `ar.recentArchiveFolders` (newest first), preferring a validated Reader root marker.
        if let data = preferences[recentFoldersKey] as? Data,
           let entries = try? JSONDecoder().decode([RecentFolderEntry].self, from: data) {
            let existing = entries.compactMap { entry -> URL? in
                let url = URL(fileURLWithPath: entry.path, isDirectory: true).standardizedFileURL
                return isExistingDirectory(url, fileManager: fileManager) ? url : nil
            }
            if let marked = existing.first(where: { hasValidReaderRootMarker(at: $0) }) {
                return marked
            }
            if let first = existing.first {
                return first
            }
        }

        return nil
    }

    nonisolated static func hasValidReaderRootMarker(at url: URL) -> Bool {
        (try? RootMarker.read(at: url))?.kind == .reader
    }

    private nonisolated static func isExistingDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

extension OutputDestination {
    nonisolated static func current(in defaults: UserDefaults = .standard) -> OutputDestination {
        guard let raw = defaults.string(forKey: DefaultsKeys.outputDestination),
              let parsed = OutputDestination(rawValue: raw) else {
            return .archiveReader
        }
        return parsed
    }

    nonisolated func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: DefaultsKeys.outputDestination)
    }
}
