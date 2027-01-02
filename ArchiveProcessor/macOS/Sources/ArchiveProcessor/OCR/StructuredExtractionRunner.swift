import CoreGraphics
import Foundation
import ImageIO
import os
import ProcessorCore
import UniformTypeIdentifiers

/// Runs supplemental local layout and table extraction under `LocalModelSupervisor`. The
/// extracted structure is validated for preview and export while the primary transcript is retained.
enum StructuredExtractionRunner {
    // The shipped Paddle wire format is covered by a fixture. Offer the route after a real-model
    // table benchmark using the OTSL token stream.
    static let selectableRoutes = StructuredExtractionRoute.allCases.filter { $0 != .paddleStructured }

    static func selectableRoute(_ route: StructuredExtractionRoute) -> StructuredExtractionRoute {
        selectableRoutes.contains(route) ? route : .wholePageOnly
    }

    static func preferredRoute(in defaults: UserDefaults = .standard) -> StructuredExtractionRoute {
        let route = defaults.string(forKey: DefaultsKeys.structuredExtractionRoute)
            .flatMap(StructuredExtractionRoute.init(rawValue:)) ?? .wholePageOnly
        return selectableRoute(route)
    }

    private struct IndraProbePayload: Decodable {
        struct Region: Decodable {
            let id: Int
            let label: String
            let box: [Double]
            let reading_order_index: Int
            let text: String
        }
        struct Cell: Decodable {
            let row: Int
            let column: Int
            let row_span: Int
            let col_span: Int
            let is_header: Bool
            let text: String
        }
        struct Table: Decodable {
            let id: Int
            let row_count: Int
            let column_count: Int
            let cells: [Cell]
        }
        let regions: [Region]
        let tables: [Table]
        let plain_text: String
    }

    static func managedModel(for route: StructuredExtractionRoute) -> ManagedOCRModel? {
        switch route {
        case .wholePageOnly: return nil
        case .indraStructuredCPU: return .indraFull12
        case .graniteDoclingV2: return .graniteDoclingV2
        case .paddleStructured: return .paddleOCR_VL18
        case .miniCPMStructured: return .miniCPMOCR
        }
    }

    static func prompt(for route: StructuredExtractionRoute) -> String {
        switch route {
        case .wholePageOnly, .indraStructuredCPU: return ""
        case .graniteDoclingV2: return "<doclang>"
        case .paddleStructured: return "Table Recognition:"
        case .miniCPMStructured: return "Convert this page to markdown."
        }
    }

    /// Executes the selected opt-in structured route on `imageData` (JPEG/PNG) with strict validation and
    /// automatic fallback to `wholePageText`.
    static func extract(
        route: StructuredExtractionRoute,
        imageData: Data,
        wholePageText: String,
        supervisor: LocalModelSupervisor? = nil,
        timeout: TimeInterval = 180,
        proceed: @escaping @Sendable () -> Bool = { true }
    ) async -> StructuredPageExtraction? {
        guard !Task.isCancelled, proceed() else { return nil }
        let activeSupervisor: LocalModelSupervisor
        if let supervisor {
            activeSupervisor = supervisor
        } else {
            activeSupervisor = await LocalModelSupervisor.serving
        }
        let trimmedWhole = wholePageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard route != .wholePageOnly, let managed = managedModel(for: route) else {
            return StructuredPageExtraction(
                route: .wholePageOnly,
                sourceModelID: "whole-page",
                regions: [],
                tables: [],
                orderedPlainText: trimmedWhole,
                wholePageFallbackText: trimmedWhole,
                coverageRatio: 1.0,
                readingOrderConfidence: 1.0,
                fallbackTriggered: false
            )
        }

        let model = managed.model
        guard ManagedOCRModel.offered().contains(managed) else {
            return fallback(
                route: route,
                modelID: managed.rawValue,
                wholePageText: trimmedWhole,
                reason: "model_not_supported",
                cue: "\(managed.pick.name) is unavailable on this Mac; kept whole-page OCR text."
            )
        }
        let isInstalled = await activeSupervisor.isInstalled(model)
        guard !Task.isCancelled, proceed() else { return nil }
        guard isInstalled else {
            return fallback(
                route: route,
                modelID: managed.rawValue,
                wholePageText: trimmedWhole,
                reason: "model_not_installed",
                cue: "\(managed.pick.name) is not installed; kept whole-page OCR text."
            )
        }

        do {
            let rawExtraction: StructuredPageExtraction
            if route == .indraStructuredCPU {
                let data = try await activeSupervisor.probeLayoutTable(model, image: imageData, timeout: min(timeout, 60), proceed: proceed)
                rawExtraction = try decodeIndraProbe(data, route: route, modelID: managed.rawValue)
            } else {
                let reply = try await PageReaders.readManagedStructure(
                    imageData, model: managed, prompt: prompt(for: route), timeout: timeout,
                    supervisor: activeSupervisor, proceed: proceed
                )
                let tables = StructuredTableParser.parseTables(from: reply, provenance: managed.rawValue)
                rawExtraction = StructuredPageExtraction(
                    route: route,
                    sourceModelID: managed.rawValue,
                    regions: [],
                    tables: tables,
                    orderedPlainText: StructuredTableParser.orderedPlainText(from: reply),
                    wholePageFallbackText: trimmedWhole
                )
            }

            guard !Task.isCancelled, proceed() else { return nil }
            return StructuredExtractionValidator.resolveWithFallback(
                extraction: rawExtraction,
                wholePageText: trimmedWhole
            )
        } catch {
            guard !Task.isCancelled, proceed(), !(error is CancellationError),
                  (error as? LocalModelSupervisor.Failure) != .stopped else { return nil }
            return fallback(
                route: route,
                modelID: managed.rawValue,
                wholePageText: trimmedWhole,
                reason: "worker_error",
                cue: "Structured extraction via \(managed.pick.name) failed; kept whole-page OCR text."
            )
        }
    }

