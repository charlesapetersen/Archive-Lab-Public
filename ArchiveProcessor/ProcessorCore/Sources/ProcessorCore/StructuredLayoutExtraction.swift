import CoreGraphics
import Foundation

/// W52.proc-local-layout-tables-specialists — Typed in-memory layout, reading-order, and structured table
/// extraction contracts, strict structural validation, whole-page fallback policy, and sanitized preview
/// rendering (LOCAL_MODEL_INTEGRATION.md §§3–4, Slice C).
///
/// Pure value types with zero file writes, network calls, or AppKit dependencies. Durable PDF output and
/// cross-app contracts are intentionally untouched here.

/// Opt-in structured layout & table extraction route. Defaults to `.wholePageOnly` so standard OCR runs
/// retain existing behavior unless the user explicitly selects a structured route.
public enum StructuredExtractionRoute: String, Codable, CaseIterable, Sendable, Identifiable {
    case wholePageOnly = "whole_page_only"
    case indraStructuredCPU = "indra_structured_cpu"
    case graniteDoclingV2 = "granite_docling_v2"
    case paddleStructured = "paddle_structured"
    case miniCPMStructured = "minicpm_structured"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .wholePageOnly: return "Off (read the whole page)"
        case .indraStructuredCPU: return "Indra 1.2"
        case .graniteDoclingV2: return "Granite Docling V2"
        case .paddleStructured: return "PaddleOCR-VL 1.8"
        case .miniCPMStructured: return "MiniCPM-OCR 1.0"
        }
    }

    public var shortDescription: String {
        switch self {
        case .wholePageOnly:
            return "Read the whole page as text."
        case .indraStructuredCPU:
            return "Find text lines, their reading order, and the rows and columns of tables."
        case .graniteDoclingV2:
            return "Find page sections, their reading order, and tables with cells that span rows or columns."
        case .paddleStructured:
            return "Read text in tables and identify their rows and columns."
        case .miniCPMStructured:
            return "Read the page in sections, including headings and tables."
        }
    }

    /// Backing local model catalog identifier, or `nil` when structured extraction is disabled.
    public var requiredModelID: String? {
        switch self {
        case .wholePageOnly: return nil
        case .indraStructuredCPU: return "datalab-to/indra-ocr"
        case .graniteDoclingV2: return "ibm-granite/granite-docling-v2-2b-mlx"
        case .paddleStructured: return "mlx-community/PaddleOCR-VL-1.8-8bit"
        case .miniCPMStructured: return "nativ-community/MiniCPM-OCR-1.0-bf16"
        }
    }
}

public enum StructuredRegionKind: String, Codable, Equatable, Sendable, CaseIterable {
    case text
    case heading
    case table
    case caption
    case marginalia
    case formula
    case figure
    case header
    case footer
    case unknown

    public static func fromVendorLabel(_ label: String) -> StructuredRegionKind {
        let low = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch low {
        case "text", "paragraph", "body", "list", "list-item", "list_item":
            return .text
        case "title", "heading", "section-header", "section_header", "doc_title", "paragraph_title":
            return .heading
        case "table":
            return .table
        case "caption", "figure_title", "table_title":
            return .caption
        case "marginalia", "margin", "footnote", "aside_text":
            return .marginalia
        case "formula", "equation", "display_formula", "inline_formula":
            return .formula
        case "picture", "figure", "image", "chart":
            return .figure
        case "page-header", "page_header", "header":
            return .header
        case "page-footer", "page_footer", "footer", "number", "page_number":
            return .footer
        default:
            return .unknown
        }
    }
}

public struct StructuredRegion: Equatable, Sendable, Codable, Identifiable {
    public let id: Int
    public let kind: StructuredRegionKind
    /// Normalized top-left coordinates in `[0, 1] x [0, 1]`.
    public let box: CGRect
    public let readingOrderIndex: Int
    public let columnIndex: Int?
    public let confidence: Double
    public let text: String
    public let provenance: String

    public init(
        id: Int,
        kind: StructuredRegionKind,
        box: CGRect,
        readingOrderIndex: Int,
        columnIndex: Int? = nil,
        confidence: Double = 1.0,
        text: String,
        provenance: String
    ) {
        self.id = id
        self.kind = kind
        self.box = box
        self.readingOrderIndex = readingOrderIndex
        self.columnIndex = columnIndex
        self.confidence = confidence
        self.text = text
        self.provenance = provenance
    }
}

public struct StructuredTableCell: Equatable, Sendable, Codable {
    public let row: Int
    public let column: Int
    public let rowSpan: Int
    public let colSpan: Int
    public let isHeader: Bool
    public let text: String
    /// Optional normalized top-left bounding box in `[0, 1] x [0, 1]`.
    public let box: CGRect?
    public let confidence: Double

