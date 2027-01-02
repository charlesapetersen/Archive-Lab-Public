import CoreGraphics
import XCTest
@testable import ProcessorCore

final class StructuredLayoutExtractionTests: XCTestCase {
    func testHTMLBodyTextPreservesParagraphsAndRows() {
        let document = """
        <html><head><title>Scanned document</title><style>table { color: red }</style></head>
        <body><title>عنوان</title><br><p>أ &amp; ب &lt; ج</p><style>hidden</style><script>hidden</script><table>
        <tr><td>One</td><td>&#x32;</td></tr><tr><td>Three</td><td>4</td></tr></table></body></html>
        """
        let text = StructuredTableParser.orderedPlainText(from: document)
        XCTAssertEqual(text.split(separator: "\n"), ["عنوان", "أ & ب < ج", "One 2", "Three 4"])
    }

    func testReviewDelimitedOTSLTablesAndRawSpans() throws {
        let raw = "<otsl><fcel>A<fcel>B<nl><fcel>1<fcel>2</otsl> Note "
            + "<otsl><fcel>C<fcel>D<nl><fcel>3<fcel>4</otsl>"
        let tables = StructuredTableParser.parseOTSLTables(from: raw, provenance: "test")
        XCTAssertEqual(tables.map(\.id), [0, 1])
        XCTAssertEqual(tables.first?.cells.last?.text, "2")
        let wide = "<fcel>A" + String(repeating: "<lcel>", count: 70) + "<nl><fcel>1<fcel>2"
        let oversized = try XCTUnwrap(StructuredTableParser.parseOTSLTables(from: wide, provenance: "test").first)
        XCTAssertEqual(StructuredExtractionValidator.validateTable(oversized).reason, "cell_span_out_of_range")
    }

    func testReviewMarkdownRoundTripAndRepetition() {
        let raw = """
        | Name | Fee | Year |
        | --- | --- | --- |
        | A \\| B | 3 | 1910 |
        | Doe | 7 | 1911 |
        | Lee | 8 | 1912 |
        """
        XCTAssertEqual(StructuredTableParser.parseMarkdownTables(from: raw, provenance: "test").first?.cells[3].text, "A | B")
        XCTAssertFalse(StructuredExtractionValidator.isLikelyRepetitionLoop(raw))
        XCTAssertTrue(StructuredExtractionValidator.isLikelyRepetitionLoop(String(repeating: "echo ", count: 24)))
    }

    func testReviewHTMLRowGroupsAndEmptySpannedRow() throws {
        let html = """
        <table><tr><th rowspan="3">Name</th><th rowspan="2">Year</th></tr>
        <tr></tr><tr><td>1911</td></tr></table>
        """
        let table = try XCTUnwrap(StructuredTableParser.parseHTMLTables(from: html, provenance: "test").first)
        XCTAssertEqual(table.rowCount, 3)
        XCTAssertEqual(table.cells.last?.row, 2)
        let rendered = StructuredTableRenderer.sanitizedHTML(for: table)
        XCTAssertFalse(rendered.contains("<thead>"))
        XCTAssertTrue(rendered.contains("<tr></tr>"))
    }

    func testReviewCSVSpanAndFormulaSafety() {
        let raw = """
        <table><tr><td rowspan="2">1911</td><td>Jan</td><td>50</td></tr>
        <tr><td>Feb</td><td>60</td></tr></table>
        """
        XCTAssertEqual(TableCSVExporter.extract(text: raw)?.rows.last, ["", "Feb", "60"])
        XCTAssertEqual(TableCSVExporter.serializeCSV([["=1+1", "-3", " +text", "\tvalue"]]),
                       "'=1+1,-3,' +text,'\tvalue\n")
    }

