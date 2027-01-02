// ArchiveLinkWriter.swift — builds multi-representation pasteboard items for Copy Archive Link(s).
// Representation 1: plain-text newline-joined archivereader:// URLs.
// Representation 2: custom UTI JSON (ArchiveLinkPayload) with display labels + optional base64 thumbs.

import AppKit
import ArchiveCore

enum ArchiveLinkWriter {
    /// Maximum number of entries that receive inline base64 page thumbnails (matching Notes' 100-entry paste cap).
    static let maxThumbnailEntries = 100
    /// Above this selection size, even the text-first pasteboard payload is built off `@MainActor`.
    static let maxSyncPayloadEntries = 1_000

    /// Build an `NSPasteboardItem` carrying both plain-text URLs and the rich JSON payload.
    /// `files` are the selected archive files; `rootPath` is the granted root spelled the way
    /// discovery reports paths under it (`RootFolderStore.discoveredPathPrefix`) — NOT the root URL's
    /// own `path`, which under an aliased or symlinked root matches nothing the walk produced, so
    /// every link degraded to a bare `lastPathComponent` (`W26.symroot-fu1`); `marker` provides the
    /// stable root GUID for durable links.
    /// Thumbnail rendering is async (via the PDFThumbnailer actor), capped at `maxThumbnailEntries`,
    /// and cooperatively checks `Task.isCancelled`.
    static func pasteboardItem(
        for files: [ArchiveFile],
        rootPath: String,
        marker: RootMarker,
        thumbnailer: PDFThumbnailer?,
        mainRootPath: String? = nil,
        jpegPartnerIndex: JPEGPartnerIndex? = nil,
        maxThumbnails: Int = ArchiveLinkWriter.maxThumbnailEntries
    ) async -> NSPasteboardItem {
        let rootGUID = marker.guid
        let rootWithSlash = rootPath + "/"

        var entries: [ArchiveLinkPayload.Entry] = []
        entries.reserveCapacity(files.count)
        var plainURLs: [String] = []
        plainURLs.reserveCapacity(files.count)

        for (index, file) in files.enumerated() {
            if Task.isCancelled { break }
            let filePath = file.path
            // Root-relative path: strip "root/" prefix, keep forward slashes.
            let relativePath: String
            if filePath.hasPrefix(rootWithSlash) {
                relativePath = String(filePath.dropFirst(rootWithSlash.count))
            } else {
                relativePath = file.url.lastPathComponent
            }

            let link = DurableLink.readerReveal(
                rootGUID: rootGUID,
                relativePath: relativePath,
                page: nil,
                jpegRelativePath: partnerRelativePath(for: file.url, rootPath: rootPath,
                                                       mainRootPath: mainRootPath,
                                                       index: jpegPartnerIndex)
            )
            let urlString = link.url.absoluteString
            let display = file.url.deletingPathExtension().lastPathComponent

            // A document-level link names no specific page, but its preview can still use page 1.
            // Bounded to `maxThumbnails` entries so Select All never rasterizes tens of thousands of PDFs.
            let thumbnailData: Data?
            if index < maxThumbnails, !file.isDataless, !Task.isCancelled {
                thumbnailData = await thumbnail(
                    with: thumbnailer, fileURL: file.url, page: 1, occurrence: urlString
                )
            } else {
                thumbnailData = nil
            }
            if Task.isCancelled { break }

            plainURLs.append(urlString)
            entries.append(ArchiveLinkPayload.Entry(
                link: urlString,
                display: display,
                page: nil,
                thumbPNGBase64: thumbnailData?.base64EncodedString()
            ))
        }

        return pasteboardItem(entries: entries, plainURLs: plainURLs)
    }

    /// Sendable pre-encoded link payload so large bulk copies encode JSON off `@MainActor`.
    struct PreparedPayload: Sendable {
        let plainText: String
        let jsonData: Data?

        func makePasteboardItem() -> NSPasteboardItem {
            let item = NSPasteboardItem()
            item.setString(plainText, forType: .string)
            if let jsonData {
                item.setData(jsonData, forType: NSPasteboard.PasteboardType(ArchiveLinkUTI.type))
            }
            return item
        }
    }

    static func preparedPayloadWithoutThumbnails(
        for files: [ArchiveFile], rootPath: String, marker: RootMarker,
        mainRootPath: String? = nil, jpegPartnerIndex: JPEGPartnerIndex? = nil
    ) -> PreparedPayload {
        let rootWithSlash = rootPath + "/"
        var entries: [ArchiveLinkPayload.Entry] = []
        entries.reserveCapacity(files.count)
        var plainURLs: [String] = []
        plainURLs.reserveCapacity(files.count)
        for file in files {
            if Task.isCancelled { break }
            let filePath = file.path
            let relativePath = filePath.hasPrefix(rootWithSlash)
                ? String(filePath.dropFirst(rootWithSlash.count))
                : file.url.lastPathComponent
            let link = DurableLink.readerReveal(
                rootGUID: marker.guid, relativePath: relativePath, page: nil,
                jpegRelativePath: partnerRelativePath(for: file.url, rootPath: rootPath,
                                                       mainRootPath: mainRootPath,
                                                       index: jpegPartnerIndex)
            )
            let urlString = link.url.absoluteString
            plainURLs.append(urlString)
            entries.append(ArchiveLinkPayload.Entry(
                link: urlString, display: file.url.deletingPathExtension().lastPathComponent, page: nil
            ))
        }
        let jsonData = Task.isCancelled ? nil : (try? JSONEncoder().encode(ArchiveLinkPayload(entries: entries)))
        return PreparedPayload(plainText: plainURLs.joined(separator: "\n"), jsonData: jsonData)
    }

