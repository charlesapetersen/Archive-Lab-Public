import Foundation
import XCTest
@testable import VisionOCRKit

final class AnnotationsTests: XCTestCase {
    private var scratch: URL!
    private var qpdf: String!

    override func setUpWithError() throws {
        qpdf = try XCTUnwrap(JBIG2.merger, "qpdf is needed")
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("vok-annotations-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let scratch { try FileManager.default.removeItem(at: scratch) }
    }

    // Write the fixture directly so PDFKit or qpdf cannot renumber its objects
    // or round its coordinates before the code under test sees them.
    private func pdf(_ name: String, annots: String = "[]", bottom: String = "0",
                     extra: [(generation: Int, body: String)] = []) throws -> URL {
        try write(name, objects: [
            (generation: 0, body: "<< /Type /Catalog /Pages 2 0 R >>"),
            (generation: 0, body: "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (generation: 0, body: """
            << /Type /Page /Parent 2 0 R /MediaBox [0 \(bottom) 408 588]
            /Resources << >> /Annots \(annots) >>
            """),
        ] + extra)
    }

    private func write(_ name: String, objects: [(generation: Int, body: String)]) throws -> URL {
        var bytes = Data("%PDF-1.7\n".utf8)
        var entries = "0000000000 65535 f \n"
        for (index, object) in objects.enumerated() {
            entries += String(format: "%010d %05d n \n", bytes.count, object.generation)
            bytes.append(contentsOf: "\(index + 1) \(object.generation) obj\n\(object.body)\nendobj\n".utf8)
        }
        let xref = bytes.count
        bytes.append(contentsOf: """
        xref
        0 \(objects.count + 1)
        \(entries)trailer
        << /Root 1 0 R /Size \(objects.count + 1) >>
        startxref
        \(xref)
        %%EOF

        """.utf8)
        let url = scratch.appendingPathComponent(name + ".pdf")
        try bytes.write(to: url)
        return url
    }

    private var appearance: String {
        let paint = "0 0 20 20 re f\n"
        return """
        << /Type /XObject /Subtype /Form /BBox [0 0 20 20]
        /Resources << >> /Length \(paint.utf8.count) >>
        stream
        \(paint)endstream
        """
    }

    private func transplant(_ source: URL, into staged: URL) throws -> Annotations.Report {
        try Annotations.transplant(from: source, into: staged, password: nil, qpdf: qpdf, scratch: scratch)
    }

    private func assertRefuses(_ source: URL, reference: String) throws {
        let staged = try pdf("staged")
        let stagedBytes = try Data(contentsOf: staged)
        let sourceBytes = try Data(contentsOf: source)
        XCTAssertThrowsError(try transplant(source, into: staged)) { error in
            guard case Annotations.Failure.unsupportedGeneration(let page, let found) = error else {
                return XCTFail("Expected unsupported generation for \(reference), got \(error)")
            }
            XCTAssertEqual(page, 1)
            XCTAssertEqual(found, reference)
        }
        XCTAssertEqual(try Data(contentsOf: staged), stagedBytes)
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
    }

    func testNonzeroGenerationInAppearanceRefusesTransplant() throws {
        let source = try pdf("appearance", annots: "[4 0 R]", extra: [
            (0, "<< /Type /Annot /Subtype /Stamp /Rect [10 10 30 30] /AP << /N 5 1 R >> >>"),
            (1, appearance),
        ])
        try assertRefuses(source, reference: "5 1 R")
    }

    func testNonzeroGenerationAnnotationArrayRefusesTransplant() throws {
        let source = try pdf("indirect-annots", annots: "5 1 R", extra: [
            (0, "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] >>"),
            (1, "[4 0 R]"),
        ])
        try assertRefuses(source, reference: "5 1 R")
    }

    func testNonzeroGenerationInsideIndirectGeometryRefusesTransplant() throws {
        let source = try pdf("indirect-geometry", annots: "[4 0 R]", extra: [
            (0, "<< /Type /Annot /Subtype /Ink /Rect [10 10 30 30] /InkList [5 0 R] >>"),
            (0, "[6 1 R 10 30 30]"),
            (1, "10"),
        ])
        try assertRefuses(source, reference: "6 1 R")
    }

    private func readObjects(_ url: URL) throws -> Annotations.Document {
        let json = scratch.appendingPathComponent("objects.json")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: qpdf)
        process.arguments = ["--json-output=2", "--json-stream-data=none", url.path, json.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        let qpdf = try XCTUnwrap(payload["qpdf"] as? [[String: Any]])
        XCTAssertEqual(qpdf.count, 2)
        return try Annotations.Document(header: XCTUnwrap(qpdf.first), objects: XCTUnwrap(qpdf.last),
                                        url: url, streamDirectory: scratch)
    }

    func testReplyTargetsListedAnnotationAndSharesItsAppearance() throws {
        // The reply comes first so the target is initially reached through /IRT.
        let source = try pdf("thread", annots: "[4 0 R 5 0 R]", extra: [
            (0, "<< /Type /Annot /Subtype /Text /Rect [40 10 60 30] /IRT 5 0 R /AP << /N 6 0 R >> >>"),
            (0, "<< /Type /Annot /Subtype /Stamp /Rect [10 10 30 30] /AP << /N 6 0 R >> >>"),
            (0, appearance),
        ])
        let staged = try pdf("staged")
        let original = try Data(contentsOf: source)
        XCTAssertEqual(try transplant(source, into: staged).copiedTotal, 2)
        let output = try readObjects(staged)
        let page = try XCTUnwrap(Annotations.pageTree(output).first)
        let refs = try XCTUnwrap(output.resolveArray(output.dictionary(page.id)?["/Annots"]) as? [String])
        XCTAssertEqual(refs.count, 2)
        let reply = try XCTUnwrap(refs.first { ref in
            subtype(ref, in: output) == "/Text"
        })
        let parent = try XCTUnwrap(refs.first { ref in
            subtype(ref, in: output) == "/Stamp"
        })
        let replyBody = try XCTUnwrap(Annotations.Document.id(ofReference: reply).flatMap(output.dictionary))
        let parentBody = try XCTUnwrap(Annotations.Document.id(ofReference: parent).flatMap(output.dictionary))
        XCTAssertEqual(replyBody["/IRT"] as? String, parent)
        let replyAppearance = try XCTUnwrap((replyBody["/AP"] as? [String: String])?["/N"])
        XCTAssertEqual(replyAppearance, (parentBody["/AP"] as? [String: String])?["/N"])
        let appearanceID = try XCTUnwrap(Annotations.Document.id(ofReference: replyAppearance))
        XCTAssertNotNil(output.body(appearanceID)?["stream"])
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    private func subtype(_ reference: String, in document: Annotations.Document) -> String? {
        Annotations.Document.id(ofReference: reference).flatMap(document.dictionary)?["/Subtype"] as? String
    }

    func testTranslatedRectangleSurvivesQPDFDecimalRounding() throws {
        let source = try pdf("offset", annots: "[4 0 R]", bottom: "-24.69", extra: [
            (0, "<< /Type /Annot /Subtype /Stamp /Rect [0.000012345 -24.68999 20 50] /AP << /N 5 0 R >> >>"),
            (0, appearance),
        ])
        let staged = try pdf("staged")
        let original = try Data(contentsOf: source)
        XCTAssertEqual(try transplant(source, into: staged).copiedTotal, 1)
        let output = try readObjects(staged)
        let page = try XCTUnwrap(Annotations.pageTree(output).first)
        let ref = try XCTUnwrap(output.resolveArray(output.dictionary(page.id)?["/Annots"])?.first)
        let id = try XCTUnwrap(Annotations.Document.id(ofReference: ref))
        let mark = try XCTUnwrap(output.dictionary(id))
        let rect = try XCTUnwrap(output.rect(of: mark))
        for (actual, expected) in zip(rect, [0.000012345, 0.00001, 20, 74.69]) {
            XCTAssertEqual(actual, expected, accuracy: 0.0000005)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    /// The marks in a one-page file whose own objects are all generation 0.
    private func marks(_ url: URL) throws -> [(dictionary: [String: Any], rect: [Double])] {
        let output = try readObjects(url)
        return try output.objects.values.compactMap { object in
            guard let mark = (object as? [String: Any])?["value"] as? [String: Any],
                  mark["/Subtype"] as? String == "/Text" else { return nil }
            return (mark, try XCTUnwrap(output.rect(of: mark)))
        }
    }

    /// Every link from the catalogue to the page, and the mark's own /P, is revised.
    private func revisedPage(_ name: String, annots: String) throws -> URL {
        try write(name, objects: [
            (0, "<< /Type /Catalog /Pages 2 1 R >>"),
            (1, "<< /Type /Pages /Kids 5 2 R /Count 1 /MediaBox [0 0 408 588] >>"),
            (3, "<< /Type /Page /Parent 2 1 R /Resources << >> /Annots \(annots) >>"),
            (0, "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] /P 3 3 R >>"),
            (2, "[3 3 R]"),
        ])
    }

    func testPageTreeWithNonzeroGenerationsKeepsItsMarks() throws {
        let source = try revisedPage("revised", annots: "[4 0 R]")
        let staged = try pdf("staged")
        let original = try Data(contentsOf: source)
        XCTAssertEqual(try transplant(source, into: staged).copiedTotal, 1)
        let carried = try marks(staged)
        XCTAssertEqual(carried.map(\.rect), [[10, 10, 30, 30]])
        XCTAssertEqual(carried.first?.dictionary["/P"] as? String, "3 0 R")
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testMarkIsAddedToAStagedPageWithNonzeroGeneration() throws {
        let source = try pdf("source", annots: "[4 0 R]", extra: [
            (0, "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] >>"),
        ])
        let staged = try write("staged", objects: [
            (0, "<< /Type /Catalog /Pages 2 0 R >>"),
            (0, "<< /Type /Pages /Kids [3 1 R] /Count 1 /MediaBox [0 0 408 588] >>"),
            (1, "<< /Type /Page /Parent 2 0 R /Resources << >> >>"),
        ])
        XCTAssertEqual(try transplant(source, into: staged).copiedTotal, 1)
        XCTAssertEqual(try marks(staged).map(\.rect), [[10, 10, 30, 30]])
    }

    private func inherited(_ name: String, attributes: String, value: String) throws -> URL {
        try write(name, objects: [
            (0, "<< /Type /Catalog /Pages 2 0 R >>"),
            (0, "<< /Type /Pages /Kids [3 0 R] /Count 1 \(attributes) >>"),
            (0, "<< /Type /Page /Parent 2 0 R /Resources << >> /Annots [4 0 R] >>"),
            (0, "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] >>"),
            (1, value),
            (2, "-24.5"),
        ])
    }

    func testInheritedRotationWithNonzeroGenerationIsRefused() throws {
        let source = try inherited("rotation", attributes: "/MediaBox [0 0 408 588] /Rotate 5 1 R", value: "90")
        let staged = try pdf("staged")
        let before = try Data(contentsOf: staged)
        XCTAssertThrowsError(try transplant(source, into: staged)) { error in
            guard case Annotations.Failure.rotatedPage(1, 90, 1) = error else {
                return XCTFail("Expected a rotated page, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: staged), before)
    }

    func testRotationTooLargeForAnIntegerDoesNotTrap() throws {
        // 2^63 is 248 past a whole number of turns.
        let source = try inherited("huge", attributes: "/MediaBox [0 0 408 588] /Rotate 5 1 R",
                                   value: "9223372036854775807")
        XCTAssertThrowsError(try transplant(source, into: pdf("staged"))) { error in
            guard case Annotations.Failure.rotatedPage = error else {
                return XCTFail("Expected a rotated page, got \(error)")
            }
        }
    }

    func testCancelDuringTheLastPassLeavesTheStagedFile() throws {
        let source = try pdf("source", annots: "[4 0 R]", extra: [
            (0, "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] >>"),
        ])
        let staged = try pdf("staged")
        let before = try Data(contentsOf: staged)
        var passes = 0
        XCTAssertThrowsError(try Annotations.transplant(
            from: source, into: staged, password: nil, qpdf: qpdf, scratch: scratch,
            isCancelled: { passes == 5 },
            adopting: { body in try body { _ in }; passes += 1 })) { error in
            guard case Annotations.Failure.cancelled = error else {
                return XCTFail("Expected cancelled, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: staged), before)
    }

    func testInheritedMediaBoxWithNonzeroGenerationMovesTheMark() throws {
        let source = try inherited("box", attributes: "/MediaBox 5 1 R", value: "[0 6 2 R 408 588]")
        let staged = try pdf("staged")
        XCTAssertEqual(try transplant(source, into: staged).copiedTotal, 1)
        XCTAssertEqual(try marks(staged).map(\.rect), [[10, 34.5, 30, 54.5]])
    }

    func testFailedFinalMoveLeavesTheStagedFile() throws {
        let source = try pdf("source", annots: "[4 0 R]", extra: [
            (0, "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] >>"),
        ])
        let staged = try pdf("staged")
        let before = try Data(contentsOf: staged)
        // The fifth and last pass checks the rebuilt file. Taking that file away as the
        // pass ends makes the move that follows fail.
        var passes = 0
        XCTAssertThrowsError(try Annotations.transplant(
            from: source, into: staged, password: nil, qpdf: qpdf, scratch: scratch,
            adopting: { [scratch] body in
                try body { _ in }
                passes += 1
                guard passes == 5, let scratch else { return }
                let work = try XCTUnwrap(FileManager.default.contentsOfDirectory(
                    at: scratch, includingPropertiesForKeys: nil)
                    .first { $0.lastPathComponent.hasPrefix("annots-") })
                try FileManager.default.removeItem(at: work.appendingPathComponent("rebuilt.pdf"))
            }))
        XCTAssertEqual(passes, 5)
        XCTAssertEqual(try? Data(contentsOf: staged), before)
    }
}