    func testParseAndValidateHTMLTableWithRowspanColspan() {
        let html = """
        <table>
          <tr><th rowspan="2">Year</th><th colspan="2">Totals</th></tr>
          <tr><th>Receipts</th><th>Disbursements</th></tr>
          <tr><td>1911</td><td>120</td><td>95</td></tr>
        </table>
        """
        let tables = StructuredTableParser.parseTables(from: html, provenance: "granite-docling-v2")
        XCTAssertEqual(tables.count, 1)
        let t = tables[0]
        XCTAssertEqual(t.rowCount, 3)
        XCTAssertEqual(t.columnCount, 3)
        XCTAssertEqual(t.spannedCellCount, 2)
        let validation = StructuredExtractionValidator.validateTable(t)
        XCTAssertTrue(validation.isValid, validation.reason ?? "")
        XCTAssertEqual(validation.nonEmptyCellCount, 7)

        // Verify exact grid placement after rowspan=2 at (0,0).
        let receiptsCell = t.cells.first { $0.text == "Receipts" }
        XCTAssertEqual(receiptsCell?.row, 1)
        XCTAssertEqual(receiptsCell?.column, 1)
        XCTAssertEqual(receiptsCell?.isHeader, true)
    }

    func testValidatorRejectsOverlappingSpansAndFallsBackToWholePage() {
        let badTable = StructuredTable(
            id: 0,
            rowCount: 2,
            columnCount: 2,
            cells: [
                StructuredTableCell(row: 0, column: 0, rowSpan: 2, colSpan: 1, text: "A"),
                StructuredTableCell(row: 1, column: 0, rowSpan: 1, colSpan: 1, text: "Collision"),
                StructuredTableCell(row: 0, column: 1, rowSpan: 1, colSpan: 1, text: "B"),
                StructuredTableCell(row: 1, column: 1, rowSpan: 1, colSpan: 1, text: "C"),
            ],
            provenance: "test"
        )
        let check = StructuredExtractionValidator.validateTable(badTable)
        XCTAssertFalse(check.isValid)
        XCTAssertEqual(check.reason, "cell_overlapping_span")

        let extraction = StructuredPageExtraction(
            route: .graniteDoclingV2,
            sourceModelID: "ibm-granite/granite-docling-v2-2b-mlx",
            regions: [],
            tables: [badTable],
            orderedPlainText: "A B C"
        )
        let resolved = StructuredExtractionValidator.resolveWithFallback(
            extraction: extraction,
            wholePageText: "Full whole-page fallback text preserved."
        )
        XCTAssertTrue(resolved.fallbackTriggered)
        XCTAssertEqual(resolved.orderedPlainText, "Full whole-page fallback text preserved.")
        XCTAssertTrue(resolved.tables.isEmpty)
        XCTAssertEqual(resolved.fallbackReason, "cell_overlapping_span")
    }

