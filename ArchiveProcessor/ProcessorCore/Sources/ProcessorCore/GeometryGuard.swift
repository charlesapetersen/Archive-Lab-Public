import Foundation

/// Guarded fine-deskew (Indra geometry / Vision fallback) and curved/spread-only dewarp (UVDoc)
/// policy, coordinate transforms, and Preservation invariants
/// (`W52.proc-local-selective-cascade-and-dewarp`, `LOCAL_MODEL_INTEGRATION.md` §1, `dewarp-guard.md`).
///
/// Key guarantees:
/// 1. Quarter-turn orientation (`0/90/180/270`) is strictly separated from bounded fine-deskew (`1°...12°`).
/// 2. Orientation disagreement, vertical-text class, low-text pages, or excessive skew preserve source geometry.
/// 3. Curved/spread-only dewarp (`UVDoc`) is bypassed on flat loose sheets and gated behind:
///    (a) own-sheet word-preservation guard (zero own-sheet words outside the lattice),
///    (b) lattice fold/area-retention guard (zero folded cells, >= 80% covered area), and
///    (c) unaltered-pixel comparison (straightness improvement with no word/placement loss).
/// 4. Exact invertible coordinate transforms map derived pixels back to EXIF-normalized source space.
/// 5. `Preservation/` originals are NEVER modified; transforms apply only to derived reading/OCR copies.
public enum GeometryGuard {

    /// Normalized 2D point in `[0, 1] x [0, 1]` with top-left origin (`y` down, matching image/bench coordinates).
    public struct NormalizedPoint: Codable, Equatable, Hashable, Sendable {
        public let x: Double
        public let y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    /// Geometry evidence returned by Indra's `/v1/geometry-probe` (or Vision `ReadingCopy` fallback).
    public struct PageGeometryEvidence: Codable, Equatable, Sendable {
        public enum Source: String, Codable, Equatable, Sendable {
            case indraGeometry = "indra-geometry"
            case visionFallback = "vision-fallback"
        }

        public let source: Source
        /// Median line slope in degrees (y-down: positive means lines fall to the right).
        public let medianSkewDegrees: Double?
        /// Interquartile range (IQR) of line slopes in degrees; proxy for page curvature/fanning.
        public let lineAngleSpreadDegrees: Double?
        /// Total detected lines on the page.
        public let lineCount: Int
        /// Lines at least 25% of page width used for reliable slope estimation.
        public let wideLineCount: Int
        /// `orient.onnx` vertical-text class probability (0...1).
        public let verticalProbability: Double
        /// `orient.onnx` argmax class (4 = vertical text).
        public let orientArgmax: Int
        /// True when quarter-turn voters disagreed (must preserve source geometry for review).
        public let orientationDisagreement: Bool
        /// True when page border/background is ambiguous or heavily clipped.
        public let ambiguousBorder: Bool

        public init(
            source: Source,
            medianSkewDegrees: Double?,
            lineAngleSpreadDegrees: Double? = nil,
            lineCount: Int,
            wideLineCount: Int,
            verticalProbability: Double = 0,
            orientArgmax: Int = 0,
            orientationDisagreement: Bool = false,
            ambiguousBorder: Bool = false
        ) {
            self.source = source
            self.medianSkewDegrees = medianSkewDegrees
            self.lineAngleSpreadDegrees = lineAngleSpreadDegrees
            self.lineCount = max(0, lineCount)
            self.wideLineCount = max(0, wideLineCount)
            self.verticalProbability = min(1, max(0, verticalProbability))
            self.orientArgmax = orientArgmax
            self.orientationDisagreement = orientationDisagreement
            self.ambiguousBorder = ambiguousBorder
        }

        /// Parses the JSON dictionary returned by `LocalModelWorker.py` `/v1/geometry-probe`.
        public static func fromIndraProbeJSON(
            _ data: Data,
            orientationDisagreement: Bool = false,
            ambiguousBorder: Bool = false
        ) -> PageGeometryEvidence? {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let skew = obj["fine_skew_degrees"] as? Double
            let spread = obj["line_angle_iqr_degrees"] as? Double
            let lineCount = (obj["line_count"] as? NSNumber)?.intValue ?? 0
            let wideLineCount = (obj["wide_line_count"] as? NSNumber)?.intValue ?? 0
            let vertProb = (obj["vertical_probability"] as? NSNumber)?.doubleValue ?? 0.0
            let orientArgmax = (obj["orient_argmax"] as? NSNumber)?.intValue ?? 0
            return PageGeometryEvidence(
                source: .indraGeometry,
                medianSkewDegrees: skew,
                lineAngleSpreadDegrees: spread,
                lineCount: lineCount,
                wideLineCount: wideLineCount,
                verticalProbability: vertProb,
                orientArgmax: orientArgmax,
                orientationDisagreement: orientationDisagreement,
                ambiguousBorder: ambiguousBorder
            )
        }
    }

