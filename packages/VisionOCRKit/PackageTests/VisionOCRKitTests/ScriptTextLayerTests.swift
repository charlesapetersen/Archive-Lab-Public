import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import XCTest
@testable import VisionOCRKit

final class ScriptTextLayerTests: XCTestCase {
    private struct Sample {
        let name: String
        let text: String
        let font: String
        var rtl = false
        var vertical = false
    }

    private let samples: [Sample] = [
        .init(name: "Arabic", text: "مَرْحَبًا بِالْعَالَمِ", font: "Geeza Pro", rtl: true),
        .init(name: "Hebrew", text: "שָׁלוֹם עולם", font: "Arial Hebrew", rtl: true),
        .init(name: "Hebrew with digits", text: "שלום 1234 עולם", font: "Arial Hebrew", rtl: true),
        .init(name: "Ottoman Turkish", text: "دولت عليهٔ عثمانيه", font: "Geeza Pro", rtl: true),
        .init(name: "Persian", text: "نامهٔ تهران", font: "Geeza Pro", rtl: true),
        .init(name: "Latin with Hebrew", text: "alpha שלום beta", font: "Helvetica"),
        .init(name: "Chinese", text: "歷史檔案記錄", font: "PingFang TC"),
        .init(name: "Korean", text: "한국 역사 기록", font: "Apple SD Gothic Neo"),
        .init(name: "Devanagari", text: "देवनागरी हिन्दी", font: "Devanagari Sangam MN"),
        .init(name: "Japanese vertical", text: "日本語の縦書き", font: "Hiragino Sans", vertical: true),
    ]

    private let pageBox = CGRect(x: 0, y: 0, width: 340, height: 290)
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private struct Scan: Decodable {
        struct Line: Decodable {
            let text: String
            let x, y, width, height: Double
        }
        let name, image: String
        let lines: [Line]
    }

    func testDirectionalAdvancesAndColumnOrder() throws {
        let cells = try XCTUnwrap(OCRScriptLayout.horizontalCells("שלום 1234 עולם"))
        XCTAssertEqual(String(cells.map(\.character)), "םלוע 1234 םולש")
        let lamed = try XCTUnwrap(cells.first { $0.character == "ל" })
        let vav = try XCTUnwrap(cells.first { $0.character == "ו" })
        XCTAssertGreaterThan(lamed.advance, vav.advance)

        let observations = (0..<8).flatMap { row in
            [0.08, 0.56].map { x in
                SearchableWriter.Observation(boundingBox: .init(x: x, y: 0.15 + Double(row) * 0.045,
                                                              width: 0.33, height: 0.021),
                                             text: "שלום עולם \(row)", confidence: 1)
            }
        }
        let ordered = SearchableWriter.columnOrdered(observations, aspect: 1.4)
        XCTAssertEqual(ordered.prefix(8).map(\.boundingBox.x), Array(repeating: 0.56, count: 8))
        XCTAssertEqual(ordered.suffix(8).map(\.boundingBox.x), Array(repeating: 0.08, count: 8))
        XCTAssertTrue(TextLayer.continuousCJKMatches("日本\n語の縦書き", reading: "日本語の縦書き"))
        XCTAssertFalse(TextLayer.continuousCJKMatches("日本語の縦書き A B", reading: "日本語の縦書き AB"))
        XCTAssertFalse(TextLayer.continuousCJKMatches("한국역사기록", reading: "한국 역사 기록"))

        let shortArabic = SearchableWriter.Observation(
            boundingBox: .init(x: 0.4, y: 0.2, width: 0.3, height: 0.03), text: "رسالة قصيرة", confidence: 0.8)
        XCTAssertTrue(Recogniser.withoutStrayScript([shortArabic]).isEmpty)
        XCTAssertEqual(Recogniser.withoutStrayScript([shortArabic], languages: "ar-SA").map(\.text), [shortArabic.text])
    }

