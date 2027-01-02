import CoreGraphics
import Foundation
import PDFKit
import XCTest
@testable import VisionOCRKit

final class EncryptedPDFTests: XCTestCase {
    private let password = "synthetic PDF password = café"
    private var scratch: URL!
    private var qpdf: String!

    override func setUpWithError() throws {
        qpdf = try XCTUnwrap(JBIG2.merger, "qpdf is needed")
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("vok-encrypted-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let scratch { try FileManager.default.removeItem(at: scratch) }
    }

    private func pdf(_ name: String, widths: [CGFloat], title: String? = nil) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        let info = title.map { [kCGPDFContextTitle as String: $0] as CFDictionary }
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: nil, info))
        for width in widths {
            var box = CGRect(x: 0, y: 0, width: width, height: 200)
            context.beginPDFPage([kCGPDFContextMediaBox as String:
                Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary)
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 30, y: 30, width: 100, height: 10))
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    private func encrypt(_ input: URL, password: String) throws -> URL {
        let output = scratch.appendingPathComponent("locked.pdf")
        let job = scratch.appendingPathComponent("encrypt-fixture.json")
        // Use JSON here because Foundation's subprocess launcher normalizes
        // Unicode command-line strings before qpdf can encrypt the fixture.
        let settings: [String: Any] = [
            "inputFile": input.path,
            "outputFile": output.path,
            "objectStreams": "generate",
            "encrypt": ["userPassword": password, "ownerPassword": "fixture owner", "256bit": [String: String]()],
        ]
        try JSONSerialization.data(withJSONObject: settings).write(to: job)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: qpdf)
        process.arguments = ["--job-json-file=" + job.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        return output
    }

    func testEncryptedSpliceAndMetadataKeepPasswordOutOfChildArguments() throws {
        let password = "\(self.password)\n with a line break"
        let source = try encrypt(pdf("source.pdf", widths: [200, 201, 202], title: "Encrypted source"),
                                 password: password)
        let assembled = try pdf("assembled\npage.pdf", widths: [300])
        let output = scratch.appendingPathComponent("spliced.pdf")
        let sourceBytes = try Data(contentsOf: source)
        var secretFiles: Set<String> = []
        func inspect(_ process: Process) {
            for arg in process.arguments ?? [] {
                XCTAssertFalse(arg.hasPrefix("--password=") || arg.contains(password),
                               "a qpdf child received a test password in argv")
                let jobOption = "--job-json-file="
                let path: String
                if arg.hasPrefix(jobOption) {
                    path = String(arg.dropFirst(jobOption.count))
                } else if arg.hasPrefix("@") {
                    path = String(arg.dropFirst())
                } else {
                    continue
                }
                secretFiles.insert(path)
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                XCTAssertEqual(attrs?[.posixPermissions] as? Int, 0o600)
            }
        }
        func checkCleanup() {
            XCTAssertFalse(secretFiles.isEmpty, "expected a private password handoff")
            for path in secretFiles {
                XCTAssertFalse(FileManager.default.fileExists(atPath: path))
            }
            secretFiles.removeAll()
        }

        try JBIG2.splice(source: source, password: password, into: assembled,
                         passthrough: [1, 3], pageCount: 3, to: output, using: qpdf, register: inspect)
        checkCleanup()
        let spliced = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(spliced.pageCount, 3)
        XCTAssertEqual((0..<spliced.pageCount).compactMap { spliced.page(at: $0)?.bounds(for: .mediaBox).width },
                       [200, 300, 202])
        try JBIG2.carryDocumentInfo(from: source, password: password, into: output,
                                    using: qpdf, register: inspect)
        checkCleanup()
        XCTAssertEqual(PDFDocument(url: output)?.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String,
                       "Encrypted source")
        let rejected = scratch.appendingPathComponent("rejected.pdf")
        XCTAssertThrowsError(try JBIG2.splice(source: source, password: "wrong fixture password", into: assembled,
                                              passthrough: [1, 3], pageCount: 3, to: rejected,
                                              using: qpdf, register: inspect))
        checkCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejected.path))

        let outputBytes = try Data(contentsOf: output)
        XCTAssertThrowsError(try JBIG2.carryDocumentInfo(from: source, password: "wrong fixture password",
                                                         into: output, using: qpdf, register: inspect))
        checkCleanup()
        XCTAssertEqual(try Data(contentsOf: output), outputBytes)

        let invalid = "embedded\0nul"
        XCTAssertThrowsError(try JBIG2.splice(source: source, password: invalid, into: assembled,
                                              passthrough: [1, 3], pageCount: 3, to: rejected,
                                              using: qpdf, register: { _ in XCTFail("launched qpdf") }))
        XCTAssertThrowsError(try JBIG2.carryDocumentInfo(from: source, password: invalid, into: output,
                                                         using: qpdf, register: { _ in XCTFail("launched qpdf") }))
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)

        let singleLinePassword = self.password
        let singleLineSource = try encrypt(pdf("single-line-source.pdf", widths: [200, 201, 202]),
                                           password: singleLinePassword)
        let singleLineOutput = scratch.appendingPathComponent("single-line-spliced.pdf")
        try JBIG2.splice(source: singleLineSource, password: singleLinePassword, into: assembled,
                         passthrough: [1, 3], pageCount: 3, to: singleLineOutput, using: qpdf, register: { process in
            XCTAssertTrue(process.arguments?.contains { $0.hasPrefix("@") } == true,
                          "expected qpdf's compatible page-selection syntax")
            inspect(process)
        })
        checkCleanup()
        XCTAssertEqual(PDFDocument(url: singleLineOutput)?.pageCount, 3)
    }

    func testAES256ObjectStreamPDFGetsSearchableLayerWithoutRebuild() throws {
        let password = "synthetic scan password"
        let input = try encrypt(pdf("scan.pdf", widths: [200]), password: password)
        let locked = try XCTUnwrap(PDFDocument(url: input))
        XCTAssertTrue(locked.isLocked)
        let output = scratch.appendingPathComponent("searchable.pdf")
        let sourceBytes = try Data(contentsOf: input)
        let lines = TextLayer.lines([PageLine(text: "Synthetic search text",
                                              box: CGRect(x: 0.15, y: 0.8, width: 0.5, height: 0.05),
                                              confidence: 1)])
        let finished = expectation(description: "write finished off main thread")
        DispatchQueue.global().async { [password] in
            defer { finished.fulfill() }
            do {
                let result = try CompressedDocument.write(file: input, output: output, rebuild: false,
                                                          password: password, control: RunControl(),
                                                          lines: [1: lines], progress: { message, _ in
                    if message.hasPrefix("Recognising page 0") {
                        XCTAssertEqual(message, "Recognising page 0 of 1")
                    }
                })
                XCTAssertEqual(result.outcome, .succeeded, result.message)
            } catch {
                XCTFail("Could not write searchable fixture: \(error)")
            }
        }
        wait(for: [finished], timeout: 60)
        let written = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(written.pageCount, 1)
        XCTAssertTrue(written.page(at: 0)?.string?.contains("Synthetic search text") == true)
        XCTAssertEqual(try Data(contentsOf: input), sourceBytes)
    }
}