    /// Bounds and guard thresholds for fine-deskew (`LOCAL_MODEL_INTEGRATION.md` §1, `ReadingCopy`).
    public struct FineDeskewConfig: Codable, Equatable, Sendable {
        /// Minimum absolute skew angle to apply fine-deskew (`place-geom-real5.md`: 1.0°).
        public var minAngleDegrees: Double
        /// Maximum absolute skew angle permitted for automatic fine-deskew. Larger angles point to
        /// quarter-turn error or manual review, never silent large rotation.
        public var maxAngleDegrees: Double
        /// Minimum total lines and wide lines required before rotating.
        public var minLineCount: Int
        public var minWideLineCount: Int
        /// Vertical-text probability above which fine-deskew abstains.
        public var maxVerticalProbability: Double

        public static let standard = FineDeskewConfig(
            minAngleDegrees: 1.0,
            maxAngleDegrees: 12.0,
            minLineCount: 3,
            minWideLineCount: 2,
            maxVerticalProbability: 0.50
        )

        public init(
            minAngleDegrees: Double = 1.0,
            maxAngleDegrees: Double = 12.0,
            minLineCount: Int = 3,
            minWideLineCount: Int = 2,
            maxVerticalProbability: Double = 0.50
        ) {
            self.minAngleDegrees = minAngleDegrees
            self.maxAngleDegrees = maxAngleDegrees
            self.minLineCount = minLineCount
            self.minWideLineCount = minWideLineCount
            self.maxVerticalProbability = maxVerticalProbability
        }
    }

    public enum FineDeskewReason: String, Codable, Equatable, Sendable {
        case applied
        case alreadyLevel = "already-level"
        case noAngleMeasured = "no-angle-measured"
        case orientationDisagreement = "orientation-disagreement"
        case verticalText = "vertical-text"
        case lowText = "low-text"
        case ambiguousBorder = "ambiguous-border"
        case exceedsFineDeskewBound = "exceeds-fine-deskew-bound"
    }

    public struct FineDeskewDecision: Codable, Equatable, Sendable {
        public let shouldApply: Bool
        /// Bounded deskew angle in degrees when `shouldApply` is true; `nil` otherwise.
        public let appliedDegrees: Double?
        public let measuredDegrees: Double?
        public let reason: FineDeskewReason
        public let source: PageGeometryEvidence.Source
        /// Always `true`: fine-deskew applies only to derived copies, never `Preservation/` originals.
        public let preservesOriginals: Bool

        public init(
            shouldApply: Bool,
            appliedDegrees: Double?,
            measuredDegrees: Double?,
            reason: FineDeskewReason,
            source: PageGeometryEvidence.Source
        ) {
            self.shouldApply = shouldApply
            self.appliedDegrees = appliedDegrees
            self.measuredDegrees = measuredDegrees
            self.reason = reason
            self.source = source
            self.preservesOriginals = true
        }
    }