    public init(
        row: Int,
        column: Int,
        rowSpan: Int = 1,
        colSpan: Int = 1,
        isHeader: Bool = false,
        text: String,
        box: CGRect? = nil,
        confidence: Double = 1.0
    ) {
        self.row = row
        self.column = column
        self.rowSpan = rowSpan
        self.colSpan = colSpan
        self.isHeader = isHeader
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

public struct StructuredTable: Equatable, Sendable, Codable, Identifiable {
    public let id: Int
    public let box: CGRect?
    public let rowCount: Int
    public let columnCount: Int
    public let cells: [StructuredTableCell]
    public let caption: String?
    public let provenance: String

    public init(
        id: Int,
        box: CGRect? = nil,
        rowCount: Int,
        columnCount: Int,
        cells: [StructuredTableCell],
        caption: String? = nil,
        provenance: String
    ) {
        self.id = id
        self.box = box
        self.rowCount = rowCount
        self.columnCount = columnCount
        self.cells = cells
        self.caption = caption
        self.provenance = provenance
    }

    public var spannedCellCount: Int {
        cells.filter { $0.rowSpan > 1 || $0.colSpan > 1 }.count
    }

    public var plainText: String {
        let grouped = Dictionary(grouping: cells, by: \.row)
        return grouped.keys.sorted().compactMap { r -> String? in
            let rowCells = (grouped[r] ?? []).sorted { $0.column < $1.column }
            let joined = rowCells.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " \t ")
            return joined.isEmpty ? nil : joined
        }.joined(separator: "\n")
    }
}

public struct StructuredPageExtraction: Equatable, Sendable, Codable {
    public let route: StructuredExtractionRoute
    public let sourceModelID: String
    public let regions: [StructuredRegion]
    public let tables: [StructuredTable]
    public let orderedPlainText: String
    public let wholePageFallbackText: String?
    public let coverageRatio: Double
    public let readingOrderConfidence: Double
    public let fallbackTriggered: Bool
    public let fallbackReason: String?
    public let reviewCue: String?

    public init(
        route: StructuredExtractionRoute,
        sourceModelID: String,
        regions: [StructuredRegion],
        tables: [StructuredTable],
        orderedPlainText: String,
        wholePageFallbackText: String? = nil,
        coverageRatio: Double = 1.0,
        readingOrderConfidence: Double = 1.0,
        fallbackTriggered: Bool = false,
        fallbackReason: String? = nil,
        reviewCue: String? = nil
    ) {
        self.route = route
        self.sourceModelID = sourceModelID
        self.regions = regions
        self.tables = tables
        self.orderedPlainText = orderedPlainText
        self.wholePageFallbackText = wholePageFallbackText
        self.coverageRatio = coverageRatio
        self.readingOrderConfidence = readingOrderConfidence
        self.fallbackTriggered = fallbackTriggered
        self.fallbackReason = fallbackReason
        self.reviewCue = reviewCue
    }
}

// MARK: - Strict structural validation & whole-page fallback

public enum StructuredExtractionValidator {
    public struct TableValidationResult: Equatable, Sendable {
        public let isValid: Bool
        public let reason: String?
        public let nonEmptyCellCount: Int

        public init(isValid: Bool, reason: String? = nil, nonEmptyCellCount: Int = 0) {
            self.isValid = isValid
            self.reason = reason
            self.nonEmptyCellCount = nonEmptyCellCount
        }
    }

    public struct LayoutValidationResult: Equatable, Sendable {
        public let isValid: Bool
        public let reason: String?
        public let coverageRatio: Double

        public init(isValid: Bool, reason: String? = nil, coverageRatio: Double = 1.0) {
            self.isValid = isValid
            self.reason = reason
            self.coverageRatio = coverageRatio
        }
    }

    public static let maxSpanLimit = 64
    public static let defaultMinCoverageRatio = 0.55
    public static let defaultMinOrderConfidence = 0.40

    private static func isNormalizedFiniteBox(_ rect: CGRect) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else {
            return false
        }
        return rect.minX >= -0.02 && rect.minY >= -0.02 && rect.maxX <= 1.02 && rect.maxY <= 1.02
    }