    func testBandsPlaceAnRTLPieceBeforeItsKeptTail() {
        let tail = SearchableWriter.Observation(
            boundingBox: .init(x: 0.2, y: 0.25, width: 0.28, height: 0.01),
            text: "סוף השורה", confidence: 1)
        let head = SearchableWriter.Observation(
            boundingBox: .init(x: 0.485, y: 0.2, width: 0.3, height: 0.04),
            text: "ראשית השורה", confidence: 1)
        let output = Recogniser.mergeBands(
            whole: [tail], bands: [([head], 800, 1800)], pageHeight: 4000, lineHeight: 40,
            continuing: [.init(x: 0.48, y: 0.25, width: 0.31, height: 0.01)])
        XCTAssertEqual(output.map(\.text), [head.text, tail.text])

        let keptHead = SearchableWriter.Observation(
            boundingBox: .init(x: 0.65, y: 0.25, width: 0.25, height: 0.01),
            text: "رسالة قصيرة", confidence: 1)
        let nearer = SearchableWriter.Observation(
            boundingBox: .init(x: 0.45, y: 0.201, width: 0.195, height: 0.04),
            text: "من المدينة", confidence: 1)
        let farther = SearchableWriter.Observation(
            boundingBox: .init(x: 0.25, y: 0.199, width: 0.195, height: 0.04),
            text: "هذا المساء", confidence: 1)
        let continued = Recogniser.mergeBands(
            whole: [keptHead], bands: [([farther, nearer], 800, 1800)], pageHeight: 4000, lineHeight: 40,
            continuing: [.init(x: 0.24, y: 0.24, width: 0.41, height: 0.03)])
        XCTAssertEqual(continued.map(\.text), [keptHead.text, nearer.text, farther.text])
    }

    func testBandLinkFromOnlyTheRecoveredHeadStillKeepsItsTailAfterIt() {
        let tail = SearchableWriter.Observation(
            boundingBox: .init(x: 0.2, y: 0.199, width: 0.28, height: 0.04),
            text: "סוף השורה", confidence: 1)
        let head = SearchableWriter.Observation(
            boundingBox: .init(x: 0.485, y: 0.2, width: 0.3, height: 0.04),
            text: "ראשית השורה", confidence: 1)
        let output = Recogniser.mergeBands(
            whole: [], bands: [([tail, head], 800, 1800)], pageHeight: 4000, lineHeight: 40,
            continuing: [.init(x: 0.48, y: 0.25, width: 0.31, height: 0.01)])
        XCTAssertEqual(output.map(\.text), [head.text, tail.text])
    }

    func testRTLLinkedHeadAndMiddlePrecedeKeptTailDespiteRowDrift() {
        let tail = SearchableWriter.Observation(
            boundingBox: .init(x: 0.2, y: 0.248, width: 0.20, height: 0.01),
            text: "סוף השורה", confidence: 1)
        let middle = SearchableWriter.Observation(
            boundingBox: .init(x: 0.405, y: 0.20, width: 0.195, height: 0.04),
            text: "אמצע השורה", confidence: 1)
        let head = SearchableWriter.Observation(
            boundingBox: .init(x: 0.605, y: 0.208, width: 0.17, height: 0.04),
            text: "ראשית השורה", confidence: 1)
        let output = Recogniser.mergeBands(
            whole: [tail], bands: [([middle, head], 800, 1800)], pageHeight: 4000, lineHeight: 40,
            continuing: [.init(x: 0.4, y: 0.245, width: 0.38, height: 0.02)])
        XCTAssertEqual(output.map(\.text), [head.text, middle.text, tail.text])
    }

    func testRTLFragmentFollowsAnUnreadStretchOnItsRight() {
        let stretch = SearchableWriter.BoundingBox(x: 0.3, y: 0.25, width: 0.5, height: 0.01)
        let tail = SearchableWriter.Observation(
            boundingBox: .init(x: 0.1, y: 0.25, width: 0.2, height: 0.01),
            text: "סוף השורה", confidence: 1)
        let head = SearchableWriter.Observation(
            boundingBox: .init(x: 0.8, y: 0.25, width: 0.1, height: 0.01),
            text: "ראשית השורה", confidence: 1)
        let fragments = Recogniser.besideFragments([stretch], kept: [tail, head], whole: [],
                                                   pageWidth: 4000, lineHeight: 40)
        XCTAssertEqual(fragments.map(\.follows), [true, false])
    }

