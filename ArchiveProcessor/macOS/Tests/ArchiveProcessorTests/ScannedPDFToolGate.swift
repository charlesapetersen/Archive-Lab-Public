#if DEBUG
import Foundation
import VisionOCRKit
import XCTest

/// S-759: fail-closed preflight for Scanned PDF compression tools (`jbig2`, `qpdf`) so unattended/gate runs
/// never silently `XCTSkip` Scanned PDF no-undo tests when a tool disappears from PATH.
enum ScannedPDFToolGate {
    struct MissingToolsError: LocalizedError, Equatable {
        let missing: [String]
        var errorDescription: String? {
            "Required compression tools are missing under unattended/strict execution: \(missing.joined(separator: ", "))"
        }
    }

    static func requiresTools(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["ARCHIVE_UNATTENDED"] == "1" || environment["CLOSEOUT_REQUIRE_TOOLS"] == "1"
    }

    static func ensureTools(
        missing: [String] = CompressedPage.missingTools,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard !missing.isEmpty else { return }
        if requiresTools(environment: environment) {
            throw MissingToolsError(missing: missing)
        }
        throw XCTSkip("\(missing.joined(separator: " and ")) are needed")
    }
}

final class ScannedPDFToolGateTests: XCTestCase {
    func testEmptyMissingToolsSucceedsWhenUnattended() throws {
        try ScannedPDFToolGate.ensureTools(missing: [], environment: ["ARCHIVE_UNATTENDED": "1"])
    }

    func testMissingToolsFailsClosedWhenUnattended() {
        XCTAssertThrowsError(
            try ScannedPDFToolGate.ensureTools(missing: ["jbig2", "qpdf"], environment: ["ARCHIVE_UNATTENDED": "1"])
        ) { error in
            XCTAssertFalse(error is XCTSkip, "Unattended execution must fail closed, never XCTSkip")
            XCTAssertEqual(error as? ScannedPDFToolGate.MissingToolsError,
                           ScannedPDFToolGate.MissingToolsError(missing: ["jbig2", "qpdf"]))
        }
    }

    func testMissingToolsFailsClosedWhenCloseoutRequired() {
        XCTAssertThrowsError(
            try ScannedPDFToolGate.ensureTools(missing: ["qpdf"], environment: ["CLOSEOUT_REQUIRE_TOOLS": "1"])
        ) { error in
            XCTAssertFalse(error is XCTSkip)
            XCTAssertEqual(error as? ScannedPDFToolGate.MissingToolsError,
                           ScannedPDFToolGate.MissingToolsError(missing: ["qpdf"]))
        }
    }

    func testMissingToolsSkipsOnlyWhenInteractive() {
        XCTAssertThrowsError(
            try ScannedPDFToolGate.ensureTools(missing: ["jbig2"], environment: [:])
        ) { error in
            XCTAssertTrue(error is XCTSkip, "Interactive run should skip when optional tools are absent")
        }
    }
}
#endif
