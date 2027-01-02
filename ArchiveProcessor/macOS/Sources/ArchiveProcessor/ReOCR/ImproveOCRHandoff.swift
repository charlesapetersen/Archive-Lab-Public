import AppKit
import ArchiveCoreUI
import ArchiveCore
import Darwin
import Foundation

// MARK: - Improve OCR: an incoming hand-off from the Reader (W44.reocr-processor)

/// Turns an `archiveprocessor://improve-ocr` link into the files the dialog opens for (`execution-plans/reocr/00-plan
/// .md` §3). A hand-off only opens the review dialog: it never runs a reading, spends money, clears a flag or writes a
/// file. The request is checked and recorded by `ImproveOCRRequestStore` (so a replayed link opens nothing twice); the
/// archive is found through the Processor's own saved grant for that root, or the Processor's own folder panel, and
/// must carry the root marker the request names. A path in the request is only ever resolved inside that root.
@MainActor
enum ImproveOCRHandoff {
    enum Outcome: Equatable {
        /// The files, and for a file the Reader named pairs for, those pairs (0-based image/text pairs).
        case open([URL], pairs: [URL: [Int]] = [:])
        /// Shown to the person instead of the dialog.
        case message(String)
    }

    // Earlier bookmarks did not distinguish a panel choice from a manifest hint.
    static let grantsKey = "ImproveOCR.approvedRootGrants"

    /// A link that arrived before the Process Files view could take it (a cold launch, another tab): that view takes it
    /// when it appears.
    static var pending: URL?

    /// Shortcuts already supplied local files. Keep this intake in-process so an external URL
    /// cannot name an arbitrary path or bypass the Reader hand-off's archive checks.
    static func handleLocalFiles(_ urls: [URL]) async -> Outcome {
        guard !urls.isEmpty else { return .message("No local PDFs were provided.") }
        guard urls.allSatisfy(\.isFileURL) else { return .message("Choose local PDF files.") }
        guard await CloudDriveWarning.confirmUse(of: urls) else { return .message("The location was not approved.") }

        var seen = Set<URL>()
        var files: [URL] = []
        for url in urls {
            let file = url.standardizedFileURL
            guard file.pathExtension.lowercased() == "pdf",
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isReadableFile(atPath: file.path) else {
                return .message("“\(url.lastPathComponent)” is not a readable PDF file.")
            }
            if seen.insert(file).inserted { files.append(file) }
        }
        return .open(files)
    }

    static func handle(_ url: URL, connection: ReOCRSupportConnection, defaults: UserDefaults = .standard,
                       privateState: URL = ImproveOCRController.privateFolder.appendingPathComponent("Requests", isDirectory: true),
                       canPresent: @MainActor () -> Bool = { true },
                       chooseRoot: @MainActor (UUID) async -> URL? = askForRoot) async -> Outcome {
        let busy = Outcome.message("Finish the current run or dialog and send the request again.")
        guard !Task.isCancelled, canPresent() else { return busy }
        let request: ImproveOCRRequest
        do { request = try ImproveOCRRequest(url: url) } catch { return .message("This Improve OCR link cannot be read (\(error)).") }
        let support: ReOCRSupportConnection.Connected
        do { support = try connection.resolve() } catch { return .message("\(error)") }
        let store = ImproveOCRRequestStore(sharedSupport: support.url,
                                           privateState: privateState, expectedStoreID: support.storeID)
        switch store.receive(request, consumes: false) {
        case .alreadyOpened: return .message("This Improve OCR request was opened already.")
        case .selectAgain(_, let why): return .message("Select the files again in the Reader: \(why).")
        case .refused(let why): return .message("This Improve OCR request was refused: \(why).")
        case .open(let resolved):
            guard let root = await root(resolved.rootGUID, defaults: defaults, choose: chooseRoot),
                  !Task.isCancelled else {
                return .message("The archive this request names is not available to the Processor.")
            }
            guard canPresent() else { return busy }
            let verification = await Task.detached(priority: .userInitiated) {
                Self.verifyEntries(resolved.entries, rootGUID: resolved.rootGUID, root: root)
            }.value
            guard !Task.isCancelled else {
                return .message("This Improve OCR request was cancelled.")
            }
            let files: [URL]
            let pairs: [URL: [Int]]
            switch verification {
            case .verified(let checkedFiles, let checkedPairs):
                files = checkedFiles
                pairs = checkedPairs
            case .failed(let message):
                return .message(message)
            }
            guard !files.isEmpty else { return .message("The request names no files.") }
            // Record the link as opened only if the workspace can still present it.
            guard canPresent() else { return busy }
            if let used = store.markOpened(resolved.requestID) {
                if case .alreadyOpened = used { return .message("This Improve OCR request was opened already.") }
                return .message("This Improve OCR request cannot be recorded: \(used).")
            }
            return .open(files, pairs: pairs)
        }
    }