    /// Evaluates whether bounded fine-deskew should be applied to a derived reading/OCR image.
    public static func evaluateFineDeskew(
        evidence: PageGeometryEvidence,
        config: FineDeskewConfig = .standard
    ) -> FineDeskewDecision {
        if evidence.orientationDisagreement {
            return FineDeskewDecision(
                shouldApply: false, appliedDegrees: nil, measuredDegrees: evidence.medianSkewDegrees,
                reason: .orientationDisagreement, source: evidence.source
            )
        }
        if evidence.orientArgmax == 4 || evidence.verticalProbability >= config.maxVerticalProbability {
            return FineDeskewDecision(
                shouldApply: false, appliedDegrees: nil, measuredDegrees: evidence.medianSkewDegrees,
                reason: .verticalText, source: evidence.source
            )
        }
        if evidence.ambiguousBorder {
            return FineDeskewDecision(
                shouldApply: false, appliedDegrees: nil, measuredDegrees: evidence.medianSkewDegrees,
                reason: .ambiguousBorder, source: evidence.source
            )
        }
        if evidence.lineCount < config.minLineCount || evidence.wideLineCount < config.minWideLineCount {
            return FineDeskewDecision(
                shouldApply: false, appliedDegrees: nil, measuredDegrees: evidence.medianSkewDegrees,
                reason: .lowText, source: evidence.source
            )
        }
        guard let angle = evidence.medianSkewDegrees, angle.isFinite else {
            return FineDeskewDecision(
                shouldApply: false, appliedDegrees: nil, measuredDegrees: nil,
                reason: .noAngleMeasured, source: evidence.source
            )
        }
        let absAngle = abs(angle)
        if absAngle < config.minAngleDegrees {
            return FineDeskewDecision(
                shouldApply: false, appliedDegrees: nil, measuredDegrees: angle,
                reason: .alreadyLevel, source: evidence.source
            )
        }
        if absAngle > config.maxAngleDegrees {
            return FineDeskewDecision(
                shouldApply: false, appliedDegrees: nil, measuredDegrees: angle,
                reason: .exceedsFineDeskewBound, source: evidence.source
            )
        }
        return FineDeskewDecision(
            shouldApply: true, appliedDegrees: angle, measuredDegrees: angle,
            reason: .applied, source: evidence.source
        )
    }

    /// Exact invertible coordinate transform between EXIF-normalized source pixels and the
    /// expanded, non-cropping fine-deskewed canvas produced by `ReadingCopy.straightened(_:by:)`.
    ///
    /// Convention (y-down pixel coordinates):
    /// - A positive `degrees` means lines slope downward to the right.
    /// - Deskewing rotates the image counter-clockwise in y-down space (angle `-t` where `t = degrees * pi / 180`),
    ///   which matches `ReadingCopy.straightened`'s `+t` rotation in CoreGraphics y-up space.
    /// - The output canvas `(dstWidth, dstHeight)` holds the entire rotated rectangle with **zero crop loss**.
    public struct FineDeskewTransform: Codable, Equatable, Sendable {
        public let srcWidth: Int
        public let srcHeight: Int
        public let dstWidth: Int
        public let dstHeight: Int
        public let degrees: Double

        public init(srcWidth: Int, srcHeight: Int, degrees: Double) {
            self.srcWidth = max(1, srcWidth)
            self.srcHeight = max(1, srcHeight)
            self.degrees = degrees
            let t = degrees * .pi / 180.0
            let c = abs(cos(t))
            let s = abs(sin(t))
            let w = Double(self.srcWidth)
            let h = Double(self.srcHeight)
            self.dstWidth = max(1, Int((w * c + h * s).rounded(.up)))
            self.dstHeight = max(1, Int((w * s + h * c).rounded(.up)))
        }

        /// Maps a normalized source point `(u, v)` in `[0, 1]^2` (y-down) to normalized deskewed canvas coordinates.
        public func sourceToDeskewed(_ point: NormalizedPoint) -> NormalizedPoint {
            let sx = point.x * Double(srcWidth) - Double(srcWidth) / 2.0
            let sy = point.y * Double(srcHeight) - Double(srcHeight) / 2.0
            let t = degrees * .pi / 180.0
            let ct = cos(t)
            let st = sin(t)
            // Counter-clockwise by `t` in y-down coordinates:
            // x' =  x cos(t) + y sin(t)
            // y' = -x sin(t) + y cos(t)
            let dx = sx * ct + sy * st + Double(dstWidth) / 2.0
            let dy = -sx * st + sy * ct + Double(dstHeight) / 2.0
            return NormalizedPoint(x: dx / Double(dstWidth), y: dy / Double(dstHeight))
        }

        /// Maps a normalized deskewed point `(x, y)` in `[0, 1]^2` (y-down) back to EXIF-normalized source coordinates.
        public func deskewedToSource(_ point: NormalizedPoint) -> NormalizedPoint {
            let dx = point.x * Double(dstWidth) - Double(dstWidth) / 2.0
            let dy = point.y * Double(dstHeight) - Double(dstHeight) / 2.0
            let t = degrees * .pi / 180.0
            let ct = cos(t)
            let st = sin(t)
            // Inverse rotation (clockwise by `t` in y-down coordinates):
            // x = x' cos(t) - y' sin(t)
            // y = x' sin(t) + y' cos(t)
            let sx = dx * ct - dy * st + Double(srcWidth) / 2.0
            let sy = dx * st + dy * ct + Double(srcHeight) / 2.0
            return NormalizedPoint(x: sx / Double(srcWidth), y: sy / Double(srcHeight))
        }
    }