    /// Immediate text-first representation for a copy command while optional thumbnail rendering runs.
    /// It has the same durable links and rich UTI as the final item, just no preview bytes yet.
    static func pasteboardItemWithoutThumbnails(
        for files: [ArchiveFile], rootPath: String, marker: RootMarker,
        mainRootPath: String? = nil, jpegPartnerIndex: JPEGPartnerIndex? = nil
    ) -> NSPasteboardItem {
        preparedPayloadWithoutThumbnails(for: files, rootPath: rootPath, marker: marker,
                                         mainRootPath: mainRootPath, jpegPartnerIndex: jpegPartnerIndex)
            .makePasteboardItem()
    }

    /// Build a pasteboard item for a single page-level link from the document viewer.
    /// Includes a base64 thumbnail if the thumbnailer is available.
    static func pageLink(
        fileURL: URL,
        page: Int,
        rootPath: String,
        marker: RootMarker,
        thumbnailer: PDFThumbnailer?,
        mainRootPath: String? = nil,
        jpegPartnerIndex: JPEGPartnerIndex? = nil
    ) async -> NSPasteboardItem {
        let base = pagePayload(fileURL: fileURL, page: page, rootPath: rootPath, marker: marker,
                               mainRootPath: mainRootPath, jpegPartnerIndex: jpegPartnerIndex)

        let preview = await thumbnail(with: thumbnailer, fileURL: fileURL, page: page, occurrence: base.urlString)

        let entry = ArchiveLinkPayload.Entry(
            link: base.urlString,
            display: base.display,
            page: page,
            thumbPNGBase64: preview?.base64EncodedString()
        )
        return pasteboardItem(entries: [entry], plainURLs: [base.urlString])
    }

    private static func thumbnail(with thumbnailer: PDFThumbnailer?, fileURL: URL,
                                  page: Int, occurrence: String) async -> Data? {
        guard let thumbnailer, let source = ReaderThumbnailSource.capture(fileURL.path) else { return nil }
        return await thumbnailer.readerPNG(fileURL: fileURL, page: page, occurrence: occurrence, source: source)
    }

    /// Text-first page link used immediately by the command while its optional image renders.
    static func pageLinkWithoutThumbnail(
        fileURL: URL, page: Int, rootPath: String, marker: RootMarker,
        mainRootPath: String? = nil, jpegPartnerIndex: JPEGPartnerIndex? = nil
    ) -> NSPasteboardItem {
        let base = pagePayload(fileURL: fileURL, page: page, rootPath: rootPath, marker: marker,
                               mainRootPath: mainRootPath, jpegPartnerIndex: jpegPartnerIndex)
        let entry = ArchiveLinkPayload.Entry(link: base.urlString, display: base.display, page: page)
        return pasteboardItem(entries: [entry], plainURLs: [base.urlString])
    }

    private static func pagePayload(
        fileURL: URL, page: Int, rootPath: String, marker: RootMarker,
        mainRootPath: String?, jpegPartnerIndex: JPEGPartnerIndex?
    ) -> (urlString: String, display: String) {
        let relativePath = fileURL.path.hasPrefix(rootPath + "/")
            ? String(fileURL.path.dropFirst(rootPath.count + 1))
            : fileURL.lastPathComponent
        let link = DurableLink.readerReveal(
            rootGUID: marker.guid, relativePath: relativePath, page: page,
            jpegRelativePath: partnerRelativePath(for: fileURL, rootPath: rootPath,
                                                   mainRootPath: mainRootPath,
                                                   index: jpegPartnerIndex)
        )
        return (link.url.absoluteString, "\(fileURL.deletingPathExtension().lastPathComponent) \u{2014} p.\(page)")
    }

    /// Read-only link creation for export and Notes. A row from another root cannot acquire this root's GUID.
    static func durableLink(for file: URL, page: Int? = nil, target: ArchiveLinkTarget,
                            jpegPartnerIndex: JPEGPartnerIndex? = nil) -> DurableLink? {
        guard let marker = target.marker,
              let relative = ReaderCatalogueScan.relativePath(of: file, under: target.rootPath),
              ReaderArchiveLayout.isContained(path: file.path, underRootPath: target.rootPath)
        else { return nil }
        return .readerReveal(rootGUID: marker.guid, relativePath: relative, page: page,
                             jpegRelativePath: partnerRelativePath(for: file, rootPath: target.rootPath,
                                                                   mainRootPath: target.mainRootPath,
                                                                   index: jpegPartnerIndex))
    }

    private static func partnerRelativePath(for pdfURL: URL, rootPath: String,
                                            mainRootPath: String?,
                                            index: JPEGPartnerIndex?) -> String? {
        guard let mainRootPath, let index,
              case let .match(partnerURL) = index.resolve(
                pdfURL: pdfURL, mainRoot: URL(fileURLWithPath: mainRootPath, isDirectory: true)
              ) else { return nil }
        let path = partnerURL.withUnsafeFileSystemRepresentation { raw in raw.map(String.init(cString:)) ?? partnerURL.path }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    static func pasteboardItem(
        entries: [ArchiveLinkPayload.Entry], plainURLs: [String]
    ) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(plainURLs.joined(separator: "\n"), forType: .string)
        if let jsonData = try? JSONEncoder().encode(ArchiveLinkPayload(entries: entries)) {
            item.setData(jsonData, forType: NSPasteboard.PasteboardType(ArchiveLinkUTI.type))
        }
        return item
    }
}

/// The production renderer shared by Reader's page and batch copy paths. Its cache is app-owned and
/// disposable: it is never derived from, or written into, the archive root.
enum ArchiveLinkThumbnailer {
    static let shared = PDFThumbnailer(cacheDirectory: cacheDirectory)

    private static let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("ArchiveReader", isDirectory: true)
            .appendingPathComponent("Thumbnails", isDirectory: true)
    }()
}