    func testValidatorFallsBackOnCoverageShortfall() {
        let region = StructuredRegion(
            id: 0,
            kind: .text,
            box: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.2),
            readingOrderIndex: 0,
            text: "Short",
            provenance: "indra"
        )
        let extraction = StructuredPageExtraction(
            route: .indraStructuredCPU,
            sourceModelID: "datalab-to/indra-ocr",
            regions: [region],
            tables: [],
            orderedPlainText: "Short"
        )
        let resolved = StructuredExtractionValidator.resolveWithFallback(
            extraction: extraction,
            wholePageText: "This is a much longer whole-page OCR transcription that must never be truncated by a partial layout extraction."
        )
        XCTAssertTrue(resolved.fallbackTriggered)
        XCTAssertEqual(resolved.fallbackReason, "coverage_below_floor")
        XCTAssertTrue(resolved.orderedPlainText.contains("much longer whole-page"))
    }

    func testSanitizedHTMLRendererEscapesExecutableMarkup() {
        let table = StructuredTable(
            id: 0,
            rowCount: 2,
            columnCount: 2,
            cells: [
                StructuredTableCell(row: 0, column: 0, rowSpan: 1, colSpan: 2, isHeader: true, text: "<script>alert('xss')</script>"),
                StructuredTableCell(row: 1, column: 0, text: "A & B"),
                StructuredTableCell(row: 1, column: 1, text: "C | D"),
            ],
            provenance: "test"
        )
        let rendered = StructuredTableRenderer.sanitizedHTML(for: table)
        XCTAssertFalse(rendered.contains("<script>"))
        XCTAssertTrue(rendered.contains("&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;"))
        XCTAssertTrue(rendered.contains("colspan=\"2\""))
        XCTAssertTrue(rendered.contains("A &amp; B"))

        let md = StructuredTableRenderer.sanitizedMarkdown(for: table)
        XCTAssertTrue(md.contains("C \\| D"))
    }

    func testMarkdownTableFallbackParsing() {
        let md = """
        | Item | Amount |
        | --- | --- |
        | Ink | 2.50 |
        | Paper | 4.00 |
        """
        let tables = StructuredTableParser.parseTables(from: md, provenance: "minicpm")
        XCTAssertEqual(tables.count, 1)
        XCTAssertEqual(tables[0].rowCount, 3)
        XCTAssertEqual(tables[0].columnCount, 2)
        XCTAssertTrue(StructuredExtractionValidator.validateTable(tables[0]).isValid)
    }

    func testOTSLTableParsingWithRowspanAndColspan() {
        let otsl = "<fcel>Year<fcel>Totals<lcel><nl><ucel><fcel>A<fcel>B<nl><fcel>1911<fcel>10<fcel>20<nl>"
        let tables = StructuredTableParser.parseTables(from: otsl, provenance: "paddleocr-vl-1.8")
        XCTAssertEqual(tables.count, 1)
        let t = tables[0]
        XCTAssertEqual(t.rowCount, 3)
        XCTAssertEqual(t.columnCount, 3)
        XCTAssertEqual(t.spannedCellCount, 2)
        XCTAssertTrue(StructuredExtractionValidator.validateTable(t).isValid)
    }

    func testSingleRowWithRowspanAndExcessiveSpanRejected() {
        let singleRow = "<table><tr><td rowspan='2'>A</td><td>B</td></tr></table>"
        let parsedSingle = StructuredTableParser.parseHTMLTables(from: singleRow, provenance: "test")
        XCTAssertEqual(parsedSingle.count, 1)
        XCTAssertEqual(parsedSingle[0].rowCount, 1)
        XCTAssertFalse(StructuredExtractionValidator.validateTable(parsedSingle[0]).isValid)

        let hugeSpan = "<table><tr><td rowspan='99'>A</td><td>B</td></tr><tr><td>C</td></tr></table>"
        let parsedHuge = StructuredTableParser.parseHTMLTables(from: hugeSpan, provenance: "test")
        XCTAssertEqual(parsedHuge.count, 1)
        let res = StructuredExtractionValidator.validateTable(parsedHuge[0])
        XCTAssertFalse(res.isValid)
        XCTAssertEqual(res.reason, "cell_span_out_of_range")
    }

    func testFallbackTriggersOnRepetitionLoopAndWrongScript() {
        let validTable = StructuredTable(
            id: 0,
            rowCount: 2,
            columnCount: 2,
            cells: [
                StructuredTableCell(row: 0, column: 0, text: "Header A"),
                StructuredTableCell(row: 0, column: 1, text: "Header B"),
                StructuredTableCell(row: 1, column: 0, text: "Value 1"),
                StructuredTableCell(row: 1, column: 1, text: "Value 2"),
            ],
            provenance: "test"
        )
        let loopText = Array(repeating: "repeat", count: 40).joined(separator: " ")
        let loopRaw = StructuredPageExtraction(
            route: .graniteDoclingV2,
            sourceModelID: "granite",
            regions: [],
            tables: [validTable],
            orderedPlainText: loopText
        )
        let loopResolved = StructuredExtractionValidator.resolveWithFallback(
            extraction: loopRaw,
            wholePageText: "Normal English historical ledger text with dates and figures"
        )
        XCTAssertTrue(loopResolved.fallbackTriggered)
        XCTAssertEqual(loopResolved.fallbackReason, "repetition_loop")

        let arabicWhole = "هذا جدول تاريخي يحتوي على أسماء وأرقام وسجلات قديمة باللغة العربية"
        let latinStructured = StructuredPageExtraction(
            route: .graniteDoclingV2,
            sourceModelID: "granite",
            regions: [],
            tables: [validTable],
            orderedPlainText: "This is completely hallucinated English table output with plenty of characters to pass length"
        )
        let scriptResolved = StructuredExtractionValidator.resolveWithFallback(
            extraction: latinStructured,
            wholePageText: arabicWhole
        )
        XCTAssertTrue(scriptResolved.fallbackTriggered)
        XCTAssertEqual(scriptResolved.fallbackReason, "wrong_script_output")
        XCTAssertEqual(scriptResolved.orderedPlainText, arabicWhole)
    }
}