    public static func validateTable(_ table: StructuredTable) -> TableValidationResult {
        guard table.rowCount >= 2 else {
            return TableValidationResult(isValid: false, reason: "table_fewer_than_two_rows")
        }
        guard table.columnCount >= 2 else {
            return TableValidationResult(isValid: false, reason: "table_fewer_than_two_columns")
        }
        guard !table.cells.isEmpty else {
            return TableValidationResult(isValid: false, reason: "table_no_cells")
        }
        if let box = table.box, !isNormalizedFiniteBox(box) {
            return TableValidationResult(isValid: false, reason: "table_invalid_bounds")
        }

        struct GridCoord: Hashable { let r: Int; let c: Int }
        var occupied = Set<GridCoord>()
        var nonEmpty = 0

        for cell in table.cells {
            guard cell.row >= 0, cell.column >= 0 else {
                return TableValidationResult(isValid: false, reason: "cell_negative_index")
            }
            guard cell.rowSpan >= 1, cell.rowSpan <= maxSpanLimit,
                  cell.colSpan >= 1, cell.colSpan <= maxSpanLimit else {
                return TableValidationResult(isValid: false, reason: "cell_span_out_of_range")
            }
            guard cell.row <= table.rowCount - cell.rowSpan,
                  cell.column <= table.columnCount - cell.colSpan else {
                return TableValidationResult(isValid: false, reason: "cell_exceeds_grid_bounds")
            }
            if let cbox = cell.box, !isNormalizedFiniteBox(cbox) {
                return TableValidationResult(isValid: false, reason: "cell_invalid_bounds")
            }
            for dr in 0..<cell.rowSpan {
                for dc in 0..<cell.colSpan {
                    let pos = GridCoord(r: cell.row + dr, c: cell.column + dc)
                    if !occupied.insert(pos).inserted {
                        return TableValidationResult(isValid: false, reason: "cell_overlapping_span")
                    }
                }
            }
            if !cell.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                nonEmpty += 1
            }
        }

