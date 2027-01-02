#if DEBUG
import ArchiveCore
import CoreGraphics
import Foundation
import PDFKit
import ProcessorCore
import VisionOCRKit
import XCTest

/// S-462: qpdf exit 3 ("succeeded with warnings") can write a damaged page's picture as empty while its text and box
/// read back unchanged.
final class QPDFWarningLossTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        try ScannedPDFToolGate.ensureTools(missing: CompressedPage.qpdf == nil ? ["qpdf"] : [])
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("qpdf-warnings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func darkPixels(_ url: URL, page: Int = 0) throws -> Int {
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let drawn = try XCTUnwrap(ScannedPDFSpreads.draw(try XCTUnwrap(doc.page(at: page)), dpi: 72))
        let data = try XCTUnwrap(drawn.dataProvider?.data) as Data
        return stride(from: 0, to: data.count, by: 4).filter { data[$0] < 128 }.count
    }

    private func split(_ source: URL, to output: URL) throws -> Int {
        let doc = try XCTUnwrap(PDFDocument(url: source))
        let seen = try XCTUnwrap(PDFToImageConverter.renderPageImage(try XCTUnwrap(doc.page(at: 1))))
        let crop = FacingSpread.Crop(width: seen.width, height: seen.height, quarterTurns: 0, top: seen.width / 2,
                                     bottom: seen.width / 2, side: FacingSpread.Order.leftToRight.first)
        let plan = ScannedPDFSpreadPlan(order: .leftToRight, spreads: [.init(sourcePageIndex: 1, crop: crop)])
        return try ScannedPDFSpreads.writeSplitCopy(of: source, password: nil, plan: plan, to: output, work: scratch,
                                                    control: RunControl())
    }

    func testLargeKeptPageUsesBoundedVerificationBitmap() throws {
        let url = try QPDFWarningFixture.write(.xrefOffset, spread: true, in: scratch, firstPageSize: "8640 8640")
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 0))
        let dimensions = try XCTUnwrap(ScannedPDFSpreads.verificationDimensions(for: page))
        XCTAssertEqual(dimensions.width, 1_200)
        XCTAssertEqual(dimensions.height, 1_200)
        let bitmap = try XCTUnwrap(ScannedPDFSpreads.verificationBitmap(page, dimensions: dimensions, control: RunControl()))
        XCTAssertEqual(bitmap.count, 1_200 * 1_200 * 4)
        XCTAssertEqual(bitmap[3], 255, "The fourth channel represents opaque alpha")
        XCTAssertEqual(try split(url, to: scratch.appendingPathComponent("large-split.pdf")), 3)
    }

    func testSamePictureAcrossMediaBoxRoundingBoundary() throws {
        // Adjacent MediaBox widths at 100 dpi round to 1104 and 1105 pixels, crossing a row alignment boundary.
        let oldURL = try QPDFWarningFixture.write(.xrefOffset, spread: false, in: scratch,
                                                  firstPageSize: "795.2399999999999 200")
        let newURL = try QPDFWarningFixture.write(.xrefOffset, spread: false, in: scratch, firstPageSize: "795.24 200")
        let before = try XCTUnwrap(PDFDocument(url: oldURL))
        let after = try XCTUnwrap(PDFDocument(url: newURL))
        let old = try XCTUnwrap(before.page(at: 0))
        let new = try XCTUnwrap(after.page(at: 0))
        let oldBox = old.bounds(for: .mediaBox)
        let newBox = new.bounds(for: .mediaBox)
        XCTAssertTrue(ReOCRPreservationCheck.sameRect(oldBox, newBox))
        XCTAssertEqual((oldBox.width * (100.0 / 72)).rounded(), 1104)
        XCTAssertEqual((newBox.width * (100.0 / 72)).rounded(), 1105)
        XCTAssertTrue(try ScannedPDFSpreads.looksSame(old, new, control: RunControl()))
        XCTAssertTrue(try ScannedPDFSpreads.looksSame(new, old, control: RunControl()))

        let dimensions = try XCTUnwrap(ScannedPDFSpreads.verificationDimensions(for: new))
        XCTAssertEqual(dimensions.width, 1105)
        let bitmap = try XCTUnwrap(ScannedPDFSpreads.verificationBitmap(new, dimensions: dimensions, control: RunControl()))
        XCTAssertEqual(bitmap.count, dimensions.width * dimensions.height * 4, "Odd-width rows have no padding")
    }

    func testComparisonHonorsCancellation() throws {
        let url = try QPDFWarningFixture.write(.xrefOffset, spread: false, in: scratch)
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 0))
        let control = RunControl()
        control.cancel()
        XCTAssertThrowsError(try ScannedPDFSpreads.looksSame(page, page, control: control)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testSplitRefusesAKeptPageWhosePictureQPDFWouldDrop() throws {
        let source = try QPDFWarningFixture.write(.imageEnd, spread: true, in: scratch)
        XCTAssertGreaterThan(try darkPixels(source), 10_000, "Quartz draws the source's picture")
        let output = scratch.appendingPathComponent("split.pdf")
        XCTAssertThrowsError(try split(source, to: output)) {
            XCTAssertTrue($0.localizedDescription.contains("page 1"), $0.localizedDescription)
        }
    }

    func testSplitKeepsADamagedFileThatLosesNothing() throws {
        let source = try QPDFWarningFixture.write(.xrefOffset, spread: true, in: scratch)
        let output = scratch.appendingPathComponent("split.pdf")
        XCTAssertEqual(try split(source, to: output), 3)
        XCTAssertEqual(try darkPixels(output), try darkPixels(source))
    }
}
#endif