    func testFinerPassJoinsHebrewPiecesInReadingOrder() {
        let coarse = SearchableWriter.Observation(
            boundingBox: .init(x: 0.1, y: 0.25, width: 0.8, height: 0.025),
            text: "שלום עולם ומלאו", confidence: 0.8)
        let left = SearchableWriter.Observation(
            boundingBox: .init(x: 0.1, y: 0.25, width: 0.55, height: 0.025),
            text: "עולם ומלואו", confidence: 0.9)
        let right = SearchableWriter.Observation(
            boundingBox: .init(x: 0.66, y: 0.25, width: 0.24, height: 0.025),
            text: "שלום", confidence: 0.9)
        let result = Recogniser.finerReading(of: [coarse], from: [left, right], aspect: 1.2)
        XCTAssertEqual(result.map(\.text), ["שלום עולם ומלואו"])
    }

    func testDuplicateRTLFragmentMatchesItsLogicalEdge() {
        func line(_ text: String, x: Double, width: Double) -> SearchableWriter.Observation {
            .init(boundingBox: .init(x: x, y: 0.25, width: width, height: 0.025), text: text, confidence: 1)
        }
        let whole = line("שלום עולם", x: 0.1, width: 0.8)
        XCTAssertTrue(Recogniser.readElsewhere(1, in: [whole, line("שלום", x: 0.55, width: 0.35)]))
        XCTAssertTrue(Recogniser.readElsewhere(1, in: [whole, line("עולם", x: 0.1, width: 0.35)]))
        XCTAssertFalse(Recogniser.readElsewhere(1, in: [whole, line("שלום", x: 0.1, width: 0.35)]))
    }

    func testAllRightToLeftLanguageAndScriptHintsProtectShortText() {
        let lines = ["رسالة قصيرة", "Invoice الفاتورة", "١٩٥٤", "שלום קצר"].map { text in
            SearchableWriter.Observation(
                boundingBox: .init(x: 0.1, y: 0.2, width: 0.55, height: 0.03), text: text, confidence: 0.8)
        }
        for hint in ["ars-SA", "en-US, ar-SA", "AR_sa", "fr-FR, he-IL", "ur-PK", "yi", "en-Arab", "Syrc", "dv", "he_IL"] {
            XCTAssertEqual(Recogniser.withoutStrayScript(lines, languages: hint).map(\.text), lines.map(\.text), hint)
        }
        XCTAssertTrue(Recogniser.withoutStrayScript(lines, languages: "en-US, fr-FR").isEmpty)
        XCTAssertTrue(Recogniser.withoutStrayScript(lines, languages: "en-x-arab").isEmpty)
    }

    func testStripsAndTheirRemainderKeepRTLUntilPageFiltering() throws {
        let image = try XCTUnwrap(try bitmap(in: pageBox).makeImage())
        let regions: [SearchableWriter.BoundingBox] = [
            .init(x: 0.52, y: 0.2, width: 0.4, height: 0.6),
            .init(x: 0.08, y: 0.2, width: 0.4, height: 0.6)
        ]
        let readings = ["هذه رسالة قصيرة", "وصلت إلى المدينة", "في صباح يوم الخميس"]
        var calls = 0
        let placed = try Recogniser.recognisePage(image, regions: regions, settings: .defaults,
                                                 readFragment: { _, _, keepRTL in
            let text = readings[calls]
            calls += 1
            let fragment = SearchableWriter.Observation(
                boundingBox: .init(x: 0.1, y: 0.2, width: 0.55, height: 0.03), text: text, confidence: 0.8)
            XCTAssertTrue(Recogniser.withoutStrayScript([fragment]).isEmpty, "A fragment alone is below the threshold")
            return keepRTL ? [fragment] : []
        })
        XCTAssertEqual(calls, 3, "Two strips and the area between them")
        XCTAssertEqual(Recogniser.withoutStrayScript(placed).map(\.text), [readings[2], readings[0], readings[1]])
        XCTAssertEqual(placed.compactMap(\.region).sorted(), [0, 1])
    }