        guard nonEmpty > 0 else {
            return TableValidationResult(isValid: false, reason: "table_all_cells_empty")
        }
        return TableValidationResult(isValid: true, reason: nil, nonEmptyCellCount: nonEmpty)
    }

    public static func validateLayout(
        _ regions: [StructuredRegion],
        referencePlainText: String? = nil,
        minCoverageRatio: Double = defaultMinCoverageRatio
    ) -> LayoutValidationResult {
        guard !regions.isEmpty else {
            return LayoutValidationResult(isValid: false, reason: "no_regions", coverageRatio: 0)
        }
        var seenOrder = Set<Int>()
        for region in regions {
            if !isNormalizedFiniteBox(region.box) {
                return LayoutValidationResult(isValid: false, reason: "region_invalid_bounds", coverageRatio: 0)
            }
            if region.readingOrderIndex < 0 || !seenOrder.insert(region.readingOrderIndex).inserted {
                return LayoutValidationResult(isValid: false, reason: "region_duplicate_or_negative_order", coverageRatio: 0)
            }
        }
        let structuredText = regions
            .sorted { $0.readingOrderIndex < $1.readingOrderIndex }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        guard !structuredText.isEmpty else {
            return LayoutValidationResult(isValid: false, reason: "regions_empty_text", coverageRatio: 0)
        }

        let coverage = textCoverageRatio(candidate: structuredText, reference: referencePlainText)
        if let ref = referencePlainText, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           coverage < minCoverageRatio {
            return LayoutValidationResult(isValid: false, reason: "coverage_below_floor", coverageRatio: coverage)
        }
        return LayoutValidationResult(isValid: true, reason: nil, coverageRatio: coverage)
    }

    /// Computes non-whitespace character coverage ratio bounded to `[0, 1]`.
    public static func textCoverageRatio(candidate: String, reference: String?) -> Double {
        guard let reference else { return 1.0 }
        let refCount = reference.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
        guard refCount > 0 else { return 1.0 }
        let candCount = candidate.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
        return min(1.0, Double(candCount) / Double(refCount))
    }

    /// Lightweight dominant-script classifier for out-of-domain script-switch detection.
    public enum ScriptFamily: String, Equatable, Sendable {
        case latin, arabic, gujarati, devanagari, cjk, cyrillic, hebrew, greek
    }

    public static func dominantScript(of text: String, minLetters: Int = 12, dominanceFloor: Double = 0.60) -> ScriptFamily? {
        var counts: [ScriptFamily: Int] = [:]
        var total = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let fam: ScriptFamily?
            if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v)
                || (0x00C0...0x024F).contains(v) || (0x1E00...0x1EFF).contains(v) {
                fam = .latin
            } else if (0x0600...0x06FF).contains(v) || (0x0750...0x077F).contains(v)
                || (0x08A0...0x08FF).contains(v) || (0xFB50...0xFDFF).contains(v)
                || (0xFE70...0xFEFF).contains(v) {
                fam = .arabic
            } else if (0x0A80...0x0AFF).contains(v) {
                fam = .gujarati
            } else if (0x0900...0x097F).contains(v) {
                fam = .devanagari
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                fam = .cjk
            } else if (0x0400...0x04FF).contains(v) || (0x0500...0x052F).contains(v) {
                fam = .cyrillic
            } else if (0x0590...0x05FF).contains(v) {
                fam = .hebrew
            } else if (0x0370...0x03FF).contains(v) || (0x1F00...0x1FFF).contains(v) {
                fam = .greek
            } else {
                fam = nil
            }
            if let fam {
                counts[fam, default: 0] += 1
                total += 1
            }
        }
        guard total >= minLetters, let best = counts.max(by: { $0.value < $1.value }) else {
            return nil
        }
        return Double(best.value) / Double(total) >= dominanceFloor ? best.key : nil
    }

    /// Detects degenerate VLM repetition loops (e.g., identical token/chunk repeated across most of the reply).
    public static func isLikelyRepetitionLoop(_ text: String) -> Bool {
        let tokens = text.split(whereSeparator: \.isWhitespace).filter {
            !$0.allSatisfy { "|-:=".contains($0) }
        }
        guard tokens.count >= 24 else { return false }
        var counts: [Substring: Int] = [:]
        for tok in tokens {
            counts[tok, default: 0] += 1
        }
        if let maxTok = counts.values.max(), Double(maxTok) / Double(tokens.count) >= 0.45 {
            return true
        }
        let uniqueRatio = Double(counts.count) / Double(tokens.count)
        return uniqueRatio < 0.18
    }

    /// Validates structured output and falls back cleanly to `wholePageText` whenever structure,
    /// bounds, span ownership, reading-order confidence, repetition, script consistency, or text coverage fail.
    public static func resolveWithFallback(
        extraction: StructuredPageExtraction,
        wholePageText: String,
        minCoverageRatio: Double = defaultMinCoverageRatio,
        minOrderConfidence: Double = defaultMinOrderConfidence
    ) -> StructuredPageExtraction {
        let trimmedWhole = wholePageText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Filter tables to strictly valid grids.
        var validTables: [StructuredTable] = []
        var droppedTableReasons: [String] = []
        for table in extraction.tables {
            let check = validateTable(table)
            if check.isValid {
                validTables.append(table)
            } else if let r = check.reason {
                droppedTableReasons.append(r)
            }
        }

        // Check reading-order confidence floor.
        if extraction.readingOrderConfidence < minOrderConfidence {
            return StructuredPageExtraction(
                route: extraction.route,
                sourceModelID: extraction.sourceModelID,
                regions: [],
                tables: [],
                orderedPlainText: trimmedWhole,
                wholePageFallbackText: trimmedWhole,
                coverageRatio: extraction.coverageRatio,
                readingOrderConfidence: extraction.readingOrderConfidence,
                fallbackTriggered: true,
                fallbackReason: "low_reading_order_confidence",
                reviewCue: "Structured reading order confidence was low; kept whole-page OCR text."
            )
        }

        // Check structured text coverage against whole-page text if regions are present, or table text if table-only.
        let orderedCandidate: String
        let effectiveCoverage: Double
        if !extraction.regions.isEmpty {
            let layoutCheck = validateLayout(
                extraction.regions,
                referencePlainText: trimmedWhole.isEmpty ? nil : trimmedWhole,
                minCoverageRatio: minCoverageRatio
            )
            if !layoutCheck.isValid {
                return StructuredPageExtraction(
                    route: extraction.route,
                    sourceModelID: extraction.sourceModelID,
                    regions: [],
                    tables: [],
                    orderedPlainText: trimmedWhole,
                    wholePageFallbackText: trimmedWhole,
                    coverageRatio: layoutCheck.coverageRatio,
                    readingOrderConfidence: extraction.readingOrderConfidence,
                    fallbackTriggered: true,
                    fallbackReason: layoutCheck.reason ?? "layout_validation_failed",
                    reviewCue: "Structured layout failed validation (\(layoutCheck.reason ?? "unknown")); kept whole-page OCR text."
                )
            }
            orderedCandidate = extraction.regions
                .sorted { $0.readingOrderIndex < $1.readingOrderIndex }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            effectiveCoverage = layoutCheck.coverageRatio
        } else if !validTables.isEmpty {
            let tablePlain = validTables.map(\.plainText).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateText = extraction.orderedPlainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? tablePlain
                : extraction.orderedPlainText.trimmingCharacters(in: .whitespacesAndNewlines)
            let coverageText = candidateText.components(separatedBy: .newlines).map { line in
                let cells = StructuredTableParser.splitMarkdownRow(line)
                return cells.count > 1 && line.contains("|")
                    ? cells.filter { !$0.allSatisfy { "-:=".contains($0) } }.joined(separator: " ")
                    : line
            }.joined(separator: "\n")
            effectiveCoverage = textCoverageRatio(candidate: coverageText, reference: trimmedWhole.isEmpty ? nil : trimmedWhole)
            if candidateText.isEmpty || (!trimmedWhole.isEmpty && effectiveCoverage < minCoverageRatio) {
                return StructuredPageExtraction(
                    route: extraction.route,
                    sourceModelID: extraction.sourceModelID,
                    regions: [],
                    tables: [],
                    orderedPlainText: trimmedWhole,
                    wholePageFallbackText: trimmedWhole,
                    coverageRatio: effectiveCoverage,
                    readingOrderConfidence: extraction.readingOrderConfidence,
                    fallbackTriggered: true,
                    fallbackReason: "table_coverage_below_floor",
                    reviewCue: "Structured table output dropped too much page text; kept whole-page OCR text."
                )
            }
            orderedCandidate = candidateText
        } else {
            let reason = droppedTableReasons.first ?? "no_valid_structure"
            return StructuredPageExtraction(
                route: extraction.route,
                sourceModelID: extraction.sourceModelID,
                regions: [],
                tables: [],
                orderedPlainText: trimmedWhole,
                wholePageFallbackText: trimmedWhole,
                coverageRatio: 0,
                readingOrderConfidence: extraction.readingOrderConfidence,
                fallbackTriggered: true,
                fallbackReason: reason,
                reviewCue: "No valid structured layout or table was produced (\(reason)); kept whole-page OCR text."
            )
        }

        // Guard against degenerate repetition loops in structured output.
        if isLikelyRepetitionLoop(orderedCandidate) {
            return StructuredPageExtraction(
                route: extraction.route,
                sourceModelID: extraction.sourceModelID,
                regions: [],
                tables: [],
                orderedPlainText: trimmedWhole,
                wholePageFallbackText: trimmedWhole,
                coverageRatio: effectiveCoverage,
                readingOrderConfidence: extraction.readingOrderConfidence,
                fallbackTriggered: true,
                fallbackReason: "repetition_loop",
                reviewCue: "Structured output hit a repetition loop; kept whole-page OCR text."
            )
        }

        // Guard against out-of-domain script switches relative to the whole-page OCR reference.
        if !trimmedWhole.isEmpty,
           let refScript = dominantScript(of: trimmedWhole),
           let candScript = dominantScript(of: orderedCandidate),
           refScript != candScript {
            return StructuredPageExtraction(
                route: extraction.route,
                sourceModelID: extraction.sourceModelID,
                regions: [],
                tables: [],
                orderedPlainText: trimmedWhole,
                wholePageFallbackText: trimmedWhole,
                coverageRatio: effectiveCoverage,
                readingOrderConfidence: extraction.readingOrderConfidence,
                fallbackTriggered: true,
                fallbackReason: "wrong_script_output",
                reviewCue: "Structured output switched script (\(refScript.rawValue) -> \(candScript.rawValue)); kept whole-page OCR text."
            )
        }

        let cue: String? = droppedTableReasons.isEmpty
            ? extraction.reviewCue
            : "Skipped \(droppedTableReasons.count) invalid table structure(s) (\(droppedTableReasons.joined(separator: ", ")))."

        return StructuredPageExtraction(
            route: extraction.route,
            sourceModelID: extraction.sourceModelID,
            regions: extraction.regions.sorted { $0.readingOrderIndex < $1.readingOrderIndex },
            tables: validTables,
            orderedPlainText: orderedCandidate,
            wholePageFallbackText: trimmedWhole.isEmpty ? nil : trimmedWhole,
            coverageRatio: effectiveCoverage,
            readingOrderConfidence: extraction.readingOrderConfidence,
            fallbackTriggered: false,
            fallbackReason: nil,
            reviewCue: cue
        )
    }
}

