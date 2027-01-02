import ArchiveCore
import Darwin
import Foundation

/// A frozen filing request that survives relaunch or a partially published pair.
struct ProcessorCatalogueFiling: Codable, Sendable {
    let operationID: UUID
    let root: URL
    let rootInstanceID: UUID
    let relativePath: String
    let destination: CataloguePairFiler.Destination
    private var occurrence: CatalogueAssociation.Occurrence {
        CatalogueAssociation.Occurrence(rootInstanceID: rootInstanceID, relativePath: relativePath)
    }

    init(operationID: UUID, root: URL, rootInstanceID: UUID, destination: URL) throws {
        let directory = root.standardizedFileURL
        let relative = try Self.relativeComponents(destination, in: directory)
        guard !relative.isEmpty else { throw ItemFacts.Unavailable.invalid(.root) }
        try Self.withDirectory(destination.deletingLastPathComponent(), in: directory) { _ in }
        let path = relative.joined(separator: "/")
        let occurrence = CatalogueAssociation.Occurrence(rootInstanceID: rootInstanceID, relativePath: path)
        let filer = try Self.filer(root: directory, instance: rootInstanceID)
        self.operationID = operationID
        self.root = directory
        self.rootInstanceID = rootInstanceID
        relativePath = path
        self.destination = try filer.destination(at: occurrence)
    }

    /// Files the prepared PDF and its catalogue companion; Finder tags are never carried onto filed output
    /// (W49.storage-finder-drop-mirror).
    func file(preparedPDF: URL, record data: Data, preservation: ProcessorPreservationFiling? = nil, sources: [URL] = [])
        throws -> CataloguePairFiler.Receipt {
        _ = sources
        let record = try CatalogueRecord(json: data)
        guard try preservation?.manifest.digest() == record.preservationManifestSHA256 else {
            throw PreservationCopy.Failure.unverified
        }
        let verify: ((Int32) throws -> Void)? = preservation.map { preservation in
            { parent in try preservation.file(in: parent, record: record) }
        }
        let filer = try Self.filer(root: root, instance: rootInstanceID)
        return try filer.filePair(operationID: operationID, at: occurrence, record: record,
                                  preparedPDF: preparedPDF, destination: destination,
                                  verifyPreservation: verify)
    }