    // MARK: - Curved / Spread-Only Dewarp Guard (UVDoc)

    /// UVDoc-compatible `(rows x cols)` backward sampling lattice mapping dewarped output grid points
    /// into EXIF-normalized source coordinates `[0, 1] x [0, 1]` (y-down).
    public struct DewarpLattice: Codable, Equatable, Sendable {
        public let rows: Int
        public let cols: Int
        /// Row-major array of length `rows * cols`, each entry giving the source `(u, v)` coordinate.
        public let points: [NormalizedPoint]

        public init?(rows: Int, cols: Int, points: [NormalizedPoint]) {
            guard rows >= 2, cols >= 2, points.count == rows * cols else { return nil }
            self.rows = rows
            self.cols = cols
            self.points = points
        }

        public func point(row: Int, col: Int) -> NormalizedPoint {
            points[row * cols + col]
        }

        /// Bilinearly maps a normalized dewarped point `(x, y)` in `[0, 1]^2` back to source `(u, v)`.
        public func dewarpedToSource(_ p: NormalizedPoint) -> NormalizedPoint {
            let gx = min(1.0, max(0.0, p.x)) * Double(cols - 1)
            let gy = min(1.0, max(0.0, p.y)) * Double(rows - 1)
            let c0 = min(cols - 2, max(0, Int(floor(gx))))
            let r0 = min(rows - 2, max(0, Int(floor(gy))))
            let fx = gx - Double(c0)
            let fy = gy - Double(r0)

            let p00 = point(row: r0, col: c0)
            let p10 = point(row: r0, col: c0 + 1)
            let p01 = point(row: r0 + 1, col: c0)
            let p11 = point(row: r0 + 1, col: c0 + 1)

            let u = (1 - fx) * (1 - fy) * p00.x
                + fx * (1 - fy) * p10.x
                + (1 - fx) * fy * p01.x
                + fx * fy * p11.x
            let v = (1 - fx) * (1 - fy) * p00.y
                + fx * (1 - fy) * p10.y
                + (1 - fx) * fy * p01.y
                + fx * fy * p11.y
            return NormalizedPoint(x: u, y: v)
        }

        /// Returns true when `sourcePoint` falls inside at least one non-degenerate lattice cell
        /// (exact Swift port of `dewarp-guard.md` §2 `covered` rule).
        public func covers(sourcePoint p: NormalizedPoint) -> Bool {
            for r in 0..<(rows - 1) {
                for c in 0..<(cols - 1) {
                    let a = point(row: r, col: c)
                    let b = point(row: r, col: c + 1)
                    let d = point(row: r + 1, col: c + 1)
                    let e = point(row: r + 1, col: c)
                    if Self.pointInTriangle(p, a, b, d) || Self.pointInTriangle(p, a, d, e) {
                        return true
                    }
                }
            }
            return false
        }

        /// Counts folded/inverted lattice cells using the exact bilinear Jacobian at all four corners
        /// of each cell, and computes the total covered source area fraction (clamped to `[0, 1]`).
        ///
        /// Because the Jacobian `J(s, t) = det([dP/ds, dP/dt])` of a bilinear cell `P(s, t)` is bilinear
        /// in `(s, t)`, its minimum over `[0, 1]^2` is attained at one of the four corners. Requiring
        /// `J > 1e-12` at all four corners is therefore both necessary and sufficient for an orientation-
        /// preserving, fold-free bilinear warp across the entire cell.
        public func qualityMetrics() -> (foldedCells: Int, coveredArea: Double) {
            var folded = 0
            var totalArea = 0.0
            for r in 0..<(rows - 1) {
                for c in 0..<(cols - 1) {
                    let a = point(row: r, col: c)         // (s=0, t=0)
                    let b = point(row: r, col: c + 1)     // (s=1, t=0)
                    let d = point(row: r + 1, col: c + 1) // (s=1, t=1)
                    let e = point(row: r + 1, col: c)     // (s=0, t=1)

                    let j00 = Self.bilinearJacobian(s: 0, t: 0, a: a, b: b, e: e, d: d)
                    let j10 = Self.bilinearJacobian(s: 1, t: 0, a: a, b: b, e: e, d: d)
                    let j01 = Self.bilinearJacobian(s: 0, t: 1, a: a, b: b, e: e, d: d)
                    let j11 = Self.bilinearJacobian(s: 1, t: 1, a: a, b: b, e: e, d: d)

                    if [j00, j10, j01, j11].contains(where: { !$0.isFinite || $0 <= 1e-12 }) {
                        folded += 1
                    } else {
                        let corners = [a, b, d, e]
                        if corners.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) {
                            totalArea += 0.25 * (j00 + j10 + j01 + j11)
                        } else {
                            totalArea += Self.areaInsideSource(corners)
                        }
                    }
                }
            }
            return (folded, min(1.0, max(0.0, totalArea)))
        }

