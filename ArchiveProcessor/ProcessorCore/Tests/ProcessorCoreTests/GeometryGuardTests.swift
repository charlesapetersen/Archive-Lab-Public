import Foundation
import XCTest
@testable import ProcessorCore

final class GeometryGuardTests: XCTestCase {

    private func identityLattice(rows: Int = 5, cols: Int = 5, inset: Double = 0.0) -> GeometryGuard.DewarpLattice {
        var pts: [GeometryGuard.NormalizedPoint] = []
        for r in 0..<rows {
            let v = inset + (1.0 - 2.0 * inset) * Double(r) / Double(rows - 1)
            for c in 0..<cols {
                let u = inset + (1.0 - 2.0 * inset) * Double(c) / Double(cols - 1)
                pts.append(GeometryGuard.NormalizedPoint(x: u, y: v))
            }
        }
        return GeometryGuard.DewarpLattice(rows: rows, cols: cols, points: pts)!
    }

    func testShiftedLatticeRejectsCropEvenWhenSampleWordSurvives() throws {
        typealias Point = GeometryGuard.NormalizedPoint
        let lattice = try XCTUnwrap(GeometryGuard.DewarpLattice(rows: 2, cols: 2, points: [
            Point(x: -0.4, y: 0), Point(x: 0.6, y: 0), Point(x: -0.4, y: 1), Point(x: 0.6, y: 1),
        ]))
        XCTAssertEqual(lattice.qualityMetrics().coveredArea, 0.6, accuracy: 1e-9)
        let input = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: true, rawLineAngleSpreadDegrees: 4.8, dewarpedLineAngleSpreadDegrees: 1.1,
            ownSheetWordCenters: [Point(x: 0.3, y: 0.5)], lattice: lattice, rawWordCount: 20, dewarpedWordCount: 20
        )
        XCTAssertEqual(GeometryGuard.evaluateDewarpGuard(input: input).reason, .excessiveCropLoss)
    }

    func testFineDeskewAppliesWithinBoundsAndPreservesOriginals() {
        let evidence = GeometryGuard.PageGeometryEvidence(
            source: .indraGeometry,
            medianSkewDegrees: 3.4,
            lineAngleSpreadDegrees: 0.8,
            lineCount: 24,
            wideLineCount: 18,
            verticalProbability: 0.01,
            orientArgmax: 0
        )
        let decision = GeometryGuard.evaluateFineDeskew(evidence: evidence)
        XCTAssertTrue(decision.shouldApply)
        XCTAssertEqual(decision.appliedDegrees ?? 0, 3.4, accuracy: 1e-6)
        XCTAssertEqual(decision.reason, .applied)
        XCTAssertTrue(decision.preservesOriginals)
    }

    func testFineDeskewAbstainsOnVerticalDisagreementLowTextAndExcessiveSkew() {
        let vertical = GeometryGuard.PageGeometryEvidence(
            source: .indraGeometry, medianSkewDegrees: 2.5, lineCount: 15, wideLineCount: 10,
            verticalProbability: 0.88, orientArgmax: 4
        )
        XCTAssertEqual(GeometryGuard.evaluateFineDeskew(evidence: vertical).reason, .verticalText)

        let disagreed = GeometryGuard.PageGeometryEvidence(
            source: .indraGeometry, medianSkewDegrees: 2.5, lineCount: 15, wideLineCount: 10,
            orientationDisagreement: true
        )
        XCTAssertEqual(GeometryGuard.evaluateFineDeskew(evidence: disagreed).reason, .orientationDisagreement)

        let lowText = GeometryGuard.PageGeometryEvidence(
            source: .indraGeometry, medianSkewDegrees: 2.5, lineCount: 2, wideLineCount: 1
        )
        XCTAssertEqual(GeometryGuard.evaluateFineDeskew(evidence: lowText).reason, .lowText)

        let excessive = GeometryGuard.PageGeometryEvidence(
            source: .indraGeometry, medianSkewDegrees: 18.5, lineCount: 20, wideLineCount: 14
        )
        XCTAssertEqual(GeometryGuard.evaluateFineDeskew(evidence: excessive).reason, .exceedsFineDeskewBound)

        let alreadyLevel = GeometryGuard.PageGeometryEvidence(
            source: .indraGeometry, medianSkewDegrees: 0.4, lineCount: 20, wideLineCount: 14
        )
        XCTAssertEqual(GeometryGuard.evaluateFineDeskew(evidence: alreadyLevel).reason, .alreadyLevel)
    }

    func testFineDeskewCoordinateTransformRoundTripIsExactAndZeroCrop() {
        let transform = GeometryGuard.FineDeskewTransform(srcWidth: 2000, srcHeight: 3000, degrees: 4.5)
        XCTAssertGreaterThan(transform.dstWidth, transform.srcWidth)
        XCTAssertGreaterThan(transform.dstHeight, transform.srcHeight)

        let corners = [
            GeometryGuard.NormalizedPoint(x: 0.0, y: 0.0),
            GeometryGuard.NormalizedPoint(x: 1.0, y: 0.0),
            GeometryGuard.NormalizedPoint(x: 1.0, y: 1.0),
            GeometryGuard.NormalizedPoint(x: 0.0, y: 1.0),
            GeometryGuard.NormalizedPoint(x: 0.37, y: 0.62),
        ]
        for pt in corners {
            let mapped = transform.sourceToDeskewed(pt)
            XCTAssertGreaterThanOrEqual(mapped.x, -1e-4, "Expanded canvas must hold all corners with zero crop loss")
            XCTAssertLessThanOrEqual(mapped.x, 1.0 + 1e-4)
            XCTAssertGreaterThanOrEqual(mapped.y, -1e-4)
            XCTAssertLessThanOrEqual(mapped.y, 1.0 + 1e-4)
            let roundTrip = transform.deskewedToSource(mapped)
            XCTAssertEqual(roundTrip.x, pt.x, accuracy: 1e-6)
            XCTAssertEqual(roundTrip.y, pt.y, accuracy: 1e-6)
        }
    }

    func testDewarpGuardSkipsFlatPages() {
        let lattice = identityLattice()
        let input = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: false,
            rawLineAngleSpreadDegrees: 0.6,
            ownSheetWordCenters: [GeometryGuard.NormalizedPoint(x: 0.5, y: 0.5)],
            lattice: lattice
        )
        let decision = GeometryGuard.evaluateDewarpGuard(input: input)
        XCTAssertFalse(decision.shouldApply)
        XCTAssertEqual(decision.reason, .flatPageSkipped)
        XCTAssertTrue(decision.preservesOriginals)
    }

    func testDewarpGuardRejectsCutOwnSheetWords() {
        // Lattice inset by 0.04 on each side retains 0.92^2 = 84.64% area (passes area check),
        // but cuts a word at x=0.02 near the margin.
        let lattice = identityLattice(inset: 0.04)
        let words = [
            GeometryGuard.NormalizedPoint(x: 0.5, y: 0.5),
            GeometryGuard.NormalizedPoint(x: 0.02, y: 0.3),
        ]
        let input = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: true,
            rawLineAngleSpreadDegrees: 4.2,
            dewarpedLineAngleSpreadDegrees: 0.9,
            ownSheetWordCenters: words,
            lattice: lattice
        )
        let decision = GeometryGuard.evaluateDewarpGuard(input: input)
        XCTAssertFalse(decision.shouldApply)
        XCTAssertEqual(decision.reason, .ownSheetWordsCut)
        XCTAssertEqual(decision.ownSheetWordsLost, 1)
    }

    func testDewarpGuardRejectsMissingEvidence() {
        let lattice = identityLattice()
        let noWords = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: true,
            rawLineAngleSpreadDegrees: 4.0,
            dewarpedLineAngleSpreadDegrees: 1.0,
            ownSheetWordCenters: [],
            lattice: lattice
        )
        XCTAssertEqual(GeometryGuard.evaluateDewarpGuard(input: noWords).reason, .insufficientEvidence)

        let noComparison = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: true,
            rawLineAngleSpreadDegrees: 4.0,
            dewarpedLineAngleSpreadDegrees: nil,
            ownSheetWordCenters: [GeometryGuard.NormalizedPoint(x: 0.5, y: 0.5)],
            lattice: lattice
        )
        XCTAssertEqual(GeometryGuard.evaluateDewarpGuard(input: noComparison).reason, .insufficientEvidence)
    }

    func testDewarpGuardRejectsFoldedLattice() {
        // 3x3 unit-square lattice with only the center moved to (0.2, 0.2):
        // both diagonal triangles stay positive in every cell, yet the bilinear Jacobian
        // reverses orientation near the bottom-right corner of the top-left cell!
        let pts = [
            GeometryGuard.NormalizedPoint(x: 0.0, y: 0.0),
            GeometryGuard.NormalizedPoint(x: 0.5, y: 0.0),
            GeometryGuard.NormalizedPoint(x: 1.0, y: 0.0),
            GeometryGuard.NormalizedPoint(x: 0.0, y: 0.5),
            GeometryGuard.NormalizedPoint(x: 0.2, y: 0.2),
            GeometryGuard.NormalizedPoint(x: 1.0, y: 0.5),
            GeometryGuard.NormalizedPoint(x: 0.0, y: 1.0),
            GeometryGuard.NormalizedPoint(x: 0.5, y: 1.0),
            GeometryGuard.NormalizedPoint(x: 1.0, y: 1.0),
        ]
        let lattice = GeometryGuard.DewarpLattice(rows: 3, cols: 3, points: pts)!
        let input = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: true,
            rawLineAngleSpreadDegrees: 5.0,
            dewarpedLineAngleSpreadDegrees: 1.0,
            ownSheetWordCenters: [GeometryGuard.NormalizedPoint(x: 0.5, y: 0.5)],
            lattice: lattice
        )
        let decision = GeometryGuard.evaluateDewarpGuard(input: input)
        XCTAssertFalse(decision.shouldApply)
        XCTAssertEqual(decision.reason, .latticeFolded)
        XCTAssertGreaterThan(decision.foldedCells, 0)
    }

    func testDewarpLatticeBilinearInverseMatchesForwardOnTrapezoid() {
        // Non-affine trapezoidal cell with bottom-right corner at (0.8, 1.0).
        let pts = [
            GeometryGuard.NormalizedPoint(x: 0.0, y: 0.0),
            GeometryGuard.NormalizedPoint(x: 1.0, y: 0.0),
            GeometryGuard.NormalizedPoint(x: 0.0, y: 1.0),
            GeometryGuard.NormalizedPoint(x: 0.8, y: 1.0),
        ]
        let lattice = GeometryGuard.DewarpLattice(rows: 2, cols: 2, points: pts)!
        let outMid = GeometryGuard.NormalizedPoint(x: 0.5, y: 0.5)
        let src = lattice.dewarpedToSource(outMid)
        XCTAssertEqual(src.x, 0.45, accuracy: 1e-6)
        XCTAssertEqual(src.y, 0.50, accuracy: 1e-6)
        let back = lattice.sourceToDewarped(src)
        XCTAssertNotNil(back)
        XCTAssertEqual(back!.x, outMid.x, accuracy: 1e-6)
        XCTAssertEqual(back!.y, outMid.y, accuracy: 1e-6)
    }

    func testDewarpGuardPassesCurvedPageWhenAllOwnSheetWordsKeptAndStraightnessImproves() {
        let lattice = identityLattice(inset: 0.02)
        let words = [
            GeometryGuard.NormalizedPoint(x: 0.2, y: 0.2),
            GeometryGuard.NormalizedPoint(x: 0.5, y: 0.5),
            GeometryGuard.NormalizedPoint(x: 0.8, y: 0.8),
        ]
        let input = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: true,
            rawLineAngleSpreadDegrees: 4.8,
            dewarpedLineAngleSpreadDegrees: 1.1,
            ownSheetWordCenters: words,
            lattice: lattice,
            rawWordCount: 120,
            dewarpedWordCount: 122
        )
        let decision = GeometryGuard.evaluateDewarpGuard(input: input)
        XCTAssertTrue(decision.shouldApply)
        XCTAssertEqual(decision.reason, .passed)
        XCTAssertEqual(decision.ownSheetWordsLost, 0)
        XCTAssertEqual(decision.foldedCells, 0)
        XCTAssertTrue(decision.preservesOriginals)

        // Verify lattice inverse round-trip on a covered word center.
        let sample = GeometryGuard.NormalizedPoint(x: 0.42, y: 0.67)
        let dewarped = lattice.sourceToDewarped(sample)
        XCTAssertNotNil(dewarped)
        let back = lattice.dewarpedToSource(dewarped!)
        XCTAssertEqual(back.x, sample.x, accuracy: 1e-6)
        XCTAssertEqual(back.y, sample.y, accuracy: 1e-6)
    }

    func testDewarpGuardRejectsWhenUnalteredPixelsAreBetter() {
        let lattice = identityLattice()
        let input = GeometryGuard.DewarpCandidateInput(
            isCurvedOrSpread: true,
            rawLineAngleSpreadDegrees: 3.5,
            dewarpedLineAngleSpreadDegrees: 3.6, // did not straighten
            ownSheetWordCenters: [GeometryGuard.NormalizedPoint(x: 0.5, y: 0.5)],
            lattice: lattice
        )
        let decision = GeometryGuard.evaluateDewarpGuard(input: input)
        XCTAssertFalse(decision.shouldApply)
        XCTAssertEqual(decision.reason, .unalteredPixelsBetter)
    }

    func testIndraGeometryProbeJSONParsingAndRevisionInvalidation() {
        let json = """
        {
          "fine_skew_degrees": -2.75,
          "line_angle_iqr_degrees": 1.15,
          "line_count": 32,
          "wide_line_count": 21,
          "vertical_probability": 0.02,
          "orient_argmax": 0
        }
        """.data(using: .utf8)!
        let parsed = GeometryGuard.PageGeometryEvidence.fromIndraProbeJSON(json)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.medianSkewDegrees ?? 0, -2.75, accuracy: 1e-6)
        XCTAssertEqual(parsed?.wideLineCount, 21)

        let k1 = GeometryGuard.GeometryRevisionKey(pageDigest: "abc", quarterTurnDegrees: 0, fineDeskewDegrees: -2.75)
        let k2 = GeometryGuard.GeometryRevisionKey(pageDigest: "abc", quarterTurnDegrees: 90, fineDeskewDegrees: -2.75)
        XCTAssertNotEqual(k1, k2, "User or review quarter-turn must invalidate dependent geometry key")
    }
}