// MARK: - HTML & Markdown Table Parser (preserves rowspan/colspan/headers)

public enum StructuredTableParser {
    private struct RawCell {
        let isHeader: Bool
        let rowSpan: Int
        let colSpan: Int
        let text: String
    }

    public static func parseTables(from raw: String, provenance: String) -> [StructuredTable] {
        let htmlTables = parseHTMLTables(from: raw, provenance: provenance)
        if !htmlTables.isEmpty {
            return htmlTables
        }
        let otslTables = parseOTSLTables(from: raw, provenance: provenance)
        if !otslTables.isEmpty {
            return otslTables
        }
        return parseMarkdownTables(from: raw, provenance: provenance)
    }

    /// Parses OTSL table markup (`<fcel>`, `<ecel>`, `<lcel>`, `<ucel>`, `<xcel>`, `<nl>`) emitted by
    /// PaddleOCR-VL-1.8 / Xiaomi-OCR-0 / Docling into typed `StructuredTable` grids preserving `rowSpan`/`colSpan`.
    public static func parseOTSLTables(from raw: String, provenance: String) -> [StructuredTable] {
        guard raw.contains("<fcel>") || raw.contains("<ecel>") else { return [] }
        // A closing wrapper ends the last cell, even when the model omits the opening wrapper.
        let wrappers = raw.matches(of: #/(?i)<\/?\s*(?:otsl|table)\b[^>]*>/#)
        var tables: [StructuredTable] = []
        var start = raw.startIndex
        for wrapper in wrappers {
            if let table = buildOTSLTable(String(raw[start..<wrapper.range.lowerBound]), id: tables.count, provenance: provenance) {
                tables.append(table)
            }
            start = wrapper.range.upperBound
        }
        if let table = buildOTSLTable(String(raw[start...]), id: tables.count, provenance: provenance) {
            tables.append(table)
        }
        return tables
    }

    private static func buildOTSLTable(_ raw: String, id: Int, provenance: String) -> StructuredTable? {
        let tokenPattern = #"<(fcel|ecel|lcel|ucel|xcel|nl)>"#
        guard let regex = try? NSRegularExpression(pattern: tokenPattern) else { return nil }
        let nsRaw = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: nsRaw.length))
        guard !matches.isEmpty else { return nil }

