#if DEBUG
import CoreGraphics
import Foundation
import PDFKit
import ProcessorCore
import VisionOCRKit
import XCTest

/// W52.proc-pipeline-efficiency-implement (WP-1): ScannedPDFEngine multi-route grouping contract test.
final class PipelineEfficiencyWP1Tests: XCTestCase {
    func testScannedPDFRoutePlannerGroupsAlternatingPagesIntoDistinctStages() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("wp1-scanned-pdf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pdfURL = tmp.appendingPathComponent("alternating.pdf")
        let box = CGRect(x: 0, y: 0, width: 200, height: 280)
        var mediaBox = box
        guard let ctx = CGContext(pdfURL as CFURL, mediaBox: &mediaBox, nil) else {
            XCTFail("Could not create scratch PDF")
            return
        }
        for _ in 1...4 {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(box)
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 20, y: 200, width: 120, height: 12))
            ctx.endPDFPage()
        }
        ctx.closePDF()

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var stageEntries: [String] = []
            var reads: [(String, Int)] = []
            func enter(_ rid: String) { lock.lock(); stageEntries.append(rid); lock.unlock() }
            func read(_ rid: String, _ page: Int) { lock.lock(); reads.append((rid, page)); lock.unlock() }
        }
        let counter = Counter()
        let planner = ScannedPDFEngine.PageRoutePlanner(
            routeID: { _, page in page % 2 == 1 ? "route-odd" : "route-even" },
            withStage: { rid, body in
                counter.enter(rid)
                try await body()
            },
            readPage: { rid, _, page in
                counter.read(rid, page)
                return ScannedPDFPageReading(text: "Page \(page) via \(rid)")
            }
        )

        var settings = ScannedPDFSettings(readerTag: "direct|OpenRouter|some/model")
        settings.outputMode = .extractText
        settings.textFormat = .text
        let outURL = tmp.appendingPathComponent("alternating.txt")
        let req = ScannedPDFEngine.Request(
            source: pdfURL,
            destination: outURL,
            password: nil,
            settings: settings,
            routePlanner: planner
        )
        let outcome = await ScannedPDFEngine.run(
            req,
            control: RunControl(),
            reader: { _, page in ScannedPDFPageReading(text: "fallback \(page)") },
            linker: nil,
            progress: { _ in }
        )
        XCTAssertEqual(outcome.status, .succeeded, outcome.message)
        XCTAssertEqual(counter.stageEntries, ["route-odd", "route-even"],
                       "Alternating 4-page PDF must enter each distinct route's stage once, not 4 times")
        XCTAssertEqual(counter.reads.map(\.1), [1, 3, 2, 4])
        let written = try String(contentsOf: outURL, encoding: .utf8)
        let r1 = written.range(of: "Page 1 via route-odd")
        let r2 = written.range(of: "Page 2 via route-even")
        let r3 = written.range(of: "Page 3 via route-odd")
        let r4 = written.range(of: "Page 4 via route-even")
        XCTAssertNotNil(r1); XCTAssertNotNil(r2); XCTAssertNotNil(r3); XCTAssertNotNil(r4)
        if let r1, let r2, let r3, let r4 {
            XCTAssertTrue(r1.lowerBound < r2.lowerBound && r2.lowerBound < r3.lowerBound && r3.lowerBound < r4.lowerBound,
                          "Reassembled text must preserve exact 1...4 page order")
        }
    }
}
#endif