        /// Clips a convex, fold-free cell against the four source edges before measuring coverage.
        private static func areaInsideSource(_ corners: [NormalizedPoint]) -> Double {
            var polygon = corners
            let edges: [(NormalizedPoint) -> Double] = [
                { $0.x }, { 1 - $0.x }, { $0.y }, { 1 - $0.y },
            ]
            for distance in edges {
                guard var previous = polygon.last else { return 0 }
                var clipped: [NormalizedPoint] = []
                for current in polygon {
                    let before = distance(previous)
                    let after = distance(current)
                    if (before >= 0) != (after >= 0) {
                        let fraction = before / (before - after)
                        clipped.append(NormalizedPoint(
                            x: previous.x + fraction * (current.x - previous.x),
                            y: previous.y + fraction * (current.y - previous.y)
                        ))
                    }
                    if after >= 0 { clipped.append(current) }
                    previous = current
                }
                polygon = clipped
            }
            guard var previous = polygon.last else { return 0 }
            var twiceArea = 0.0
            for point in polygon {
                twiceArea += previous.x * point.y - previous.y * point.x
                previous = point
            }
            return abs(twiceArea) * 0.5
        }

        /// Maps a source point `(u, v)` into normalized dewarped coordinates `(x, y)` if covered,
        /// by inverting the exact bilinear mapping used by `dewarpedToSource(_:)` via 2D Newton-Raphson.
        public func sourceToDewarped(_ p: NormalizedPoint) -> NormalizedPoint? {
            for r in 0..<(rows - 1) {
                for c in 0..<(cols - 1) {
                    let a = point(row: r, col: c)         // (0, 0)
                    let b = point(row: r, col: c + 1)     // (1, 0)
                    let d = point(row: r + 1, col: c + 1) // (1, 1)
                    let e = point(row: r + 1, col: c)     // (0, 1)

                    // Quick AABB rejection before Newton solve.
                    let minX = min(min(a.x, b.x), min(d.x, e.x)) - 1e-6
                    let maxX = max(max(a.x, b.x), max(d.x, e.x)) + 1e-6
                    let minY = min(min(a.y, b.y), min(d.y, e.y)) - 1e-6
                    let maxY = max(max(a.y, b.y), max(d.y, e.y)) + 1e-6
                    guard p.x >= minX, p.x <= maxX, p.y >= minY, p.y <= maxY else { continue }

                    if let (s, t) = Self.invertBilinear(target: p, a: a, b: b, e: e, d: d) {
                        let gx = (Double(c) + s) / Double(cols - 1)
                        let gy = (Double(r) + t) / Double(rows - 1)
                        return NormalizedPoint(x: gx, y: gy)
                    }
                }
            }
            return nil
        }

        private static func bilinearJacobian(
            s: Double, t: Double,
            a: NormalizedPoint, b: NormalizedPoint, e: NormalizedPoint, d: NormalizedPoint
        ) -> Double {
            let dsdx = (1 - t) * (b.x - a.x) + t * (d.x - e.x)
            let dsdy = (1 - t) * (b.y - a.y) + t * (d.y - e.y)
            let dtdx = (1 - s) * (e.x - a.x) + s * (d.x - b.x)
            let dtdy = (1 - s) * (e.y - a.y) + s * (d.y - b.y)
            return dsdx * dtdy - dsdy * dtdx
        }