    /// Standalone ("Another app") filing: publishes the PDF directly with no `.archivesuite.json` companion,
    /// verifying the prepared PDF against its frozen `CatalogueRecord` identity and destination directory
    /// identity (`withFiledDirectory`), and when preservation originals are opted in, mirrors their exact
    /// relative folders and filenames under `<outputRoot>/Preservation/` (W50.beta2-proc-r8-wizard-reader-output, F23-F24).
    /// Returns the filed PDF's relative path inside `root`.
    func fileStandalone(preparedPDF: URL, record data: Data, preservation: ProcessorPreservationFiling? = nil) throws -> String {
        let record = try CatalogueRecord(json: data)
        if let preservation {
            guard try preservation.manifest.digest() == record.preservationManifestSHA256 else {
                throw PreservationCopy.Failure.unverified
            }
        }
        let components = relativePath.split(separator: "/").map(String.init)
        guard let pdfName = components.last, !pdfName.isEmpty else {
            throw ItemFacts.Unavailable.invalid(.root)
        }
        let relativeParent = Array(components.dropLast())

        // 1. Verify the prepared PDF carries the exact frozen identity from the filing plan via an open
        //    descriptor (never file a truncated or replaced staging file).
        let prepFD = open(preparedPDF.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard prepFD >= 0 else { throw Self.ioError() }
        let preparedIdentity: CatalogueReader.PDFIdentity?
        do {
            preparedIdentity = try CataloguePDFIdentity.identify(prepFD, at: occurrence)
            close(prepFD)
        } catch {
            close(prepFD)
            throw error
        }
        guard let preparedIdentity,
              preparedIdentity.fileID == record.fileID,
              preparedIdentity.contentRevision == record.contentRevision else {
            throw PreservationCopy.Failure.unverified
        }

        // 2. File mirrored preservation originals first (under `<root>/Preservation/<relativeParent>/`),
        //    so no PDF is claimed before its untouched originals are verified on disk.
        if let preservation {
            try fileMirroredPreservation(preservation, relativeParent: relativeParent)
        }

        // 3. Publish the PDF atomically through the pinned destination-directory identity guard
        //    (`withFiledDirectory`), verifying the published file's identity matches the frozen record.
        try withFiledDirectory { parent in
            try Self.copyExport(preparedPDF, to: pdfName, in: parent, acceptMatchingExisting: true)
            let pubFD = openat(parent, pdfName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard pubFD >= 0 else { throw PreservationCopy.Failure.unverified }
            defer { close(pubFD) }
            guard let publishedIdentity = try CataloguePDFIdentity.identify(pubFD, at: occurrence),
                  publishedIdentity.fileID == record.fileID,
                  publishedIdentity.contentRevision == record.contentRevision else {
                throw PreservationCopy.Failure.unverified
            }
        }
        return relativePath
    }

    private func fileMirroredPreservation(_ preservation: ProcessorPreservationFiling,
                                          relativeParent: [String]) throws {
        guard preservation.sources.map(\.source) == preservation.manifest.sources else {
            throw PreservationCopy.Failure.unverified
        }
        var preservationFolder = root.appendingPathComponent(PreservationCopy.directoryName, isDirectory: true)
        for component in relativeParent {
            preservationFolder = preservationFolder.appendingPathComponent(component, isDirectory: true)
        }
        try Self.withDirectory(preservationFolder, in: root) { dirFD in
            for (index, intake) in preservation.sources.enumerated() {
                try Task.checkCancellation()
                let baseName = preservation.manifest.storedName(at: index)
                let expected = intake.source.fingerprint
                let targetName = try Self.resolveMirroredTargetName(baseName, expected: expected, in: dirFD)
                if let alreadyVerified = targetName.alreadyVerified, alreadyVerified {
                    continue
                }
                let finalName = targetName.name
                let pending = ".archivesuite-preservation-incoming-" + UUID().uuidString.lowercased()
                let outFD = openat(dirFD, pending, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
                guard outFD >= 0 else { throw Self.ioError() }
                defer {
                    var held = stat(), named = stat()
                    if fstat(outFD, &held) == 0, fstatat(dirFD, pending, &named, AT_SYMLINK_NOFOLLOW) == 0,
                       held.st_dev == named.st_dev, held.st_ino == named.st_ino {
                        _ = unlinkat(dirFD, pending, 0)
                    }
                    close(outFD)
                }
                try intake.read { inputFD in
                    guard fcopyfile(inputFD, outFD, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                        throw Self.ioError()
                    }
                }
                var written = stat(), pendingNamed = stat(), published = stat()
                guard try PreservationCopy.Fingerprint(reading: outFD) == expected,
                      fcntl(outFD, F_FULLFSYNC) == 0,
                      fstat(outFD, &written) == 0,
                      fstatat(dirFD, pending, &pendingNamed, AT_SYMLINK_NOFOLLOW) == 0,
                      written.st_dev == pendingNamed.st_dev, written.st_ino == pendingNamed.st_ino,
                      renameatx_np(dirFD, pending, dirFD, finalName, UInt32(RENAME_EXCL)) == 0,
                      fstatat(dirFD, finalName, &published, AT_SYMLINK_NOFOLLOW) == 0,
                      written.st_dev == published.st_dev, written.st_ino == published.st_ino else {
                    throw PreservationCopy.Failure.unverified
                }
            }
            guard fsync(dirFD) == 0 else { throw Self.ioError() }
        }
    }

    /// Finds an idempotent match or collision-free name in the mirrored `Preservation/` folder,
    /// reusing stable descriptor/stat checks so a previously-moved PDF's leftover original never
    /// blocks filing or gets overwritten.
    private static func resolveMirroredTargetName(_ baseName: String, expected: PreservationCopy.Fingerprint,
                                                  in dirFD: Int32) throws -> (name: String, alreadyVerified: Bool?) {
        let ns = baseName as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? baseName : ns.deletingPathExtension
        for attempt in 0..<1000 {
            let suffix = " (\(attempt + 1))" + (ext.isEmpty ? "" : "." + ext)
            let candidate = attempt == 0 ? baseName : ProcessorPreservationFiling.boundedName(stem: stem, suffix: suffix)
            var st = stat()
            if fstatat(dirFD, candidate, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return (candidate, false) }
                throw Self.ioError()
            }
            // Existing entry: verify through a stable descriptor whether it already holds the exact original bytes.
            if Self.matchesExistingPreservation(candidate, expected: expected, in: dirFD) {
                return (candidate, true)
            }
        }
        throw PreservationCopy.Failure.unverified
    }

    private static func matchesExistingPreservation(_ name: String, expected: PreservationCopy.Fingerprint,
                                                    in dirFD: Int32) -> Bool {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size == expected.byteCount,
              (try? PreservationCopy.Fingerprint(reading: fd)) == expected,
              fstatat(dirFD, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            return false
        }
        return true
    }

    private static func filer(root: URL, instance: UUID) throws -> CataloguePairFiler {
        try CataloguePairFiler(reader: CatalogueReader(grantedRoot: root, rootInstanceID: instance, mode: .adopted,
                                                      identifyPDF: CataloguePDFIdentity.identify))
    }

    private static func relativeComponents(_ url: URL, in root: URL) throws -> [String] {
        let base = root.standardizedFileURL.pathComponents
        let path = url.standardizedFileURL.pathComponents
        guard url.isFileURL, root.isFileURL, path.starts(with: base, by: { $0.utf8.elementsEqual($1.utf8) }) else {
            throw ItemFacts.Unavailable.invalid(.root)
        }
        return Array(path.dropFirst(base.count))
    }

    static func prepareDirectory(_ folder: URL, in root: URL) throws {
        try withDirectory(folder, in: root) { _ in }
    }

    /// Create/open directories under the selected root without following links inside it.
    private static func withDirectory<T>(_ folder: URL, in root: URL, body: (Int32) throws -> T) throws -> T {
        let components = try relativeComponents(folder, in: root)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open(root.path, flags)
        guard parent >= 0 else { throw ioError() }
        defer { close(parent) }
        try requireLocal(parent)
        for name in components {
            guard mkdirat(parent, name, 0o755) == 0 || errno == EEXIST else { throw ioError() }
            let next = openat(parent, name, flags)
            guard next >= 0 else { throw ioError() }
            close(parent)
            parent = next
            try requireLocal(parent)
        }
        return try body(parent)
    }

    func withFiledDirectory(_ operation: (Int32) throws -> Void) throws {
        let filer = try Self.filer(root: root, instance: rootInstanceID)
        try filer.withDestinationDirectory(at: occurrence, matching: destination, operation)
    }

    /// File a secondary export after the authoritative pair verifies. The working export is available
    /// until the enclosing Finish commits its ledger. An export is an image or a table CSV (W49.proc-table-csv-verify).
    func fileExport(_ source: URL, to export: URL, acceptMatchingCSV: Bool = false) throws {
        try fileExport(source, to: export, acceptMatchingExisting: acceptMatchingCSV && export.pathExtension.lowercased() == "csv")
    }

    func fileExport(_ source: URL, to export: URL, acceptMatchingExisting: Bool) throws {
        let pdfParent = Array(relativePath.split(separator: "/").dropLast().map(String.init))
        let exportParent = try Self.relativeComponents(export.deletingLastPathComponent(), in: root)
        let kind = export.pathExtension.lowercased()
        guard exportParent == pdfParent, ImageEncoding.acceptedImageExtensions.contains(kind) || kind == "csv" else {
            throw ItemFacts.Unavailable.invalid(.root)
        }
        let filer = try Self.filer(root: root, instance: rootInstanceID)
        try filer.withDestinationDirectory(at: occurrence, matching: destination) { parent in
            try Self.copyExport(source, to: export.lastPathComponent, in: parent,
                                acceptMatchingExisting: acceptMatchingExisting)
        }
    }

    /// An exported image leaves its working copy's Finder tags behind like the PDF it belongs to.
    private static func copyExport(_ source: URL, to name: String, in parent: Int32,
                                   acceptMatchingExisting: Bool) throws {
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw ioError() }
        defer { close(input) }
        var sourceInfo = stat()
        guard fstat(input, &sourceInfo) == 0, sourceInfo.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        let pending = ".archivesuite-export-" + UUID().uuidString.lowercased()
        let output = openat(parent, pending, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw ioError() }
        defer {
            var held = stat(), named = stat()
            if fstat(output, &held) == 0, fstatat(parent, pending, &named, AT_SYMLINK_NOFOLLOW) == 0,
               held.st_dev == named.st_dev, held.st_ino == named.st_ino {
                _ = unlinkat(parent, pending, 0)
            }
            close(output)
        }
        guard CataloguePairFiler.copyFile(input, to: output) == 0 else {
            throw ioError()
        }

        var after = stat(), made = stat(), named = stat()
        guard try sameContents(input, output),
              fstat(input, &after) == 0, fstat(output, &made) == 0, made.st_size == after.st_size,
              after.st_size == sourceInfo.st_size, after.st_ctimespec.tv_sec == sourceInfo.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == sourceInfo.st_ctimespec.tv_nsec,
              fstatat(parent, pending, &named, AT_SYMLINK_NOFOLLOW) == 0,
              made.st_dev == named.st_dev, made.st_ino == named.st_ino else { throw CocoaError(.fileWriteUnknown) }
        guard fcntl(output, F_FULLFSYNC) == 0 else { throw ioError() }
        if renameatx_np(parent, pending, parent, name, UInt32(RENAME_EXCL)) != 0 {
            let error = ioError()
            // A frozen run can resume after the export was published but before its journal was retired.
            // An identical regular file satisfies the export without modifying that destination.
            guard error.code == .EEXIST, acceptMatchingExisting,
                  try matchesExistingExport(name, in: parent, against: output, size: made.st_size) else { throw error }
            guard fsync(parent) == 0 else { throw ioError() }
            return
        }
        guard fsync(parent) == 0,
              fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              made.st_dev == named.st_dev, made.st_ino == named.st_ino else { throw ioError() }
    }

    private static func matchesExistingExport(_ name: String, in parent: Int32,
                                              against output: Int32, size: off_t) throws -> Bool {
        let existing = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard existing >= 0 else { return false }
        defer { close(existing) }
        var before = stat(), named = stat()
        guard fstat(existing, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size == size,
              try sameContents(output, existing),
              fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        return before.st_dev == named.st_dev && before.st_ino == named.st_ino
            && before.st_ctimespec.tv_sec == named.st_ctimespec.tv_sec
            && before.st_ctimespec.tv_nsec == named.st_ctimespec.tv_nsec
    }

    private static func sameContents(_ left: Int32, _ right: Int32) throws -> Bool {
        let original = FileHandle(fileDescriptor: left, closeOnDealloc: false)
        let copy = FileHandle(fileDescriptor: right, closeOnDealloc: false)
        try original.seek(toOffset: 0)
        try copy.seek(toOffset: 0)
        while let bytes = try original.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            guard try copy.read(upToCount: bytes.count) == bytes else { return false }
        }
        return try copy.read(upToCount: 1)?.isEmpty ?? true
    }

    private static func ioError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func requireLocal(_ directory: Int32) throws {
        var volume = statfs()
        guard fstatfs(directory, &volume) == 0 else { throw ioError() }
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw CatalogueWriter.Failure.unsupportedVolume }
    }
}