    static func decodeIndraProbe(
        _ data: Data,
        route: StructuredExtractionRoute = .indraStructuredCPU,
        modelID: String = ManagedOCRModel.indraFull12.rawValue
    ) throws -> StructuredPageExtraction {
        let payload = try JSONDecoder().decode(IndraProbePayload.self, from: data)
        let regions: [StructuredRegion] = payload.regions.map { r in
            let rect: CGRect
            if r.box.count == 4 {
                rect = CGRect(x: r.box[0], y: r.box[1], width: r.box[2], height: r.box[3])
            } else {
                rect = CGRect(x: 0, y: 0, width: 1, height: 1)
            }
            return StructuredRegion(
                id: r.id,
                kind: StructuredRegionKind.fromVendorLabel(r.label),
                box: rect,
                readingOrderIndex: r.reading_order_index,
                confidence: 1.0,
                text: r.text,
                provenance: modelID
            )
        }
        let tables: [StructuredTable] = payload.tables.map { t in
            StructuredTable(
                id: t.id,
                rowCount: t.row_count,
                columnCount: t.column_count,
                cells: t.cells.map { c in
                    StructuredTableCell(
                        row: c.row,
                        column: c.column,
                        rowSpan: c.row_span,
                        colSpan: c.col_span,
                        isHeader: c.is_header,
                        text: c.text
                    )
                },
                provenance: modelID
            )
        }
        return StructuredPageExtraction(
            route: route,
            sourceModelID: modelID,
            regions: regions,
            tables: tables,
            orderedPlainText: payload.plain_text
        )
    }

    private static func fallback(
        route: StructuredExtractionRoute,
        modelID: String,
        wholePageText: String,
        reason: String,
        cue: String
    ) -> StructuredPageExtraction {
        StructuredPageExtraction(
            route: route,
            sourceModelID: modelID,
            regions: [],
            tables: [],
            orderedPlainText: wholePageText,
            wholePageFallbackText: wholePageText,
            coverageRatio: 0,
            readingOrderConfidence: 0,
            fallbackTriggered: true,
            fallbackReason: reason,
            reviewCue: cue
        )
    }
}

/// Thread-safe bounded in-memory cache of validated structured layout/table extractions keyed by page URL.
final class StructuredExtractionCache: @unchecked Sendable {
    static let shared = StructuredExtractionCache()
    private let lock = OSAllocatedUnfairLock<[String: StructuredPageExtraction]>(initialState: [:])
    private let maxEntries = 512

    func store(_ extraction: StructuredPageExtraction, for url: URL) {
        let key = url.standardizedFileURL.path
        lock.withLock { map in
            if map.count >= maxEntries, map[key] == nil {
                map.removeAll(keepingCapacity: true)
            }
            map[key] = extraction
        }
    }

    func extraction(for url: URL) -> StructuredPageExtraction? {
        let key = url.standardizedFileURL.path
        return lock.withLock { $0[key] }
    }

    func removeAll() {
        lock.withLock { $0.removeAll() }
    }
}