    private enum VerificationResult: Sendable {
        case verified([URL], [URL: [Int]])
        case failed(String)
    }

    /// Runs path containment, `stat`, and SHA-256 verification off `@MainActor` (S-498).
    private nonisolated static func verifyEntries(
        _ entries: [ImproveOCRRequestStore.Entry],
        rootGUID: UUID,
        root: URL
    ) -> VerificationResult {
        var files: [URL] = []
        var pairs: [URL: [Int]] = [:]
        for entry in entries {
            if Task.isCancelled { return .failed("This Improve OCR request was cancelled.") }
            let file = root.appendingPathComponent(entry.relativePath)
            // Inside the root after links are resolved, a regular file, and the file the Reader saw.
            var st = stat()
            guard (try? ImproveOCRFlagStore.FileKey(rootGUID: rootGUID, root: root, file: file)) != nil,
                  stat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                return .failed("\(entry.relativePath) is not a file inside the archive.")
            }
            if let n = entry.expectedFileNumber, UInt64(st.st_ino) != n {
                return .failed("\(entry.relativePath) was replaced since it was selected; select it again in the Reader.")
            }
            if let size = entry.expectedByteCount, Int64(st.st_size) != size {
                return .failed("\(entry.relativePath) changed since it was selected; select it again in the Reader.")
            }
            if let sha = entry.expectedSHA256, (try? ReOCRFileWriter.snapshot(file.path))?.sha256 != sha.lowercased() {
                return .failed("\(entry.relativePath) changed since it was selected; select it again in the Reader.")
            }
            files.append(file)
            if let chosen = entry.pairIndices { pairs[file] = chosen }
        }
        return .verified(files, pairs)
    }

    /// The Processor's saved grant or the folder explicitly chosen in its own panel.
    /// A manifest path hint does not participate in granting access.
    static func root(_ guid: UUID, defaults: UserDefaults,
                     choose: @MainActor (UUID) async -> URL?,
                     confirm: @MainActor (URL) async -> Bool = { await CloudDriveWarning.confirmUse(of: [$0]) }) async -> URL? {
        func matches(_ url: URL) -> Bool {
            guard url.isFileURL else { return false }
            var directory = stat()
            var markerFile = stat()
            guard lstat(url.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
                  lstat(url.appendingPathComponent(RootMarker.filename).path, &markerFile) == 0,
                  markerFile.st_mode & S_IFMT == S_IFREG,
                  let marker = try? RootMarker.read(at: url) else { return false }
            return marker.kind == .reader && marker.guid == guid
        }

        let key = guid.uuidString
        if let data = defaults.dictionary(forKey: grantsKey)?[key] as? Data {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
               matches(url) {
                if stale { saveGrant(url, key: key, defaults: defaults) }
                return url
            }
        }

        guard let selected = await choose(guid), !Task.isCancelled,
              await confirm(selected), !Task.isCancelled, matches(selected) else { return nil }
        saveGrant(selected, key: key, defaults: defaults)
        return selected
    }

    private static func saveGrant(_ url: URL, key: String, defaults: UserDefaults) {
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        var grants = defaults.dictionary(forKey: grantsKey) as? [String: Data] ?? [:]
        grants[key] = data
        defaults.set(grants, forKey: grantsKey)
    }

    static func askForRoot(_ guid: UUID) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use This Archive"
        panel.message = "Choose the archive folder the Archive Reader sent these files from."
        return panel.runModal() == .OK ? panel.url : nil
    }
}
