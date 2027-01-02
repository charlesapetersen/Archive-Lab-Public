#if DEBUG
import ArchiveCore
import CoreGraphics
import CoreImage
import CryptoKit
import Darwin
import Foundation
import ImageIO
import PDFKit
import ProcessorCore
import Vision
import VisionOCRKit

/// Offline command used by the scoped corpus conversion scripts. Runs before SwiftUI or saved app state loads.
enum CorpusConversionTool {
    static func run(_ command: String, input: String) async throws {
        if command == "assemble-stream" {
            assembleStream()
            return
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: input))
        let decoder = JSONDecoder()
        let result: Data
        switch command {
        case "classify":
            result = try JSONEncoder().encode(await classify(decoder.decode([Scan].self, from: data)))
        case "read":
            result = try JSONEncoder().encode(visionLines(decoder.decode(String.self, from: data))
                .map { $0.text }.joined(separator: "\n"))
        case "vision-fallback":
            result = try JSONEncoder().encode(visionFallback(decoder.decode([VisionCandidate].self, from: data)))
        case "assemble":
            result = try JSONEncoder().encode(assemble(decoder.decode(Filing.self, from: data)))
        case "verify":
            result = try JSONEncoder().encode(verify(decoder.decode(Scope.self, from: data)))
        case "containers":
            result = try JSONEncoder().encode(containers(decoder.decode(Containers.self, from: data)))
        default: throw Failure.invalidRequest
        }
        FileHandle.standardOutput.write(result)
    }

    private struct StreamReply: Encodable {
        let ok: Bool
        let operationID: UUID?
        let receipt: Receipt?
        let error: String?
    }

    private struct StreamReady: Encodable {
        let ready: Bool
    }

    private static func assembleStream() {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        if var readyData = try? encoder.encode(StreamReady(ready: true)) {
            readyData.append(0x0A)
            FileHandle.standardOutput.write(readyData)
        }
        while let line = readLine() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            autoreleasepool {
                let data = Data(trimmed.utf8)
                var opID: UUID?
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let rawID = obj["operationID"] as? String {
                    opID = UUID(uuidString: rawID)
                }
                let reply: StreamReply
                do {
                    let filing = try decoder.decode(Filing.self, from: data)
                    opID = filing.operationID
                    let receipt = try assemble(filing)
                    reply = StreamReply(ok: true, operationID: filing.operationID, receipt: receipt, error: nil)
                } catch {
                    reply = StreamReply(ok: false, operationID: opID, receipt: nil, error: "\(error)")
                }
                let encoded: Data
                if let payload = try? encoder.encode(reply) {
                    encoded = payload
                } else {
                    encoded = Data("{\"ok\":false,\"error\":\"failed to encode StreamReply\"}".utf8)
                }
                var out = encoded
                out.append(0x0A)
                FileHandle.standardOutput.write(out)
            }
        }
    }

    private enum Failure: Error { case invalidRequest, workBusy, classification, sourceChanged, invalidPDF, incompleteCatalogue }

    private struct Scan: Decodable, Sendable {
        let image: String
        let tags: [String]
    }

    private struct Call: Encodable, Sendable {
        let kind: String
        let confidence: Double
        let clockwise: Int
        let orientationUncertain: Bool
        let photographed: Bool
    }

    private static func classify(_ scans: [Scan]) async throws -> [Call] {
        guard let model = PageKindModel.bundled else { throw Failure.classification }
        return try await withThrowingTaskGroup(of: (Int, Call).self) { group in
            var next = 0
            var calls = Array<Call?>(repeating: nil, count: scans.count)
            while next < min(4, scans.count) {
                let index = next, scan = scans[index]
                group.addTask { (index, try await classify(scan, model: model)) }
                next += 1
            }
            while let (index, call) = try await group.next() {
                calls[index] = call
                if next < scans.count {
                    let index = next, scan = scans[index]
                    group.addTask { (index, try await classify(scan, model: model)) }
                    next += 1
                }
            }
            return calls.compactMap { $0 }
        }
    }

    private static func classify(_ scan: Scan, model: PageKindModel) async throws -> Call {
        let url = URL(fileURLWithPath: scan.image)
        guard let image = PageKindClassifier.loadImage(url) else { throw Failure.classification }
        let turns: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        let scores = try turns.map { orientation -> Double in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
            return (request.results ?? []).reduce(0) { score, observation in
                guard let candidate = observation.topCandidates(1).first else { return score }
                return score + Double(candidate.confidence) * Double(candidate.string.count)
            }
        }
        let ranked = scores.indices.sorted { scores[$0] > scores[$1] }
        let clearWinner = scores[ranked[0]] >= 20 && scores[ranked[0]] >= 1.5 * scores[ranked[1]]
        let turn = clearWinner ? ranked[0] : 0
        let oriented = CIImage(cgImage: image).oriented(turns[turn])
        guard let upright = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(oriented, from: oriented.extent),
              let kind = await PageKindClassifier.classify(upright, model: model) else {
            return Call(kind: "unknown", confidence: 0, clockwise: turn * 90,
                        orientationUncertain: !clearWinner, photographed: false)
        }
        return Call(kind: kind.kind.rawValue, confidence: kind.confidence, clockwise: turn * 90,
                    orientationUncertain: !clearWinner, photographed: kind.photographed)
    }

    private struct VisionCandidate: Decodable {
        let image: String
        let kindConfidence: Double
    }

    private static func visionFallback(_ candidates: [VisionCandidate]) throws -> [String?] {
        try candidates.map { candidate in
            guard candidate.kindConfidence >= PageKindRouting.minimumConfidence else { return nil }
            let lines = try visionLines(candidate.image)
            guard let confidence = ReadQualityFlag.weightedConfidence(lines),
                  confidence > ReadQualityFlag.flagBelow else { return nil }
            return lines.map { $0.text }.joined(separator: "\n")
        }
    }

    private static func visionLines(_ path: String) throws -> [(text: String, confidence: Float)] {
        guard let image = PageKindClassifier.loadImage(URL(fileURLWithPath: path)) else { throw Failure.invalidRequest }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { ($0.string, $0.confidence) }
        }
    }

    private struct Scope: Decodable {
        let root: String
        let paths: [String]
    }

    private struct Page: Decodable {
        let image: String
        let text: String
        let kind: String
        let model: String
        let cluster: String
        let photographed: Bool
        let rotationDegrees: Int?
        let pdfImageMB: Double?
    }

    private struct Filing: Decodable {
        let root: String
        let work: String
        let relativePath: String
        let source: String
        let sourceSHA256: Data
        let originalJPEG: String?
        let originalJPEGSHA256: Data?
        let operationID: UUID
        let record: Data
        let pages: [Page]
        let reusePreparedPDFSHA256: Data?
    }

    private struct Receipt: Encodable {
        let rootGUID: UUID
        let physicalPages: Int
    }

    private static func safeRoot(_ path: String) throws -> URL {
        let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        try AdoptionInventory.refuseProtected(root)
        return root
    }

    private static func assemble(_ request: Filing) throws -> Receipt {
        let root = try safeRoot(request.root)
        let work = try safeRoot(request.work)
        let sources = [request.source, request.originalJPEG].compactMap { $0 }.map { URL(fileURLWithPath: $0) }
        try AdoptionInventory.refuseProtected(root, protected: [work] + sources)
        try AdoptionInventory.refuseProtected(work, protected: sources)
        let parts = try relativeComponents(request.relativePath)
        let destination = parts.reduce(root) { $0.appendingPathComponent($1) }
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = work.appendingPathComponent(".corpus-work.lock").path
        let lockFD = Darwin.open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { throw Failure.workBusy }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(lockFD)
            throw Failure.workBusy
        }
        defer {
            _ = flock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
        }
        try ProcessorCatalogueFiling.prepareDirectory(destination.deletingLastPathComponent(), in: root)

        let marker = try RootMarker.ensure(at: root, kind: .reader, name: root.lastPathComponent)
        let stagedRecord = work.appendingPathComponent("bound.json")
        let stagedPDF = work.appendingPathComponent("reading.pdf")
        let stagedCheckpoint = work.appendingPathComponent("reading.checkpoint.json")
        let draft = try CatalogueRecord(json: request.record)
        guard request.pages.count * 2 == draft.pages.count,
              let document = draft.documents.first, draft.documents.count == 1 else { throw Failure.invalidRequest }
        let input = try ProcessorPreservationFiling.Intake(url: URL(fileURLWithPath: request.source))
        guard input.source.fingerprint.sha256 == request.sourceSHA256 else { throw Failure.sourceChanged }
        let sourcePages = try draft.pages.enumerated().compactMap { index, page -> ProcessorCatalogueRecord.SourcePage? in
            guard index.isMultiple(of: 2) else { return nil }
            guard let id = page.sourcePageID, draft.pages[index + 1].sourcePageID == id else { throw Failure.invalidRequest }
            return .init(id: id, roles: ["image", "text"])
        }
        let preserved: ProcessorPreservationFiling.Intake
        if let jpeg = request.originalJPEG, sourcePages.count == 1 {
            preserved = try .init(url: URL(fileURLWithPath: jpeg))
            guard preserved.source.fingerprint.sha256 == request.originalJPEGSHA256 else { throw Failure.sourceChanged }
        } else {
            preserved = input
        }
        let preserve = try ProcessorPreservationFiling(fileID: draft.fileID, pages: sourcePages,
            inputs: sourcePages.indices.map { .init(source: preserved, originalPageIndex: $0) }).named(for: destination)
        let identity = CataloguePDFIdentity(fileID: draft.fileID, contentRevision: draft.contentRevision)
        let parentDir = destination.deletingLastPathComponent()
        let opIDStrings = [request.operationID.uuidString, request.operationID.uuidString.lowercased()]
        let hasInFlightFiling = opIDStrings.contains { idStr in
            let prefix = ".archivesuite-pair-\(idStr)"
            return [".journal", ".receipt", ".pdf.pending", ".json.pending"].contains {
                fm.fileExists(atPath: parentDir.appendingPathComponent(prefix + $0).path)
            }
        }
        let expectedDocFingerprint: String? = (request.reusePreparedPDFSHA256 != nil || hasInFlightFiling)
            ? nil : try documentFingerprint(request.pages, identity: identity)
        let bound: Data
        if hasInFlightFiling,
           let existingBound = regularFileData(at: stagedRecord),
           let previous = try? CatalogueRecord(json: existingBound),
           previous.fileID == draft.fileID, previous.contentRevision == draft.contentRevision,
           previous.revision == draft.revision {
            // Preserve the exact companion bytes of an already-started CataloguePairFiler transaction.
            bound = existingBound
        } else if hasInFlightFiling && request.reusePreparedPDFSHA256 == nil {
            throw Failure.invalidRequest
        } else {
            let pdfReady: Bool
            if let expectedPreparedSHA = request.reusePreparedPDFSHA256 {
                guard let pdfBytes = regularFileData(at: stagedPDF),
                      Data(SHA256.hash(data: pdfBytes)) == expectedPreparedSHA,
                      let pdf = CGPDFDocument(stagedPDF as CFURL), pdf.numberOfPages == request.pages.count * 2 else {
                    throw Failure.invalidPDF
                }
                pdfReady = true
            } else {
                pdfReady = expectedDocFingerprint != nil && verifyDocumentCheckpoint(
                    pdfURL: stagedPDF, checkpointURL: stagedCheckpoint,
                    expectedFingerprint: expectedDocFingerprint!, expectedPages: request.pages.count * 2
                )
            }
            if !pdfReady {
                try? fm.removeItem(at: stagedRecord)
                try? fm.removeItem(at: stagedCheckpoint)
                try generate(request.pages, identity: identity, work: work, output: stagedPDF)
                guard let pdfBytes = regularFileData(at: stagedPDF) else { throw Failure.invalidPDF }
                let docFP = try expectedDocFingerprint ?? documentFingerprint(request.pages, identity: identity)
                try writeDocumentCheckpoint(
                    to: stagedCheckpoint, documentFingerprint: docFP, pdfSHA256: sha256Hex(pdfBytes)
                )
            }
            guard var object = try JSONSerialization.jsonObject(with: request.record) as? [String: Any] else {
                throw Failure.invalidRequest
            }
            object["preservationManifestSHA256"] = try preserve.manifest.digest().base64EncodedString()
            bound = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let record = try CatalogueRecord(json: bound)
            try preserve.manifest.validate(against: record)
            try bound.write(to: stagedRecord, options: .atomic)
        }
        let filing = try ProcessorCatalogueFiling(operationID: request.operationID, root: root,
                                                   rootInstanceID: marker.guid, destination: destination)
        _ = try filing.file(preparedPDF: stagedPDF, record: bound, preservation: preserve)
        let counts = try verify(.init(root: root.path, paths: [request.relativePath]))
        guard counts == 1, document.id == draft.pages.first?.documentID else { throw Failure.incompleteCatalogue }
        return Receipt(rootGUID: marker.guid, physicalPages: draft.pages.count)
    }

    private struct CachedNoteLine: Codable {
        let text: String
        let xBits: UInt64
        let yBits: UInt64
        let widthBits: UInt64
        let heightBits: UInt64
    }

    private struct CachedNoteScan: Codable {
        let kind: String
        let lines: [CachedNoteLine]?

        init(_ scan: PDFNoteLinkWriter.Scan?) {
            guard let scan else {
                self.kind = "none"
                self.lines = nil
                return
            }
            switch scan {
            case .skip:
                self.kind = "skip"
                self.lines = nil
            case .cached(let lines):
                self.kind = "cached"
                self.lines = lines.map {
                    CachedNoteLine(text: $0.text, xBits: Double($0.box.origin.x).bitPattern,
                                   yBits: Double($0.box.origin.y).bitPattern,
                                   widthBits: Double($0.box.size.width).bitPattern,
                                   heightBits: Double($0.box.size.height).bitPattern)
                }
            case .sourceImage(let lines):
                self.kind = "sourceImage"
                self.lines = lines.map {
                    CachedNoteLine(text: $0.text, xBits: Double($0.box.origin.x).bitPattern,
                                   yBits: Double($0.box.origin.y).bitPattern,
                                   widthBits: Double($0.box.size.width).bitPattern,
                                   heightBits: Double($0.box.size.height).bitPattern)
                }
            }
        }

        func restored() -> (valid: Bool, scan: PDFNoteLinkWriter.Scan?) {
            switch kind {
            case "none":
                return (lines == nil, nil)
            case "skip":
                return (lines == nil, .skip)
            case "cached":
                guard let lines else { return (false, nil) }
                return (true, .cached(lines.map {
                    PrintedNoteLinks.Line(text: $0.text, box: CGRect(
                        x: Double(bitPattern: $0.xBits), y: Double(bitPattern: $0.yBits),
                        width: Double(bitPattern: $0.widthBits), height: Double(bitPattern: $0.heightBits)))
                }))
            case "sourceImage":
                guard let lines else { return (false, nil) }
                return (true, .sourceImage(lines.map {
                    PrintedNoteLinks.Line(text: $0.text, box: CGRect(
                        x: Double(bitPattern: $0.xBits), y: Double(bitPattern: $0.yBits),
                        width: Double(bitPattern: $0.widthBits), height: Double(bitPattern: $0.heightBits)))
                }))
            default:
                return (false, nil)
            }
        }
    }

    private struct PartFingerprintInput: Encodable {
        let version: Int
        let imageSHA256: String
        let text: String
        let kind: String
        let model: String
        let cluster: String
        let photographed: Bool
        let rotationDegrees: Int
        let pdfImageMBBits: UInt64
    }

    private struct PartCheckpointPayload: Codable {
        let version: Int
        let fingerprint: String
        let partSHA256: String
        let noteScan: CachedNoteScan
    }

    private struct PartCheckpoint: Codable {
        let payload: PartCheckpointPayload
        let payloadSHA256: String
    }

    private struct DocumentFingerprintInput: Encodable {
        let version: Int
        let fileID: String
        let contentRevision: String
        let pageFingerprints: [String]
    }

    private struct DocumentCheckpointPayload: Codable {
        let version: Int
        let documentFingerprint: String
        let pdfSHA256: String
    }

    private struct DocumentCheckpoint: Codable {
        let payload: DocumentCheckpointPayload
        let payloadSHA256: String
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func regularFileData(at url: URL) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    private static func partFingerprint(_ page: Page, imageURL: URL) throws -> String {
        guard let imageBytes = regularFileData(at: imageURL) else {
            throw Failure.invalidRequest
        }
        let input = PartFingerprintInput(
            version: 1,
            imageSHA256: sha256Hex(imageBytes),
            text: page.text,
            kind: page.kind,
            model: page.model,
            cluster: page.cluster,
            photographed: page.photographed,
            rotationDegrees: page.rotationDegrees ?? 0,
            pdfImageMBBits: (page.pdfImageMB ?? 0).bitPattern
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return sha256Hex(try encoder.encode(input))
    }

    private static func documentFingerprint(_ pages: [Page], identity: CataloguePDFIdentity) throws -> String {
        var pageFPs: [String] = []
        pageFPs.reserveCapacity(pages.count)
        for page in pages {
            try autoreleasepool {
                pageFPs.append(try partFingerprint(page, imageURL: URL(fileURLWithPath: page.image)))
            }
        }
        let input = DocumentFingerprintInput(
            version: 1,
            fileID: identity.fileID.uuidString.lowercased(),
            contentRevision: identity.contentRevision.uuidString.lowercased(),
            pageFingerprints: pageFPs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return sha256Hex(try encoder.encode(input))
    }

    private static func writeDocumentCheckpoint(to url: URL, documentFingerprint: String, pdfSHA256: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = DocumentCheckpointPayload(version: 1, documentFingerprint: documentFingerprint, pdfSHA256: pdfSHA256)
        let payloadData = try encoder.encode(payload)
        let cp = DocumentCheckpoint(payload: payload, payloadSHA256: sha256Hex(payloadData))
        try encoder.encode(cp).write(to: url, options: .atomic)
    }

    private static func verifyDocumentCheckpoint(
        pdfURL: URL, checkpointURL: URL, expectedFingerprint: String, expectedPages: Int
    ) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let cpData = regularFileData(at: checkpointURL),
              let cp = try? JSONDecoder().decode(DocumentCheckpoint.self, from: cpData),
              let payloadData = try? encoder.encode(cp.payload),
              sha256Hex(payloadData) == cp.payloadSHA256,
              cp.payload.version == 1,
              cp.payload.documentFingerprint == expectedFingerprint,
              let pdfBytes = regularFileData(at: pdfURL),
              sha256Hex(pdfBytes) == cp.payload.pdfSHA256,
              let pdf = CGPDFDocument(pdfURL as CFURL), pdf.numberOfPages == expectedPages else {
            return false
        }
        return true
    }

    private static func loadVerifiedPartCheckpoint(part: URL, checkpointURL: URL, expectedFingerprint: String) -> (hit: Bool, scan: PDFNoteLinkWriter.Scan?) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let cpData = regularFileData(at: checkpointURL),
              let cp = try? JSONDecoder().decode(PartCheckpoint.self, from: cpData),
              let payloadData = try? encoder.encode(cp.payload),
              sha256Hex(payloadData) == cp.payloadSHA256,
              cp.payload.version == 1,
              cp.payload.fingerprint == expectedFingerprint,
              let partData = regularFileData(at: part),
              sha256Hex(partData) == cp.payload.partSHA256,
              let pdf = CGPDFDocument(part as CFURL), pdf.numberOfPages == 2 else {
            return (false, nil)
        }
        let restored = cp.payload.noteScan.restored()
        guard restored.valid else {
            return (false, nil)
        }
        return (true, restored.scan)
    }

    private static func generate(_ pages: [Page], identity: CataloguePDFIdentity, work: URL, output: URL) throws {
        let generator = PDFGenerator()
        let model = LLMModel.appleVisionModels[0] // Actual OCR provenance is carried by ImportedReading below.
        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var parts: [URL] = []
        var scans: [URL: PDFNoteLinkWriter.Scan] = [:]
        for (index, page) in pages.enumerated() {
            try autoreleasepool {
                let isMultiPage = pages.count > 1
                let part = isMultiPage ? work.appendingPathComponent("part-\(index).pdf") : output
                let imageURL = URL(fileURLWithPath: page.image)
                if isMultiPage {
                    let checkpointURL = work.appendingPathComponent("part-\(index).checkpoint.json")
                    let fingerprint = try partFingerprint(page, imageURL: imageURL)
                    let cached = loadVerifiedPartCheckpoint(part: part, checkpointURL: checkpointURL, expectedFingerprint: fingerprint)
                    if cached.hit {
                        scans[part] = cached.scan
                        parts.append(part)
                        return
                    }
                    try? fm.removeItem(at: checkpointURL)
                    let reading = ImportedReading(source: page.cluster, model: page.model, preset: nil,
                                                  precision: nil, job: nil, kind: page.kind)
                    let result = OCRResult(text: page.text, classification: nil, rotationDegrees: page.rotationDegrees ?? 0,
                                           errorMessage: nil, errorCode: nil, imported: reading)
                    let written = try generator.generateOutput(imageURL: imageURL, result: result,
                        model: model, outputURL: part, pdfImageMB: page.pdfImageMB ?? 0,
                        pageKind: PageKindName(rawValue: page.kind)?.headerKind,
                        textLayer: .init(placeHandOnImage: true, straighten: false), photographed: page.photographed,
                        catalogueIdentity: nil, deferNoteLinks: true)
                    guard written.imagePage == .embedded,
                          let partBytes = regularFileData(at: part),
                          let partPDF = CGPDFDocument(part as CFURL), partPDF.numberOfPages == 2 else {
                        throw Failure.invalidPDF
                    }
                    let payload = PartCheckpointPayload(
                        version: 1,
                        fingerprint: fingerprint,
                        partSHA256: sha256Hex(partBytes),
                        noteScan: CachedNoteScan(written.noteScan)
                    )
                    let payloadData = try encoder.encode(payload)
                    let cp = PartCheckpoint(payload: payload, payloadSHA256: sha256Hex(payloadData))
                    try encoder.encode(cp).write(to: checkpointURL, options: .atomic)
                    scans[part] = written.noteScan
                    parts.append(part)
                } else {
                    let reading = ImportedReading(source: page.cluster, model: page.model, preset: nil,
                                                  precision: nil, job: nil, kind: page.kind)
                    let result = OCRResult(text: page.text, classification: nil, rotationDegrees: page.rotationDegrees ?? 0,
                                           errorMessage: nil, errorCode: nil, imported: reading)
                    let written = try generator.generateOutput(imageURL: imageURL, result: result,
                        model: model, outputURL: part, pdfImageMB: page.pdfImageMB ?? 0,
                        pageKind: PageKindName(rawValue: page.kind)?.headerKind,
                        textLayer: .init(placeHandOnImage: true, straighten: false), photographed: page.photographed,
                        catalogueIdentity: identity, deferNoteLinks: false)
                    guard written.imagePage == .embedded else { throw Failure.invalidPDF }
                    scans[part] = written.noteScan
                    parts.append(part)
                }
            }
        }
        if parts.count > 1 {
            _ = try generator.mergeDocumentPDFs(sourcePDFs: parts, outputURL: output, catalogueIdentity: identity,
                                                 firstPageScans: scans)
        }
        guard let pdf = CGPDFDocument(output as CFURL), pdf.numberOfPages == pages.count * 2,
              CataloguePDFIdentity.identity(in: pdf) == identity else { throw Failure.invalidPDF }
    }

    private static func relativeComponents(_ path: String) throws -> [String] {
        let parts = path.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") }) else {
            throw Failure.invalidRequest
        }
        return parts
    }

    private static func verify(_ scope: Scope) throws -> Int {
        let root = try safeRoot(scope.root)
        guard let marker = try RootMarker.read(at: root) else { throw Failure.incompleteCatalogue }
        let reader = try CatalogueReader(grantedRoot: root, rootInstanceID: marker.guid, mode: .adopted,
                                         staysOnRootVolume: true, identifyPDF: CataloguePDFIdentity.identify)
        let snapshot = reader.snapshot(.init(relativePDFPaths: scope.paths, isComplete: false))
        let count = snapshot.rememberablePairs.count
        guard Set(scope.paths).count == count else { throw Failure.incompleteCatalogue }
        return count
    }

    private struct Containers: Decodable {
        struct Label: Decodable {
            let relativePath: String
            let kind: String
            let text: String?
            let reader: String?
        }
        let root: String
        let labels: [Label]
    }

    private static func containers(_ request: Containers) throws -> Int {
        let root = try safeRoot(request.root)
        var grouped: [URL: [ContainerMarker]] = [:]
        for label in request.labels {
            let parts = try relativeComponents(label.relativePath)
            let folder = parts.dropLast().reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
            guard folder.resolvingSymlinksInPath().standardizedFileURL.path == folder.path,
                  let name = parts.last, let type = ItemType(rawValue: label.kind.capitalized),
                  type == .box || type == .folder else { throw Failure.invalidRequest }
            let field: ContainerField = type == .box ? .boxTitle : .folderTitle
            let fields = label.text.map { ContainerFieldSet([field: ContainerValue($0, source: .label, reader: label.reader)]) }
            grouped[folder, default: []].append(.init(fileName: name, type: type, read: fields ?? .init(), text: label.text))
        }
        for (folder, markers) in grouped {
            if case .leftAlone = try ContainerInference.recordMarkers(markers, in: folder) {
                throw Failure.incompleteCatalogue
            }
        }
        return grouped.count
    }
}
#endif