        /// Inverts `P(s, t) = (1-s)(1-t)a + s(1-t)b + (1-s)t e + s t d = target` for `(s, t) in [0, 1]^2`.
        private static func invertBilinear(
            target: NormalizedPoint,
            a: NormalizedPoint, b: NormalizedPoint, e: NormalizedPoint, d: NormalizedPoint
        ) -> (Double, Double)? {
            var s = 0.5
            var t = 0.5
            for _ in 0..<12 {
                let px = (1 - s) * (1 - t) * a.x + s * (1 - t) * b.x + (1 - s) * t * e.x + s * t * d.x
                let py = (1 - s) * (1 - t) * a.y + s * (1 - t) * b.y + (1 - s) * t * e.y + s * t * d.y
                let rx = px - target.x
                let ry = py - target.y
                if max(abs(rx), abs(ry)) < 1e-11 {
                    break
                }
                let dsdx = (1 - t) * (b.x - a.x) + t * (d.x - e.x)
                let dsdy = (1 - t) * (b.y - a.y) + t * (d.y - e.y)
                let dtdx = (1 - s) * (e.x - a.x) + s * (d.x - b.x)
                let dtdy = (1 - s) * (e.y - a.y) + s * (d.y - b.y)
                let det = dsdx * dtdy - dsdy * dtdx
                guard abs(det) > 1e-12 else { return nil }
                s -= (dtdy * rx - dtdx * ry) / det
                t -= (-dsdy * rx + dsdx * ry) / det
            }
            let eps = 1e-6
            guard s >= -eps, s <= 1.0 + eps, t >= -eps, t <= 1.0 + eps else { return nil }
            let cs = min(1.0, max(0.0, s))
            let ct = min(1.0, max(0.0, t))
            let fx = (1 - cs) * (1 - ct) * a.x + cs * (1 - ct) * b.x + (1 - cs) * ct * e.x + cs * ct * d.x
            let fy = (1 - cs) * (1 - ct) * a.y + cs * (1 - ct) * b.y + (1 - cs) * ct * e.y + cs * ct * d.y
            guard max(abs(fx - target.x), abs(fy - target.y)) < 1e-6 else { return nil }
            return (cs, ct)
        }

        private static func cross(_ o: NormalizedPoint, _ a: NormalizedPoint, _ b: NormalizedPoint) -> Double {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }

        private static func barycentric(
            _ p: NormalizedPoint,
            _ a: NormalizedPoint,
            _ b: NormalizedPoint,
            _ c: NormalizedPoint
        ) -> (Double, Double, Double)? {
            let denom = cross(a, b, c)
            guard abs(denom) > 1e-12 else { return nil }
            let w0 = cross(p, b, c) / denom
            let w1 = cross(a, p, c) / denom
            let w2 = 1.0 - w0 - w1
            let eps = -1e-9
            guard w0 >= eps, w1 >= eps, w2 >= eps else { return nil }
            return (w0, w1, w2)
        }

        private static func pointInTriangle(
            _ p: NormalizedPoint,
            _ a: NormalizedPoint,
            _ b: NormalizedPoint,
            _ c: NormalizedPoint
        ) -> Bool {
            barycentric(p, a, b, c) != nil
        }
    }

    public struct DewarpGuardConfig: Codable, Equatable, Sendable {
        /// Minimum line-angle IQR (degrees) to treat an unlabelled page as curved/spread.
        public var minCurvatureSpreadDegrees: Double
        /// Maximum permitted own-sheet word centers falling outside UVDoc's lattice (`dewarp-guard.md`: 0).
        public var maxOwnSheetWordsLost: Int
        /// Maximum permitted folded lattice cells (0).
        public var maxFoldedCells: Int
        /// Minimum source area fraction retained by the lattice (prevents silent cropping).
        public var minCoveredAreaRatio: Double
        /// Minimum reduction in line-angle spread (unaltered-pixel comparison) when post-dewarp spread is measured.
        public var minStraightnessImprovementDegrees: Double

        public static let standard = DewarpGuardConfig(
            minCurvatureSpreadDegrees: 2.0,
            maxOwnSheetWordsLost: 0,
            maxFoldedCells: 0,
            minCoveredAreaRatio: 0.80,
            minStraightnessImprovementDegrees: 0.25
        )

        public init(
            minCurvatureSpreadDegrees: Double = 2.0,
            maxOwnSheetWordsLost: Int = 0,
            maxFoldedCells: Int = 0,
            minCoveredAreaRatio: Double = 0.80,
            minStraightnessImprovementDegrees: Double = 0.25
        ) {
            self.minCurvatureSpreadDegrees = minCurvatureSpreadDegrees
            self.maxOwnSheetWordsLost = maxOwnSheetWordsLost
            self.maxFoldedCells = maxFoldedCells
            self.minCoveredAreaRatio = minCoveredAreaRatio
            self.minStraightnessImprovementDegrees = minStraightnessImprovementDegrees
        }
    }