        var gridTokens: [[(kind: String, text: String)]] = []
        var currentRow: [(kind: String, text: String)] = []
        for (i, m) in matches.enumerated() {
            let kind = nsRaw.substring(with: m.range(at: 1))
            let valStart = m.range.location + m.range.length
            let valEnd = (i + 1 < matches.count) ? matches[i + 1].range.location : nsRaw.length
            let text = valEnd > valStart
                ? nsRaw.substring(with: NSRange(location: valStart, length: valEnd - valStart))
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                : ""
            if kind == "nl" {
                if !currentRow.isEmpty {
                    gridTokens.append(currentRow)
                    currentRow = []
                }
            } else {
                currentRow.append((kind: kind, text: text))
            }
        }
        if !currentRow.isEmpty {
            gridTokens.append(currentRow)
        }
        guard gridTokens.count >= 2 else { return nil }
        let maxCol = gridTokens.map(\.count).max() ?? 0
        guard maxCol >= 2 else { return nil }

        var cells: [StructuredTableCell] = []
        for r in 0..<gridTokens.count {
            for c in 0..<gridTokens[r].count {
                let tok = gridTokens[r][c]
                guard tok.kind == "fcel" || tok.kind == "ecel" else { continue }
                var colSpan = 1
                while c + colSpan < gridTokens[r].count && gridTokens[r][c + colSpan].kind == "lcel" {
                    colSpan += 1
                }
                var rowSpan = 1
                while r + rowSpan < gridTokens.count, c < gridTokens[r + rowSpan].count,
                      gridTokens[r + rowSpan][c].kind == "ucel" {
                    rowSpan += 1
                }
                cells.append(
                    StructuredTableCell(
                        row: r,
                        column: c,
                        rowSpan: rowSpan,
                        colSpan: colSpan,
                        isHeader: r == 0,
                        text: tok.kind == "ecel" ? "" : tok.text
                    )
                )
            }
        }
        guard !cells.isEmpty else { return nil }
        return StructuredTable(id: id, rowCount: gridTokens.count, columnCount: maxCol,
                               cells: cells, provenance: provenance)
    }

    public static func parseHTMLTables(from raw: String, provenance: String) -> [StructuredTable] {
        guard raw.range(of: "<table", options: .caseInsensitive) != nil else { return [] }
        let tablePattern = #"(?is)<table\b[^>]*>(.*?)</table>"#
        guard let tableRegex = try? NSRegularExpression(pattern: tablePattern) else { return [] }
        let nsRaw = raw as NSString
        let matches = tableRegex.matches(in: raw, range: NSRange(location: 0, length: nsRaw.length))
        var results: [StructuredTable] = []

        for (tIdx, match) in matches.enumerated() {
            guard match.numberOfRanges >= 2 else { continue }
            let body = nsRaw.substring(with: match.range(at: 1))
            if let parsed = buildTableFromHTMLBody(body, id: tIdx, provenance: provenance) {
                results.append(parsed)
            }
        }
        return results
    }

    private static func buildTableFromHTMLBody(_ body: String, id: Int, provenance: String) -> StructuredTable? {
        guard let rowRegex = try? NSRegularExpression(pattern: #"(?is)<tr\b[^>]*>(.*?)</tr>"#),
              let cellRegex = try? NSRegularExpression(pattern: #"(?is)<(t[dh])\b([^>]*)>(.*?)</t[dh]>"#) else {
            return nil
        }
        let nsBody = body as NSString
        let rowMatches = rowRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
        var rawRows: [[RawCell]] = []

        for rMatch in rowMatches {
            guard rMatch.numberOfRanges >= 2 else { continue }
            let rowStr = nsBody.substring(with: rMatch.range(at: 1))
            let nsRow = rowStr as NSString
            let cMatches = cellRegex.matches(in: rowStr, range: NSRange(location: 0, length: nsRow.length))
            var rowCells: [RawCell] = []
            for cMatch in cMatches {
                guard cMatch.numberOfRanges >= 4 else { continue }
                let tag = nsRow.substring(with: cMatch.range(at: 1)).lowercased()
                let attrs = nsRow.substring(with: cMatch.range(at: 2))
                let inner = nsRow.substring(with: cMatch.range(at: 3))
                let rs = parseSpanAttr("rowspan", in: attrs)
                let cs = parseSpanAttr("colspan", in: attrs)
                let clean = stripHTMLTagsAndUnescape(inner)
                rowCells.append(RawCell(isHeader: tag == "th", rowSpan: rs, colSpan: cs, text: clean))
            }
            rawRows.append(rowCells)
        }

        guard !rawRows.isEmpty else { return nil }
        struct Coord: Hashable { let r: Int; let c: Int }
        var occupied = Set<Coord>()
        var cells: [StructuredTableCell] = []
        let emittedRowCount = rawRows.count
        var maxCol = 0

        for (rIdx, row) in rawRows.enumerated() {
            var cIdx = 0
            for rawCell in row {
                while occupied.contains(Coord(r: rIdx, c: cIdx)) {
                    cIdx += 1
                }
                let rs = rawCell.rowSpan
                let cs = rawCell.colSpan
                if rs >= 1, cs >= 1, rs <= StructuredExtractionValidator.maxSpanLimit, cs <= StructuredExtractionValidator.maxSpanLimit {
                    for dr in 0..<rs {
                        for dc in 0..<cs {
                            occupied.insert(Coord(r: rIdx + dr, c: cIdx + dc))
                        }
                    }
                }
                cells.append(
                    StructuredTableCell(
                        row: rIdx,
                        column: cIdx,
                        rowSpan: rs,
                        colSpan: cs,
                        isHeader: rawCell.isHeader,
                        text: rawCell.text
                    )
                )
                let advance = max(1, min(StructuredExtractionValidator.maxSpanLimit, cs))
                maxCol = max(maxCol, cIdx + advance)
                cIdx += advance
            }
        }

        return StructuredTable(
            id: id,
            rowCount: emittedRowCount,
            columnCount: maxCol,
            cells: cells,
            provenance: provenance
        )
    }

    private static func parseSpanAttr(_ name: String, in attrs: String) -> Int {
        let pattern = "(?i)\\b\(name)\\s*=\\s*(?:\"(-?\\d+)\"|'(-?\\d+)'|(-?\\d+))"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 1 }
        let ns = attrs as NSString
        guard let m = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) else { return 1 }
        for g in 1...3 {
            let r = m.range(at: g)
            if r.location != NSNotFound, let val = Int(ns.substring(with: r)) {
                return val
            }
        }
        return 1
    }

    /// Removes document metadata and keeps the body’s paragraph and table row boundaries.
    public static func orderedPlainText(from raw: String) -> String {
        let contents = raw
            .replacingOccurrences(of: #"(?is)<!--.*?-->"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?is)<(head|style|script)\b[^>]*>.*?</\1\s*>"#,
                                  with: "", options: .regularExpression)
        let lines = contents.replacingOccurrences(
            of: #"(?i)</(?:p|div|tr|li|h[1-6]|section|blockquote|pre)\s*>|<(?:br|hr|nl)\b[^>]*>"#,
            with: "\n", options: .regularExpression
        ).replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return decodeHTMLEntities(lines).components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripHTMLTagsAndUnescape(_ text: String) -> String {
        orderedPlainText(from: text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        let names = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
        return text.replacing(#/&(#(?:[xX][0-9a-fA-F]+|[0-9]+)|[a-zA-Z]+);/#) { entity in
            let body = entity.1
            let value: String?
            if body.hasPrefix("#") {
                let digits = body.dropFirst()
                let hex = digits.first?.lowercased() == "x"
                value = UInt32(hex ? digits.dropFirst() : digits, radix: hex ? 16 : 10)
                    .flatMap(Unicode.Scalar.init).map(String.init)
            } else {
                value = names[String(body)]
            }
            return value ?? String(entity.0)
        }
    }

    static func splitMarkdownRow(_ line: String) -> [String] {
        var content = line.trimmingCharacters(in: .whitespaces)
        if content.hasPrefix("|") { content.removeFirst() }
        var cells: [String] = []
        var cell = ""
        var escaped = false
        var endedOnSeparator = false
        for character in content {
            endedOnSeparator = false
            if escaped {
                if character != "|" && character != "\\" { cell.append("\\") }
                cell.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
                endedOnSeparator = true
            } else {
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        if !endedOnSeparator { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
        return cells
    }

    public static func parseMarkdownTables(from raw: String, provenance: String) -> [StructuredTable] {
        let lines = raw.components(separatedBy: .newlines)
        guard let sepRegex = try? NSRegularExpression(pattern: #"^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?\s*$"#) else {
            return []
        }
        func isSep(_ line: String) -> Bool {
            let ns = line as NSString
            return sepRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) != nil
        }

        var tables: [StructuredTable] = []
        var i = 0
        while i < lines.count {
            if lines[i].contains("|"), i + 1 < lines.count, isSep(lines[i + 1]) {
                let headerCols = splitMarkdownRow(lines[i])
                var allRows: [[(String, Bool)]] = [headerCols.map { ($0, true) }]
                i += 2
                while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    if isSep(lines[i]) { i += 1; continue }
                    allRows.append(splitMarkdownRow(lines[i]).map { ($0, false) })
                    i += 1
                }
                if allRows.count >= 2 {
                    let maxCol = allRows.map(\.count).max() ?? 0
                    var cells: [StructuredTableCell] = []
                    for (rIdx, row) in allRows.enumerated() {
                        for (cIdx, item) in row.enumerated() {
                            cells.append(
                                StructuredTableCell(
                                    row: rIdx,
                                    column: cIdx,
                                    rowSpan: 1,
                                    colSpan: 1,
                                    isHeader: item.1,
                                    text: item.0
                                )
                            )
                        }
                    }
                    tables.append(
                        StructuredTable(
                            id: tables.count,
                            rowCount: allRows.count,
                            columnCount: maxCol,
                            cells: cells,
                            provenance: provenance
                        )
                    )
                }
            } else {
                i += 1
            }
        }
        return tables
    }
}

// MARK: - Sanitized Preview / Export Renderer (zero executable HTML)

public enum StructuredTableRenderer {
    public static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// Renders strictly sanitized HTML (`<table>`, `<thead>`, `<tbody>`, `<tr>`, `<th>`, `<td>` with
    /// `rowspan`/`colspan` only) for preview or export. Never emits scripts, styles, or raw HTML.
    public static func sanitizedHTML(for table: StructuredTable) -> String {
        let grouped = Dictionary(grouping: table.cells, by: \.row)
        let rows = 0..<max(0, table.rowCount)
        let headerCount = rows.prefix { row in
            guard let cells = grouped[row] else { return false }
            return cells.allSatisfy(\.isHeader)
        }.count
        let useHeaderGroup = !table.cells.contains { $0.row < headerCount && $0.rowSpan > headerCount - $0.row }
        var headRows: [String] = []
        var bodyRows: [String] = []

        for r in rows {
            let rowCells = (grouped[r] ?? []).sorted { $0.column < $1.column }
            let cellMarkup = rowCells.map { cell -> String in
                let tag = cell.isHeader ? "th" : "td"
                var attrs = ""
                if cell.rowSpan > 1 { attrs += " rowspan=\"\(cell.rowSpan)\"" }
                if cell.colSpan > 1 { attrs += " colspan=\"\(cell.colSpan)\"" }
                return "<\(tag)\(attrs)>\(escapeHTML(cell.text))</\(tag)>"
            }.joined()
            let tr = "<tr>\(cellMarkup)</tr>"
            if useHeaderGroup && r < headerCount {
                headRows.append(tr)
            } else {
                bodyRows.append(tr)
            }
        }

        var parts = ["<table>"]
        if !headRows.isEmpty {
            parts.append("<thead>\(headRows.joined())</thead>")
        }
        if !bodyRows.isEmpty {
            parts.append("<tbody>\(bodyRows.joined())</tbody>")
        }
        parts.append("</table>")
        return parts.joined()
    }

    /// Renders a sanitized Markdown pipe table (escaping `|` and newlines).
    public static func sanitizedMarkdown(for table: StructuredTable) -> String {
        guard table.rowCount > 0, table.columnCount > 0 else { return "" }
        var grid = Array(repeating: Array(repeating: "", count: table.columnCount), count: table.rowCount)
        for cell in table.cells where cell.row >= 0 && cell.row < table.rowCount && cell.column >= 0 && cell.column < table.columnCount {
            let safe = cell.text
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "|", with: "\\|")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            grid[cell.row][cell.column] = safe
        }
        var lines: [String] = []
        for (idx, row) in grid.enumerated() {
            lines.append("| " + row.joined(separator: " | ") + " |")
            if idx == 0 {
                lines.append("| " + Array(repeating: "---", count: table.columnCount).joined(separator: " | ") + " |")
            }
        }
        return lines.joined(separator: "\n")
    }
}