    func testBidiFormatOnlyLinesDoNotAbortSearchablePDF() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("ink.pdf")
        let output = directory.appendingPathComponent("ocr.pdf")
        let ink = try writeVisibleSample(.init(name: "Hebrew", text: "שלום עולם", font: "Arial Hebrew", rtl: true),
                                         to: source)
        let box = try XCTUnwrap(ink.first?.1)
        let fixtures = ["\u{200F}", " \u{200E} ", "\u{202B}", "\u{061C}", "\u{2067}\u{2069}"]
        let blanks = fixtures.enumerated().map { index, text in
            PageLine(text: text, box: CGRect(x: 0.15, y: 0.08 + Double(index) * 0.055,
                                            width: 0.7, height: 0.035), confidence: 1)
        }
        let text = PageLine(text: "שלום עולם", box: CGRect(x: box.minX / pageBox.width,
                            y: (pageBox.maxY - box.maxY) / pageBox.height,
                            width: box.width / pageBox.width, height: box.height / pageBox.height), confidence: 1)
        XCTAssertEqual(try TextLayer.overlayFirstPage(of: source, lines: TextLayer.lines(blanks + [text]),
            imageFrame: CGRect(x: 0, y: 0, width: 1, height: 1), to: output), 0)
        XCTAssertEqual(normalized(try XCTUnwrap(PDFDocument(url: output)?.page(at: 0)?.string)), "שלוםעולם")
    }

    func testPDFAForbiddenScalarsAreOmittedWithoutLosingText() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for sample in [
            Sample(name: "Latin", text: "Hello World", font: "Helvetica"),
            Sample(name: "Vertical CJK", text: "日本語の縦書き", font: "Hiragino Sans", vertical: true)
        ] {
            let input = directory.appendingPathComponent("ink-\(sample.name).pdf")
            let output = directory.appendingPathComponent("ocr-\(sample.name).pdf")
            let ink = try writeVisibleSample(sample, to: input)
            let lines = ink.map { text, bounds in
                PageLine(text: "\u{FEFF}\(text.prefix(1))\u{0000}\(text.dropFirst())\u{FFFE}",
                         box: CGRect(x: bounds.minX / pageBox.width,
                                     y: (pageBox.maxY - bounds.maxY) / pageBox.height,
                                     width: bounds.width / pageBox.width, height: bounds.height / pageBox.height),
                         confidence: 1)
            }
            XCTAssertEqual(try TextLayer.overlayFirstPage(of: input, lines: TextLayer.lines(lines),
                imageFrame: CGRect(x: 0, y: 0, width: 1, height: 1), to: output), 0)
            try assertValidToUnicode(output)
            let expected = ink.map(\.0)
            XCTAssertEqual(normalized(try XCTUnwrap(PDFDocument(url: output)?.page(at: 0)?.string)),
                           normalized(expected.joined()), sample.name)
            try verifyExternalTools(output, label: sample.name, expected: expected, wholePage: true)
        }

        XCTAssertFalse(Recogniser.isRightToLeft("\u{FEFF}"))
        XCTAssertNil(OCRScriptLayout.horizontalCells("\u{FEFF}Hello"))
        XCTAssertTrue(OCRScriptLayout.isVertical(.init(
            boundingBox: .init(x: 0.6, y: 0.1, width: 0.05, height: 0.4),
            text: "\u{FEFF}日本語", confidence: 1), aspect: 1))
    }

    private func assertValidToUnicode(_ output: URL) throws {
        let page = try XCTUnwrap(CGPDFDocument(output as CFURL)?.page(at: 1))
        let dictionary = try XCTUnwrap(page.dictionary)
        var resources: CGPDFDictionaryRef?
        var fonts: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources))
        XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(resources), "Font", &fonts))
        var cmaps: [String] = []
        CGPDFDictionaryApplyBlock(try XCTUnwrap(fonts), { _, object, _ in
            var font: CGPDFDictionaryRef?
            var unicode: CGPDFStreamRef?
            var format = CGPDFDataFormat.raw
            if CGPDFObjectGetValue(object, .dictionary, &font), let font,
               CGPDFDictionaryGetStream(font, "ToUnicode", &unicode), let unicode,
               let data = CGPDFStreamCopyData(unicode, &format) {
                cmaps.append(String(decoding: data as Data, as: UTF8.self))
            }
            return true
        }, nil)
        XCTAssertTrue(cmaps.contains { $0.contains("beginbfchar") })
        for cmap in cmaps {
            for code in ["0000", "FEFF", "FFFE"] {
                XCTAssertFalse(cmap.contains("> <\(code)>\n"), "Forbidden ToUnicode destination \(code)")
            }
        }
    }

    /// Optional replay of the local bench pages. The manifest pairs each scan
    /// with externally transcribed lines/columns and normalized top-left boxes.
    func testCachedScans() throws {
        guard let path = ProcessInfo.processInfo.environment["W52_SCRIPT_SCAN_MANIFEST"] else {
            throw XCTSkip("Local RTL/CJK scan manifest unavailable")
        }
        let manifest = URL(fileURLWithPath: path)
        let scans = try JSONDecoder().decode([Scan].self, from: Data(contentsOf: manifest))
        XCTAssertFalse(scans.isEmpty)
        let directory = manifest.deletingLastPathComponent()
        for (index, scan) in scans.enumerated() {
            let imageURL = URL(fileURLWithPath: scan.image, relativeTo: directory).absoluteURL
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(imageURL as CFURL, nil))
            let bitmap = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let input = directory.appendingPathComponent("scan-\(index)-ink.pdf")
            let output = directory.appendingPathComponent("scan-\(index)-layer.pdf")
            let scale = 900 / Double(max(bitmap.width, bitmap.height))
            let media = CGRect(x: 0, y: 0, width: (Double(bitmap.width) * scale).rounded(),
                               height: (Double(bitmap.height) * scale).rounded())
            try writeRaster(bitmap, to: input, in: media)
            let lines = scan.lines.map { line in
                PageLine(text: line.text, box: CGRect(x: line.x, y: line.y, width: line.width, height: line.height),
                         confidence: 1)
            }
            try verifyScan(scan, source: input, output: output, lines: lines)
        }
    }

    private func verifyScan(_ scan: Scan, source: URL, output: URL, lines: [PageLine]) throws {
        XCTAssertEqual(try TextLayer.overlayFirstPage(of: source, lines: TextLayer.lines(lines),
            imageFrame: CGRect(x: 0, y: 0, width: 1, height: 1), to: output), 0, scan.name)
        let doc = try XCTUnwrap(PDFDocument(url: output))
        let page = try XCTUnwrap(doc.page(at: 0))
        let pageBox = page.bounds(for: .mediaBox)
        let original = try XCTUnwrap(CGPDFDocument(source as CFURL)?.page(at: 1))
        XCTAssertEqual(try rendered(original), try rendered(XCTUnwrap(page.pageRef)), scan.name)
        let content = normalized(page.string ?? "")
        for line in lines {
            XCTAssertTrue(content.contains(normalized(line.text)), "\(scan.name) PDFKit copy")
            let box = CGRect(x: line.box.minX * pageBox.width,
                             y: (1 - line.box.maxY) * pageBox.height,
                             width: line.box.width * pageBox.width, height: line.box.height * pageBox.height)
            let vertical = OCRScriptLayout.isVertical(SearchableWriter.Observation(
                boundingBox: .init(x: line.box.minX, y: line.box.minY, width: line.box.width, height: line.box.height),
                text: line.text, confidence: 1), aspect: pageBox.height / pageBox.width)
            let selected = drag(on: page, in: box, rtl: Recogniser.readsRightToLeft(line.text), vertical: vertical)
            XCTAssertEqual(normalized(selected?.string ?? ""), normalized(line.text), "\(scan.name) PDFKit drag")
        }
        try verifyExternalTools(output, label: scan.name, expected: lines.map(\.text), wholePage: false)
    }

    func testMultiscriptCopyDragAndRendering() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for (index, sample) in samples.enumerated() {
            let input = directory.appendingPathComponent("ink-\(index).pdf")
            let output = directory.appendingPathComponent("layer-\(index).pdf")
            let boxes = try writeVisibleSample(sample, to: input)
            let observations = boxes.map { text, box in
                SearchableWriter.Observation(boundingBox: .init(
                    x: box.minX / pageBox.width, y: (pageBox.maxY - box.maxY) / pageBox.height,
                    width: box.width / pageBox.width, height: box.height / pageBox.height),
                    text: text, confidence: 1)
            }
            var layer = GlyphlessPDF()
            var skipped: [SearchableWriter.Unplaced] = []
            let unordered = sample.vertical ? Array(observations.reversed()) : observations
            let stream = SearchableWriter.content(for: 1, observations: unordered, in: pageBox,
                                                  into: &layer, skipped: &skipped)
            XCTAssertTrue(skipped.isEmpty, sample.name)
            layer.finishPage(stream)
            try layer.write(over: input, to: output, isCancelled: { false })

            let document = try XCTUnwrap(PDFDocument(url: output))
            let page = try XCTUnwrap(document.page(at: 0))
            let source = try XCTUnwrap(CGPDFDocument(input as CFURL)?.page(at: 1))
            let original = try rendered(source)
            XCTAssertTrue(stride(from: 0, to: original.count, by: 4).contains { original[$0] < 127 }, sample.name)
            XCTAssertEqual(original, try rendered(XCTUnwrap(page.pageRef)), sample.name)

            let expected = boxes.map(\.0).joined(separator: "\n")
            XCTAssertEqual(normalized(page.string ?? ""), normalized(expected), "\(sample.name) PDFKit copy")
            for (text, ink) in boxes {
                let selected = drag(on: page, in: ink, rtl: sample.rtl, vertical: sample.vertical)
                XCTAssertEqual(normalized(selected?.string ?? ""), normalized(text), "\(sample.name) PDFKit drag")
                let bounds = selected?.bounds(for: page) ?? .null
                XCTAssertGreaterThan(bounds.intersection(ink).width, ink.width * 0.65, sample.name)
                XCTAssertGreaterThan(bounds.intersection(ink).height, ink.height * 0.65, sample.name)
                if sample.vertical {
                    let pitch = ink.height / CGFloat(text.count)
                    let partial = CGRect(x: ink.minX, y: ink.maxY - 2 * pitch,
                                         width: ink.width, height: 2 * pitch)
                    XCTAssertEqual(drag(on: page, in: partial, rtl: false, vertical: true)?.string,
                                   String(text.prefix(2)), "\(sample.name) partial drag")
                }
            }

            try verifyExternalTools(output, label: sample.name, expected: boxes.map(\.0), wholePage: true)
        }
    }

    private func drag(on page: PDFPage, in box: CGRect, rtl: Bool, vertical: Bool) -> PDFSelection? {
        let margin: CGFloat = 0.3
        // PDFKit's drag endpoints pick insertion positions. A point just inside
        // an RTL run can map to the wrong end of its edge glyph.
        let start = vertical ? CGPoint(x: box.midX, y: box.maxY)
            : CGPoint(x: rtl ? box.maxX + margin : box.minX - margin, y: box.midY)
        let end = vertical ? CGPoint(x: box.midX, y: box.minY)
            : CGPoint(x: rtl ? box.minX - margin : box.maxX + margin, y: box.midY)
        return page.selection(from: start, to: end)
    }

    private func verifyExternalTools(_ output: URL, label: String, expected: [String], wholePage: Bool) throws {
        let directory = output.deletingLastPathComponent()
        for (name, arguments) in [("pdftotext", [output.path, "-"]),
                                  ("mutool", ["draw", "-F", "txt", "-o", "-", output.path])] {
            guard let extractor = tool(name) else { continue }
            let actual = try run(extractor, arguments: arguments, in: directory)
            if wholePage {
                let reading = name == "mutool" && label == "Hebrew with digits" ? "עולם 1234 שלום" : expected.joined()
                XCTAssertEqual(externalLetters(actual, reading: reading), externalLetters(reading, reading: reading),
                               "\(label) \(name)")
                XCTAssertEqual(marksAndPunctuation(actual), marksAndPunctuation(reading), "\(label) \(name) marks and punctuation")
            } else {
                for line in expected {
                    XCTAssertTrue(externalLetters(actual, reading: line).contains(externalLetters(line, reading: line)),
                                  "\(label) \(name) line")
                }
                XCTAssertEqual(marksAndPunctuation(actual), marksAndPunctuation(expected.joined()),
                               "\(label) \(name) marks and punctuation")
            }
        }
        if let validator = tool("verapdf") {
            let report = try run(validator, arguments: ["--flavour", "2b", output.path], in: directory)
            XCTAssertTrue(report.contains("isCompliant=\"true\""), "\(label) PDF/A-2b")
        }
    }

    private func writeVisibleSample(_ sample: Sample, to url: URL) throws -> [(String, CGRect)] {
        let imageContext = try bitmap(in: pageBox)
        imageContext.setFillColor(gray: 1, alpha: 1)
        imageContext.fill(pageBox)
        imageContext.setFillColor(gray: 0, alpha: 1)
        let font = CTFontCreateWithName(sample.font as CFString, 22, nil)
        func line(_ text: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ]))
        }
        var boxes: [(String, CGRect)] = []
        if sample.vertical {
            let columns = [sample.text, "明治時代史料"]
            for (index, text) in columns.enumerated() {
                let x = 242 - CGFloat(index) * 45, top: CGFloat = 260, pitch: CGFloat = 26
                for (position, character) in text.enumerated() {
                    imageContext.textPosition = CGPoint(x: x, y: top - 22 - CGFloat(position) * pitch)
                    CTLineDraw(line(String(character)), imageContext)
                }
                boxes.append((text, CGRect(x: x, y: top - CGFloat(text.count) * pitch,
                                           width: 22, height: CGFloat(text.count) * pitch)))
            }
        } else {
            let shaped = line(sample.text)
            let width = CTLineGetTypographicBounds(shaped, nil, nil, nil)
            imageContext.textPosition = CGPoint(x: 55, y: 136)
            CTLineDraw(shaped, imageContext)
            boxes.append((sample.text, CGRect(x: 55, y: 131, width: width, height: 25)))
        }

        try writeRaster(XCTUnwrap(imageContext.makeImage()), to: url, in: pageBox)
        return boxes
    }

    private func writeRaster(_ image: CGImage, to url: URL, in box: CGRect) throws {
        var media = box
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media,
                                          [kCGPDFContextCreatePDFA: true] as CFDictionary))
        pdf.beginPDFPage(nil)
        pdf.interpolationQuality = .none
        pdf.draw(image, in: box)
        pdf.endPDFPage()
        pdf.closePDF()
    }

    private func bitmap(in box: CGRect) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: Int(box.width), height: Int(box.height),
                                bitsPerComponent: 8, bytesPerRow: Int(box.width) * 4,
                                space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    }

    private func rendered(_ page: CGPDFPage) throws -> Data {
        let context = try bitmap(in: page.getBoxRect(.mediaBox))
        context.interpolationQuality = .none
        context.drawPDFPage(page)
        return Data(bytes: try XCTUnwrap(context.data), count: context.height * context.bytesPerRow)
    }

    private func normalized(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { !$0.properties.isWhitespace && !Recogniser.isBidiControl($0) }
        return String(String.UnicodeScalarView(scalars)).precomposedStringWithCanonicalMapping
    }

    // Poppler and MuPDF reverse RTL scalar sequences, whereas PDFKit reverses
    // whole glyphs. Those tools also give neutral punctuation their own bidi
    // order. Check RTL base order and the mark and punctuation inventory, and
    // verify the full logical text with PDFKit.
    private func externalLetters(_ text: String, reading: String) -> String {
        let content = normalized(text)
        guard Recogniser.readsRightToLeft(reading) else { return content }
        return String(String.UnicodeScalarView(content.decomposedStringWithCanonicalMapping.unicodeScalars
            .filter { !$0.properties.isGraphemeExtend && !CharacterSet.punctuationCharacters.contains($0) }))
    }

    private func marksAndPunctuation(_ text: String) -> [UInt32] {
        text.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            $0.properties.isGraphemeExtend || CharacterSet.punctuationCharacters.contains($0)
        }.map(\.value).sorted()
    }

    private func tool(_ name: String) -> URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let local = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        return (path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", local, "/usr/local/bin"])
            .lazy.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func run(_ tool: URL, arguments: [String], in dir: URL) throws -> String {
        let log = dir.appendingPathComponent("tool.log")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let output = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(process.terminationStatus, 0, "\(tool.lastPathComponent): \(output)")
        return output
    }
}