    /// Per-page inputs for curved/spread-only UVDoc dewarp gating.
    public struct DewarpCandidateInput: Codable, Equatable, Sendable {
        /// Whether the page is classified as a curved/bound page or two-page spread.
        public let isCurvedOrSpread: Bool
        /// Line-angle IQR on the unaltered source pixels (degrees).
        public let rawLineAngleSpreadDegrees: Double?
        /// Line-angle IQR on the dewarped candidate pixels (degrees), for unaltered-pixel comparison.
        public let dewarpedLineAngleSpreadDegrees: Double?
        /// Normalized own-sheet word centers on the unaltered source image (inside document quad or kept lines).
        public let ownSheetWordCenters: [NormalizedPoint]
        /// UVDoc backward sampling lattice.
        public let lattice: DewarpLattice
        /// Word count on unaltered source vs dewarped candidate, when compared.
        public let rawWordCount: Int?
        public let dewarpedWordCount: Int?

        public init(
            isCurvedOrSpread: Bool,
            rawLineAngleSpreadDegrees: Double?,
            dewarpedLineAngleSpreadDegrees: Double? = nil,
            ownSheetWordCenters: [NormalizedPoint],
            lattice: DewarpLattice,
            rawWordCount: Int? = nil,
            dewarpedWordCount: Int? = nil
        ) {
            self.isCurvedOrSpread = isCurvedOrSpread
            self.rawLineAngleSpreadDegrees = rawLineAngleSpreadDegrees
            self.dewarpedLineAngleSpreadDegrees = dewarpedLineAngleSpreadDegrees
            self.ownSheetWordCenters = ownSheetWordCenters
            self.lattice = lattice
            self.rawWordCount = rawWordCount
            self.dewarpedWordCount = dewarpedWordCount
        }
    }

    public enum DewarpGuardReason: String, Codable, Equatable, Sendable {
        case passed
        case flatPageSkipped = "flat-page-skipped"
        case insufficientEvidence = "insufficient-evidence"
        case latticeFolded = "lattice-folded"
        case excessiveCropLoss = "excessive-crop-loss"
        case ownSheetWordsCut = "own-sheet-words-cut"
        case unalteredPixelsBetter = "unaltered-pixels-better"
    }

    public struct DewarpGuardDecision: Codable, Equatable, Sendable {
        public let shouldApply: Bool
        public let reason: DewarpGuardReason
        public let ownSheetWordsChecked: Int
        public let ownSheetWordsLost: Int
        public let foldedCells: Int
        public let coveredAreaRatio: Double
        /// Always `true`: dewarp applies only to derived copies, never `Preservation/` originals.
        public let preservesOriginals: Bool

        public init(
            shouldApply: Bool,
            reason: DewarpGuardReason,
            ownSheetWordsChecked: Int,
            ownSheetWordsLost: Int,
            foldedCells: Int,
            coveredAreaRatio: Double
        ) {
            self.shouldApply = shouldApply
            self.reason = reason
            self.ownSheetWordsChecked = ownSheetWordsChecked
            self.ownSheetWordsLost = ownSheetWordsLost
            self.foldedCells = foldedCells
            self.coveredAreaRatio = round(coveredAreaRatio * 10_000) / 10_000
            self.preservesOriginals = true
        }
    }

