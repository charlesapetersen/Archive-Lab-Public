import ArchiveCore
import Darwin
import Foundation

// MARK: - Improve OCR: receiving a hand-off (W44.reocr-processor)

/// Receives an `archiveprocessor://improve-ocr` request (`SPEC/improve-ocr.md` §1–2). A request only opens
/// the review dialog: nothing here reads a corpus file, spends money, changes a flag or writes a PDF.
///
/// A manifest is resolved by its UUID under `<shared support>/Requests/`, never by a path from the URL. The folder
/// must be a real directory owned by this user with no group or other access; the manifest a regular file, not a
/// link, owned by this user, mode 0600 or tighter, at most 1 MiB. Each request ID opens the dialog once: the ID is
/// recorded as one file created exclusively under the Processor's own `Consumed/`, so a repeat (a replayed URL, a
/// second click) focuses what is open instead of starting again, and no shared JSON is read, changed and rewritten.
struct ImproveOCRRequestStore {
    /// The connected shared support folder (`~/Library/Application Support/ArchiveSuite/ImproveOCR` by default).
    let sharedSupport: URL
    /// The Processor's own state folder for the feature, where consumed request IDs are recorded.
    let privateState: URL
    let expectedStoreID: UUID

    struct Entry: Equatable, Sendable {
        let relativePath: String
        let pairIndices: [Int]?
        /// What the sender saw, from a manifest; nil for an inline request. Checked again at open and at commit.
        let expectedFileNumber: UInt64?
        let expectedByteCount: Int64?
        let expectedSHA256: String?
    }

    struct Resolved: Equatable, Sendable {
        let requestID: UUID
        let rootGUID: UUID
        let entries: [Entry]
    }

    enum Outcome: Equatable, Sendable {
        case open(Resolved)
        /// This request was received before: focus its dialog or result, never run it again.
        case alreadyOpened(UUID)
        /// "Select the files again": the request is older than a day, or its manifest is gone.
        case selectAgain(UUID, String)
        case refused(String)
    }

    static let consumedFolder = "Consumed"

    /// `consumes: false` checks without recording the ID, so a request that cannot be shown yet (no archive, a
    /// dialog already up) stays pending; the caller then records it with `markOpened` just before showing it.
    func receive(_ request: ImproveOCRRequest, now: Date = Date(), consumes: Bool = true) -> Outcome {
        let id = request.requestID
        func record() -> Outcome? { consumes ? consume(id) : (isConsumed(id) ? .alreadyOpened(id) : nil) }
        switch request {
        case .inline(_, let root, let paths):
            // A staged manifest under the same ID is a conflicting second form of one request.
            do {
                if try ImproveOCRManifest.hasStaged(id, in: sharedSupport, storeID: expectedStoreID) {
                    return .refused("this request names its files twice, in the link and in a manifest")
                }
            } catch {
                return .refused("the shared Requests folder cannot be verified")
            }
            if let o = record() { return o }
            return .open(Resolved(requestID: id, rootGUID: root, entries: paths.map {
                Entry(relativePath: $0, pairIndices: nil, expectedFileNumber: nil, expectedByteCount: nil, expectedSHA256: nil)
            }))
        case .manifest:
            if isConsumed(id) { return .alreadyOpened(id) }
            let data: Data
            do {
                guard let staged = try ImproveOCRManifest.readStaged(id, in: sharedSupport, storeID: expectedStoreID) else {
                    return .selectAgain(id, "the request's list of files is gone")
                }
                data = staged
            } catch {
                return .refused("the request's list of files cannot be verified")
            }
            let manifest: ImproveOCRManifest
            do {
                manifest = try ImproveOCRManifest.decode(data, expecting: id, now: now)
            } catch ImproveOCRManifest.ValidationError.expired {
                return .selectAgain(id, "the request is more than a day old")
            } catch {
                return .refused("the request's list of files is not valid (\(error))")
            }
            if let o = record() { return o }
            return .open(Resolved(requestID: id, rootGUID: manifest.rootGUID,
                                  entries: manifest.entries.map {
                Entry(relativePath: $0.relativePath, pairIndices: $0.pairIndices.map { Array(Set($0)).sorted() },
                      expectedFileNumber: $0.fileNumber, expectedByteCount: $0.byteCount, expectedSHA256: $0.sha256)
            }))
        }
    }

    // MARK: Consumed IDs

    /// Records a request checked with `receive(consumes: false)` as opened; nil when this call recorded it, else the
    /// outcome to show instead (another link with the same ID got there first).
    func markOpened(_ id: UUID) -> Outcome? { consume(id) }

    private func consumedURL(_ id: UUID) -> URL {
        privateState.appendingPathComponent(Self.consumedFolder, isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased())
    }

    func isConsumed(_ id: UUID) -> Bool {
        var st = stat()
        return lstat(consumedURL(id).path, &st) == 0
    }

    /// Records the ID; nil when this call recorded it, else the outcome to return instead.
    private func consume(_ id: UUID) -> Outcome? {
        let dir = privateState.appendingPathComponent(Self.consumedFolder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return .refused("the Processor cannot record the request (\(error.localizedDescription))")
        }
        let fd = open(consumedURL(id).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd < 0 {
            return errno == EEXIST ? .alreadyOpened(id)
                : .refused("the Processor cannot record the request (\(String(cString: strerror(errno))))")
        }
        fsync(fd)
        close(fd)
        let dfd = open(dir.path, O_RDONLY | O_DIRECTORY)
        if dfd >= 0 { fsync(dfd); close(dfd) }
        return nil
    }
}
