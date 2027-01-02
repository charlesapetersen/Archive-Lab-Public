import CoreGraphics
import Foundation
import ImageIO
import os
import ProcessorCore
import UniformTypeIdentifiers

/// Coordinates bounded fine-deskew (`Indra` geometry with Vision `ReadingCopy` fallback) and
/// opt-in curved/spread-only dewarp gating (`UVDoc` own-sheet word & unaltered-pixel guards)
/// (`W52.proc-local-selective-cascade-and-dewarp`, `LOCAL_MODEL_INTEGRATION.md` §1).
///
/// Strict invariants:
/// - EXIF orientation is normalized once before geometry analysis.
/// - Quarter-turn orientation (`0/90/180/270`) is kept separate from bounded fine-deskew (`1°...12°`).
/// - All transforms apply exclusively to derived reading/OCR copies; `Preservation/` originals are NEVER modified.
/// - Curved/spread-only dewarp stays OFF by default (respecting owner call 6, 2026-11-06) and, when enabled,
///   is gated by `GeometryGuard.evaluateDewarpGuard` (zero own-sheet words cut, zero lattice folds,
///   >=80% area retention, and unaltered-pixel comparison).
enum GuardedGeometryPipeline {
    private static let log = Logger(subsystem: "com.archivesuite.ArchiveProcessor", category: "GeometryGuard")
    private static let maxProbeLongEdge = 1600
    private static let maxProbeBytes = 12_000_000

    /// Opt-in flag for curved/spread-only UVDoc dewarp (off by default per owner 2026-11-06 call).
    static var guardedSpreadDewarpEnabled: Bool {
        UserDefaults.standard.bool(forKey: "guardedSpreadDewarpEnabled")
    }

    /// Outcome of evaluating geometry for a derived reading/OCR image.
    struct Outcome: Sendable {
        let fineDeskewDecision: GeometryGuard.FineDeskewDecision
        let fineDeskewTransform: GeometryGuard.FineDeskewTransform?
        let dewarpDecision: GeometryGuard.DewarpGuardDecision?
        let revisionKey: GeometryGuard.GeometryRevisionKey
        /// Guaranteed `true`: derived transforms never write to `Preservation/` or source files.
        let preservationUntouched: Bool
    }

    private nonisolated static func encodeProbeJPEG(_ image: CGImage) -> Data? {
        let small = ReadingCopy.downscaled(image, longSide: maxProbeLongEdge) ?? image
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, small, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest), out.length > 0, out.length <= maxProbeBytes else {
            return nil
        }
        return out as Data
    }

    /// Probes page geometry using Full Indra 1.2's `/v1/geometry-probe` when installed,
    /// falling back to Vision `ReadingCopy` line-slope measurement when Indra is unavailable.
    static func probeGeometry(
        image: CGImage,
        orientationDisagreement: Bool = false,
        ambiguousBorder: Bool = false
    ) async throws -> GeometryGuard.PageGeometryEvidence {
        try Task.checkCancellation()
        if LocalModelSupervisor.isInstalled(ManagedOCRModel.indraFull12.model),
           let jpeg = encodeProbeJPEG(image) {
            do {
                let data = try await LocalModelSupervisor.serving.probeGeometry(
                    ManagedOCRModel.indraFull12.model,
                    image: jpeg,
                    timeout: 20
                )
                try Task.checkCancellation()
                if let parsed = GeometryGuard.PageGeometryEvidence.fromIndraProbeJSON(
                    data,
                    orientationDisagreement: orientationDisagreement,
                    ambiguousBorder: ambiguousBorder
                ) {
                    return parsed
                }
            } catch {
                if Task.isCancelled || error is CancellationError
                    || (error as? LocalModelSupervisor.Failure) == .stopped {
                    throw CancellationError()
                }
                log.debug("Indra geometry probe unavailable; falling back to Vision line-angle: \(error.localizedDescription, privacy: .private)")
            }
        }

        // A child inherits cancellation before it starts the off-main-thread Vision request.
        return try await withThrowingTaskGroup(of: GeometryGuard.PageGeometryEvidence.self) { group in
            group.addTask(priority: .utility) {
                try Task.checkCancellation()
                let (angle, lineCount, wideLineCount, spread) = ReadingCopy.lineAngleMetrics(of: image)
                try Task.checkCancellation()
                return GeometryGuard.PageGeometryEvidence(
                    source: .visionFallback,
                    medianSkewDegrees: angle,
                    lineAngleSpreadDegrees: spread,
                    lineCount: lineCount,
                    wideLineCount: wideLineCount,
                    verticalProbability: 0,
                    orientArgmax: 0,
                    orientationDisagreement: orientationDisagreement,
                    ambiguousBorder: ambiguousBorder
                )
            }
            guard let evidence = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return evidence
        }
    }

    /// Evaluates bounded fine-deskew (and optional curved/spread-only dewarp candidate) for a derived image,
    /// returning the decision, exact invertible coordinate transform, and invalidation key.
    static func evaluate(
        image: CGImage,
        pageDigest: String,
        quarterTurnDegrees: Int = 0,
        orientationDisagreement: Bool = false,
        ambiguousBorder: Bool = false,
        dewarpCandidate: GeometryGuard.DewarpCandidateInput? = nil
    ) async throws -> Outcome {
        let evidence = try await probeGeometry(
            image: image,
            orientationDisagreement: orientationDisagreement,
            ambiguousBorder: ambiguousBorder
        )
        let deskew = GeometryGuard.evaluateFineDeskew(evidence: evidence)
        let transform: GeometryGuard.FineDeskewTransform? = deskew.appliedDegrees.map {
            GeometryGuard.FineDeskewTransform(srcWidth: image.width, srcHeight: image.height, degrees: $0)
        }

        var dewarpDecision: GeometryGuard.DewarpGuardDecision?
        if guardedSpreadDewarpEnabled, let candidate = dewarpCandidate {
            dewarpDecision = GeometryGuard.evaluateDewarpGuard(input: candidate)
        }

        let appliedDewarp = dewarpDecision?.shouldApply ?? false
        let revKey = GeometryGuard.GeometryRevisionKey(
            pageDigest: pageDigest,
            exifNormalized: true,
            quarterTurnDegrees: quarterTurnDegrees,
            fineDeskewDegrees: deskew.appliedDegrees,
            dewarpApplied: appliedDewarp
        )

        log.debug(
            "geometry-guard src=\(evidence.source.rawValue, privacy: .public) deskew=\(deskew.reason.rawValue, privacy: .public) deg=\(deskew.appliedDegrees ?? 0) dewarp=\(dewarpDecision?.reason.rawValue ?? "off", privacy: .public)"
        )

        return Outcome(
            fineDeskewDecision: deskew,
            fineDeskewTransform: transform,
            dewarpDecision: dewarpDecision,
            revisionKey: revKey,
            preservationUntouched: true
        )
    }
}