    /// Evaluates curved/spread-only UVDoc dewarp behind crop, placement, and unaltered-pixel guards.
    public static func evaluateDewarpGuard(
        input: DewarpCandidateInput,
        config: DewarpGuardConfig = .standard
    ) -> DewarpGuardDecision {
        let metrics = input.lattice.qualityMetrics()

        // 1. Curved/spread-only gate (`dewarp-guard.md`: flat loose sheets gain nothing from UVDoc).
        let spreadTrigger = (input.rawLineAngleSpreadDegrees ?? 0) >= config.minCurvatureSpreadDegrees
        guard input.isCurvedOrSpread || spreadTrigger else {
            return DewarpGuardDecision(
                shouldApply: false,
                reason: .flatPageSkipped,
                ownSheetWordsChecked: input.ownSheetWordCenters.count,
                ownSheetWordsLost: 0,
                foldedCells: metrics.foldedCells,
                coveredAreaRatio: metrics.coveredArea
            )
        }

        // 2. Require explicit own-sheet word coverage and unaltered-pixel comparison measurements.
        //    Missing evidence must never approve a dewarped copy; preserve raw pixels instead.
        guard !input.ownSheetWordCenters.isEmpty,
              let rawSpread = input.rawLineAngleSpreadDegrees, rawSpread.isFinite,
              let postSpread = input.dewarpedLineAngleSpreadDegrees, postSpread.isFinite else {
            return DewarpGuardDecision(
                shouldApply: false,
                reason: .insufficientEvidence,
                ownSheetWordsChecked: input.ownSheetWordCenters.count,
                ownSheetWordsLost: 0,
                foldedCells: metrics.foldedCells,
                coveredAreaRatio: metrics.coveredArea
            )
        }

        // 3. Lattice fold sanity (prevents DocRes-style folded lattices).
        if metrics.foldedCells > config.maxFoldedCells {
            return DewarpGuardDecision(
                shouldApply: false,
                reason: .latticeFolded,
                ownSheetWordsChecked: input.ownSheetWordCenters.count,
                ownSheetWordsLost: 0,
                foldedCells: metrics.foldedCells,
                coveredAreaRatio: metrics.coveredArea
            )
        }

        // 4. Crop/area-retention guard.
        if metrics.coveredArea < config.minCoveredAreaRatio {
            return DewarpGuardDecision(
                shouldApply: false,
                reason: .excessiveCropLoss,
                ownSheetWordsChecked: input.ownSheetWordCenters.count,
                ownSheetWordsLost: 0,
                foldedCells: metrics.foldedCells,
                coveredAreaRatio: metrics.coveredArea
            )
        }

        // 5. Own-sheet word preservation guard (`dewarp-guard.md` §3).
        var lost = 0
        for pt in input.ownSheetWordCenters {
            if !input.lattice.covers(sourcePoint: pt) {
                lost += 1
            }
        }
        if lost > config.maxOwnSheetWordsLost {
            return DewarpGuardDecision(
                shouldApply: false,
                reason: .ownSheetWordsCut,
                ownSheetWordsChecked: input.ownSheetWordCenters.count,
                ownSheetWordsLost: lost,
                foldedCells: metrics.foldedCells,
                coveredAreaRatio: metrics.coveredArea
            )
        }

        // 6. Unaltered-pixel comparison: dewarped copy must measurably straighten lines
        //    and must not drop more than 5% of raw words when OCR word counts are compared.
        if (rawSpread - postSpread) < config.minStraightnessImprovementDegrees {
            return DewarpGuardDecision(
                shouldApply: false,
                reason: .unalteredPixelsBetter,
                ownSheetWordsChecked: input.ownSheetWordCenters.count,
                ownSheetWordsLost: lost,
                foldedCells: metrics.foldedCells,
                coveredAreaRatio: metrics.coveredArea
            )
        }
        if let rawWords = input.rawWordCount, rawWords >= 10,
           let postWords = input.dewarpedWordCount,
           Double(postWords) < Double(rawWords) * 0.95 {
            return DewarpGuardDecision(
                shouldApply: false,
                reason: .unalteredPixelsBetter,
                ownSheetWordsChecked: input.ownSheetWordCenters.count,
                ownSheetWordsLost: lost,
                foldedCells: metrics.foldedCells,
                coveredAreaRatio: metrics.coveredArea
            )
        }

        return DewarpGuardDecision(
            shouldApply: true,
            reason: .passed,
            ownSheetWordsChecked: input.ownSheetWordCenters.count,
            ownSheetWordsLost: lost,
            foldedCells: metrics.foldedCells,
            coveredAreaRatio: metrics.coveredArea
        )
    }

    /// Cache/invalidation key ensuring user or review turns invalidate dependent crops, text,
    /// and geometry, and that a second reader receives the agreed pixels without turning them again.
    public struct GeometryRevisionKey: Codable, Equatable, Hashable, Sendable {
        public let pageDigest: String
        public let exifNormalized: Bool
        public let quarterTurnDegrees: Int
        public let fineDeskewTenthsOfDegree: Int
        public let dewarpApplied: Bool

        public init(
            pageDigest: String,
            exifNormalized: Bool = true,
            quarterTurnDegrees: Int = 0,
            fineDeskewDegrees: Double? = nil,
            dewarpApplied: Bool = false
        ) {
            self.pageDigest = pageDigest
            self.exifNormalized = exifNormalized
            self.quarterTurnDegrees = ((quarterTurnDegrees % 360) + 360) % 360
            self.fineDeskewTenthsOfDegree = fineDeskewDegrees.map { Int(($0 * 10.0).rounded()) } ?? 0
            self.dewarpApplied = dewarpApplied
        }
    }
}