extension StructuredExtractionRunner {
    /// Prepares normalized upright JPEG bytes (longest side <= 2048 px) applying EXIF and agreed quarter-turn rotation.
    static func prepareJPEGData(from imageURL: URL, rotateClockwiseDegrees: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else { return nil }
        let normalizedDeg = ((rotateClockwiseDegrees % 360) + 360) % 360
        if normalizedDeg != 0, let turned = rotatedCGImage(image, clockwiseDegrees: normalizedDeg) {
            image = turned
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    private static func rotatedCGImage(_ image: CGImage, clockwiseDegrees: Int) -> CGImage? {
        let quarters = ((clockwiseDegrees / 90) % 4 + 4) % 4
        guard quarters != 0 else { return image }
        let w = image.width
        let h = image.height
        let outW = (quarters % 2 == 1) ? h : w
        let outH = (quarters % 2 == 1) ? w : h
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.translateBy(x: CGFloat(outW) / 2, y: CGFloat(outH) / 2)
        ctx.rotate(by: -CGFloat(quarters) * (.pi / 2))
        ctx.draw(image, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage()
    }
}

extension OCRProcessor {
    /// Runs the opt-in local structured layout/table extraction route (default `.wholePageOnly` = no-op)
    /// using the agreed page orientation, caches validated in-memory structure for preview/export, and
    /// keeps the primary OCR text even when a structured reading passes validation.
    func maybeRunStructuredExtraction(
        _ reading: OCRResult,
        imageURL: URL,
        preparedRotation: Int?,
        cacheURL: URL? = nil,
        route overrideRoute: StructuredExtractionRoute? = nil
    ) async -> OCRResult {
        let route = overrideRoute ?? StructuredExtractionRunner.preferredRoute()
        guard route != .wholePageOnly, !Task.isCancelled,
              reading.classification != .boxLabel, reading.classification != .folderLabel,
              reading.pageReader?.reason != .containerLabel else { return reading }
        guard let wholeText = reading.text, !wholeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return reading
        }
        let agreedRotation = reading.rotationDegrees != 0 ? reading.rotationDegrees : (preparedRotation ?? 0)
        let imageData = await Task.detached(priority: .utility) {
            StructuredExtractionRunner.prepareJPEGData(from: imageURL, rotateClockwiseDegrees: agreedRotation)
        }.value
        guard !Task.isCancelled, let imageData, !imageData.isEmpty else { return reading }

        guard let extraction = await StructuredExtractionRunner.extract(
            route: route,
            imageData: imageData,
            wholePageText: wholeText,
            proceed: { !Task.isCancelled }
        ), !Task.isCancelled else { return reading }
        StructuredExtractionCache.shared.store(extraction, for: cacheURL ?? imageURL)
        return reading.withStructuredExtraction(extraction)
    }

    /// Runs the opt-in local structured extraction pass across all succeeded pages in one `withInstalledStage`
    /// after primary OCR (and any selective cascade) completes, for both fresh and resumed runs (WP-1c).
    func runDeferredStructuredExtraction(
        indices: [Int],
        fileURLs: [URL],
        jobIDs: [OCRJob.ID],
        preparedRotations: [URL: Int],
        model: LLMModel,
        outputDirectory: URL,
        runConfig: SessionProcessingConfig?
    ) async {
        let route = StructuredExtractionRunner.preferredRoute()
        guard route != .wholePageOnly, !indices.isEmpty, !Task.isCancelled else { return }
        let stageModel = StructuredExtractionRunner.managedModel(for: route)?.model
        await LocalModelSupervisor.serving.withInstalledStage(stageModel) {
            for (slot, index) in indices.enumerated() {
                guard !Task.isCancelled, self.jobs.indices.contains(index),
                      self.jobs[index].id == jobIDs[slot],
                      let reading = self.jobs[index].result,
                      reading.structuredExtraction == nil,
                      let wholeText = reading.text,
                      !wholeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let url = fileURLs[index]
                let updated = await self.maybeRunStructuredExtraction(
                    reading,
                    imageURL: url,
                    preparedRotation: preparedRotations[url],
                    route: route
                )
                guard !Task.isCancelled else { break }
                if updated.structuredExtraction != nil {
                    _ = await self.handleOCRResult(
                        updated,
                        index: index,
                        jobID: jobIDs[slot],
                        url: url,
                        model: model,
                        outputDirectory: outputDirectory,
                        runConfig: runConfig
                    )
                }
            }
        }
    }
}
