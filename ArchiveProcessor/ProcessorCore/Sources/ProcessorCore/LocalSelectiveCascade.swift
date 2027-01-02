import Foundation

/// Local selective-reread and specialist cascade policy
/// (`W52.proc-local-selective-cascade-and-dewarp`, `LOCAL_MODEL_INTEGRATION.md` §6).
///
/// Shadow mode records possible rereads without executing them. Only the printed-photo Vision
/// confidence threshold was fitted on reference data. The remaining thresholds are policy rules.
/// Acceptance checks keep usable first output when a reread fails, loops, or loses sufficient evidence.
public enum LocalSelectiveCascade {

    /// Execution mode for the local selective cascade.
    public enum Mode: String, Codable, Equatable, Sendable {
        /// Evaluates policy signals for shadow telemetry without executing a second read.
        case shadow
        /// Executes at most one installed local specialist reread when triggered and admitted.
        case active
    }

    /// Why the cascade recommended (or skipped) a second local read.
    public enum Trigger: String, Codable, Equatable, Hashable, Sendable {
        /// Primary reader returned no usable text (error, timeout, empty, cut-off).
        case failure
        /// Primary text exhibits degenerate token/line repetition loops (e.g. VLM stall).
        case repetitionLoop = "repetition-loop"
        /// Primary text fell short of a caller-supplied expected word count.
        case coverageShortfall = "coverage-shortfall"
        /// Corroborated non-Latin/vertical/RTL script mismatch with an installed script specialist.
        case scriptSpecialist = "script-specialist"
        /// Severe disorder from a caller-supplied layout measurement.
        case layoutOrder = "layout-order"
        /// Reference-calibrated low confidence (e.g., Vision weighted line confidence <= 0.995 on printed/typed photo).
        case lowCalibratedConfidence = "low-calibrated-confidence"
        /// First reading is healthy, or deliberate sparse-page abstention, or overridden/uninstalled.
        case none
    }

    /// Categorized outcome of the primary reader's attempt (`LOCAL_MODEL_INTEGRATION.md` §6).
    public enum PrimaryOutcome: String, Codable, Equatable, Sendable {
        case usable
        case empty
        case timeout
        case cappedOrCutOff = "capped-or-cutoff"
        case loopDetected = "loop-detected"
        case runtimeOrModelMissing = "runtime-or-model-missing"
        /// Page has genuinely minimal/blank ink; do NOT trigger a hallucinating reread.
        case deliberateSparseAbstention = "sparse-abstention"
        case error
    }

    /// Thresholds described in `local-selective-cascade-20261228.md`.
    public struct Calibration: Codable, Equatable, Sendable {
        /// Calibrated Vision weighted line confidence cutoff on printed/typed photographs (`ocr-selective-retry.md`: +3.68 NES holdout, 0 good degraded).
        public var maxVisionLineConfidence: Double
        /// Minimum coverage ratio (`firstWords / expectedWords`) below which a non-sparse page is flagged as a coverage shortfall.
        /// Set conservatively at 0.45 (with >= 12 expected words) to avoid the uncalibrated 1.5x word-count trap that degraded LightOnOCR by -1.21 NES.
        public var minCoverageRatio: Double
        /// Minimum supplied word expectation before coverage shortfall can fire.
        public var minExpectedWordsForCoverage: Int
        /// Minimum repetition score (0...1) to classify a primary reading as a degenerate repetition loop.
        public var minRepetitionLoopScore: Double
        /// Minimum consecutive identical non-trivial lines to classify a primary reading as a loop.
        public var minConsecutiveRepeatedLines: Int
        /// Minimum corroborated script probability and region coverage to trigger a script specialist reread.
        public var minScriptProbability: Double
        public var minScriptCoverage: Double
        /// Minimum layout disorder score (0...1) to trigger a layout/vertical specialist reread.
        public var minLayoutDisorderScore: Double
        /// Maximum fraction of a run's pages that may trigger optional (non-failure) rereads.
        public var maxOptionalShare: Double
        /// Initial allowance before `maxOptionalShare` circuit-breaker engages.
        public var freeOptionalEscalations: Int
        /// Word count floor above which a non-looping, non-mismatch primary reading is treated as strong
        /// and guarded against uncalibrated rereads.
        public var strongFirstMinWords: Int

        public static let referenceCalibrated = Calibration(
            maxVisionLineConfidence: 0.995,
            minCoverageRatio: 0.45,
            minExpectedWordsForCoverage: 12,
            minRepetitionLoopScore: 0.35,
            minConsecutiveRepeatedLines: 4,
            minScriptProbability: 0.85,
            minScriptCoverage: 0.50,
            minLayoutDisorderScore: 0.70,
            maxOptionalShare: 0.25,
            freeOptionalEscalations: 5,
            strongFirstMinWords: 25
        )

        public init(
            maxVisionLineConfidence: Double = 0.995,
            minCoverageRatio: Double = 0.45,
            minExpectedWordsForCoverage: Int = 12,
            minRepetitionLoopScore: Double = 0.35,
            minConsecutiveRepeatedLines: Int = 4,
            minScriptProbability: Double = 0.85,
            minScriptCoverage: Double = 0.50,
            minLayoutDisorderScore: Double = 0.70,
            maxOptionalShare: Double = 0.25,
            freeOptionalEscalations: Int = 5,
            strongFirstMinWords: Int = 25
        ) {
            self.maxVisionLineConfidence = maxVisionLineConfidence
            self.minCoverageRatio = minCoverageRatio
            self.minExpectedWordsForCoverage = minExpectedWordsForCoverage
            self.minRepetitionLoopScore = minRepetitionLoopScore
            self.minConsecutiveRepeatedLines = minConsecutiveRepeatedLines
            self.minScriptProbability = minScriptProbability
            self.minScriptCoverage = minScriptCoverage
            self.minLayoutDisorderScore = minLayoutDisorderScore
            self.maxOptionalShare = maxOptionalShare
            self.freeOptionalEscalations = freeOptionalEscalations
            self.strongFirstMinWords = strongFirstMinWords
        }
    }

    /// Deterministic repetition/loop diagnostics computed on a reading's text.
    public struct RepetitionMetrics: Codable, Equatable, Sendable {
        public let repeatedLineFraction: Double
        public let maxConsecutiveIdenticalLines: Int
        public let repeatedNGramFraction: Double
        public let score: Double

        public static let zero = RepetitionMetrics(
            repeatedLineFraction: 0,
            maxConsecutiveIdenticalLines: 0,
            repeatedNGramFraction: 0,
            score: 0
        )

        /// Computes deterministic repetition metrics on `text` without external models.
        public static func analyze(_ text: String) -> RepetitionMetrics {
            let rawLines = text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 4 }

            var maxRun = 0
            var currentRun = 0
            var prev = ""
            var repeatedLines = 0
            var seenCounts: [String: Int] = [:]

            for line in rawLines {
                let norm = line.lowercased()
                seenCounts[norm, default: 0] += 1
                if seenCounts[norm, default: 0] > 1 {
                    repeatedLines += 1
                }
                if norm == prev {
                    currentRun += 1
                } else {
                    prev = norm
                    currentRun = 1
                }
                if currentRun > maxRun { maxRun = currentRun }
            }

            let lineFrac = rawLines.count >= 4 ? Double(repeatedLines) / Double(rawLines.count) : 0.0

            // 6-word n-gram repetition catches inline loops without newlines.
            let tokens = text
                .lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            let ngramN = 6
            var repeatedNGrams = 0
            let totalNGrams = max(0, tokens.count - ngramN + 1)
            if totalNGrams >= 6 {
                var seenNGram: Set<String> = []
                for i in 0..<totalNGrams {
                    let key = tokens[i..<(i + ngramN)].joined(separator: " ")
                    if !seenNGram.insert(key).inserted {
                        repeatedNGrams += 1
                    }
                }
            }
            let ngramFrac = totalNGrams >= 6 ? Double(repeatedNGrams) / Double(totalNGrams) : 0.0
            let score = min(1.0, max(lineFrac, ngramFrac))
            return RepetitionMetrics(
                repeatedLineFraction: round(lineFrac * 10_000) / 10_000,
                maxConsecutiveIdenticalLines: maxRun,
                repeatedNGramFraction: round(ngramFrac * 10_000) / 10_000,
                score: round(score * 10_000) / 10_000
            )
        }
    }

    /// All per-page inputs to the calibrated selective cascade policy.
    public struct PageSignals: Codable, Equatable, Sendable {
        public let firstModelID: String
        public let firstOutcome: PrimaryOutcome
        public let firstText: String?
        public let firstErrorCode: String?
        public let firstWordCount: Int
        /// Apple Vision character-weighted line confidence (0...1), only populated when first reader is Apple Vision.
        public let visionLineConfidence: Double?
        /// True when `PageKindClassifier` classifies this as a printed/typewritten photograph with >= 0.8 confidence.
        public let isPrintedTypedPhoto: Bool
        /// Expected words from a cheap geometry/text control (e.g., Vision or Indra line detection), when available.
        public let expectedWordCount: Int?
        /// Number of detected text lines from geometry pre-pass, when available.
        public let detectedLineCount: Int?
        /// Deterministic repetition diagnostics on `firstText`.
        public let repetition: RepetitionMetrics
        /// Shadow/pre-pass script router decision, when available.
        public let scriptDecision: ScriptRouter.Decision?
        /// Layout disorder score (0...1) from multi-column/vertical geometry analysis, when available.
        public let layoutDisorderScore: Double?
        /// Explicit per-page or batch user model override; always authoritative.
        public let userOverrideModelID: String?
        /// Currently installed local specialist model IDs (must be non-empty for an offline reread).
        public let installedLocalModelIDs: Set<String>
        /// Preferred specialist fallback order for general printed/handwritten/photo recovery.
        public let candidateOrder: [String]
        /// True when offline-only policy is active (never permits paid/network fallback).
        public let offlineOnly: Bool

        public init(
            firstModelID: String,
            firstOutcome: PrimaryOutcome,
            firstText: String? = nil,
            firstErrorCode: String? = nil,
            firstWordCount: Int? = nil,
            visionLineConfidence: Double? = nil,
            isPrintedTypedPhoto: Bool = false,
            expectedWordCount: Int? = nil,
            detectedLineCount: Int? = nil,
            repetition: RepetitionMetrics? = nil,
            scriptDecision: ScriptRouter.Decision? = nil,
            layoutDisorderScore: Double? = nil,
            userOverrideModelID: String? = nil,
            installedLocalModelIDs: Set<String> = [],
            candidateOrder: [String] = [],
            offlineOnly: Bool = true
        ) {
            self.firstModelID = firstModelID
            self.firstOutcome = firstOutcome
            self.firstText = firstText
            self.firstErrorCode = firstErrorCode
            self.firstWordCount = firstWordCount ?? (firstText?.split(whereSeparator: { $0.isWhitespace }).count ?? 0)
            self.visionLineConfidence = visionLineConfidence
            self.isPrintedTypedPhoto = isPrintedTypedPhoto
            self.expectedWordCount = expectedWordCount
            self.detectedLineCount = detectedLineCount
            self.repetition = repetition ?? (firstText.map(RepetitionMetrics.analyze) ?? .zero)
            self.scriptDecision = scriptDecision
            self.layoutDisorderScore = layoutDisorderScore
            self.userOverrideModelID = userOverrideModelID
            self.installedLocalModelIDs = installedLocalModelIDs
            self.candidateOrder = candidateOrder
            self.offlineOnly = offlineOnly
        }

        /// Coverage ratio (`firstWordCount / expectedWordCount`) when expected words meet the floor.
        public var coverageRatio: Double? {
            guard let expected = expectedWordCount, expected > 0 else { return nil }
            return Double(firstWordCount) / Double(expected)
        }
    }

    /// Privacy-safe structured summary of signals for shadow logging and baseline comparison.
    public struct SignalSummary: Codable, Equatable, Sendable {
        public let firstOutcome: PrimaryOutcome
        public let firstWordCount: Int
        public let expectedWordCount: Int?
        public let coverageRatio: Double?
        public let repetitionScore: Double
        public let maxConsecutiveRepeatedLines: Int
        public let visionLineConfidence: Double?
        public let layoutDisorderScore: Double?
        public let scriptCandidateModelID: String?
    }

    /// Output of evaluating the calibrated cascade policy on one page.
    public struct Decision: Codable, Equatable, Sendable {
        public let mode: Mode
        public let shouldTrigger: Bool
        public let willExecute: Bool
        public let trigger: Trigger
        public let candidateSpecialistID: String?
        public let reason: String
        public let preservesFirstOnFailure: Bool
        public let signalSummary: SignalSummary

        /// What the `failure-only` baseline would have done on this page.
        public var failureOnlyWouldTrigger: Bool {
            trigger == .failure
        }
    }

    /// Evidence checks for adopting a second local read.
    public enum Acceptance: Codable, Equatable, Sendable {
        case acceptCandidate(reason: String)
        case keepFirst(reason: String)

        public var accepted: Bool {
            if case .acceptCandidate = self { return true }
            return false
        }
    }

    /// Thread-safe circuit breaker bounding optional (non-failure) cascade share across a run.
    public final class CircuitBreaker: @unchecked Sendable {
        private let lock = NSLock()
        private let maxShare: Double
        private let freeEscalations: Int
        private var seenPages: Set<String> = []
        private var optionalEscalations: Int = 0

        public init(calibration: Calibration = .referenceCalibrated,
                    seenPages: Set<String> = [], optionalEscalations: Int = 0) {
            self.seenPages = seenPages
            self.optionalEscalations = max(0, optionalEscalations)
            self.maxShare = calibration.maxOptionalShare
            self.freeEscalations = calibration.freeOptionalEscalations
        }

        public func notePage(_ pageID: String) {
            lock.withLock { _ = seenPages.insert(pageID) }
        }

        public func canAdmitOptional() -> Bool {
            lock.withLock {
                optionalEscalations < freeEscalations
                    || Double(optionalEscalations) < maxShare * Double(max(1, seenPages.count))
            }
        }

        @discardableResult
        public func admitOptional() -> (allowed: Bool, escalated: Int, pages: Int) {
            lock.withLock {
                let pages = max(1, seenPages.count)
                let allowed = optionalEscalations < freeEscalations
                    || Double(optionalEscalations) < maxShare * Double(pages)
                if allowed { optionalEscalations += 1 }
                return (allowed, optionalEscalations, seenPages.count)
            }
        }

        public func snapshot() -> (escalated: Int, pages: Int) {
            lock.withLock { (optionalEscalations, seenPages.count) }
        }
    }

    /// Evaluates cascade signals for one page. Pure and deterministic.
    public static func evaluate(
        signals: PageSignals,
        calibration: Calibration = .referenceCalibrated,
        mode: Mode = .shadow,
        optionalBudgetAvailable: Bool = true
    ) -> Decision {
        let scriptCandidate: String? = signals.scriptDecision.flatMap { decision in
            if mode == .shadow { return decision.activeModelID ?? decision.shadowProposedModelID }
            guard decision.mode == .active, decision.reason == .routedDemonstratedStratum else { return nil }
            return decision.activeModelID
        }
        let isCJK = signals.scriptDecision?.evidence.dominantGroup == .cjk
            || signals.firstText.flatMap { StructuredExtractionValidator.dominantScript(of: $0, minLetters: 1) } == .cjk
        let isVertical = signals.scriptDecision.map {
            $0.evidence.verticalGeometryWarning || $0.evidence.verticalProbability >= 0.50
        } ?? false
        let summary = SignalSummary(
            firstOutcome: signals.firstOutcome,
            firstWordCount: signals.firstWordCount,
            expectedWordCount: isCJK ? nil : signals.expectedWordCount,
            coverageRatio: isCJK ? nil : signals.coverageRatio.map { round($0 * 10_000) / 10_000 },
            repetitionScore: signals.repetition.score,
            maxConsecutiveRepeatedLines: signals.repetition.maxConsecutiveIdenticalLines,
            visionLineConfidence: signals.visionLineConfidence,
            layoutDisorderScore: signals.layoutDisorderScore,
            scriptCandidateModelID: scriptCandidate
        )

        let hasUsableFirst = signals.firstOutcome == .usable
            && !(signals.firstText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        func makeDecision(
            trigger: Trigger,
            candidate: String?,
            reason: String
        ) -> Decision {
            let shouldTrigger = trigger != .none && candidate != nil
            let willExecute = shouldTrigger && mode == .active
            return Decision(
                mode: mode,
                shouldTrigger: shouldTrigger,
                willExecute: willExecute,
                trigger: shouldTrigger ? trigger : .none,
                candidateSpecialistID: shouldTrigger ? candidate : nil,
                reason: reason,
                preservesFirstOnFailure: hasUsableFirst,
                signalSummary: summary
            )
        }

        // 1. Explicit per-page or batch user override is unconditionally authoritative.
        if let overrideID = signals.userOverrideModelID, !overrideID.isEmpty {
            return makeDecision(
                trigger: .none,
                candidate: nil,
                reason: "Explicit user override (\(overrideID)) is authoritative; selective cascade skipped."
            )
        }

        // 2. Deliberate sparse-page abstention must never trigger a hallucinating reread.
        if signals.firstOutcome == .deliberateSparseAbstention {
            return makeDecision(
                trigger: .none,
                candidate: nil,
                reason: "Deliberate sparse-page abstention preserved; no reread triggered."
            )
        }

        // Helper: choose the best installed specialist distinct from the first reader.
        func pickInstalledSpecialist(preferred: String? = nil) -> String? {
            if let preferred,
               preferred != signals.firstModelID,
               signals.installedLocalModelIDs.contains(preferred) {
                return preferred
            }
            guard !isVertical else { return nil }
            for id in signals.candidateOrder where id != signals.firstModelID {
                if signals.installedLocalModelIDs.contains(id) {
                    return id
                }
            }
            return nil
        }

        // 3. Failure-only baseline: primary failed (empty, timeout, cut-off, loop, error, missing runtime).
        if signals.firstOutcome != .usable {
            guard let candidate = pickInstalledSpecialist(preferred: scriptCandidate) else {
                return makeDecision(
                    trigger: .none,
                    candidate: nil,
                    reason: "Primary failed (\(signals.firstOutcome.rawValue)) but no compatible installed local specialist is available."
                )
            }
            return makeDecision(
                trigger: .failure,
                candidate: candidate,
                reason: "Primary reader failed (\(signals.firstOutcome.rawValue)); calibrated fallback to installed local specialist \(candidate)."
            )
        }

        // From here on, primary produced usable text: optional rereads are bounded by the circuit breaker.
        guard optionalBudgetAvailable else {
            return makeDecision(
                trigger: .none,
                candidate: nil,
                reason: "Optional cascade budget reached (\(Int(calibration.maxOptionalShare * 100))% cap); keeping usable first reading."
            )
        }

        // 4. Degenerate repetition loop in usable text (e.g. VLM stall on a line/phrase).
        if signals.repetition.score >= calibration.minRepetitionLoopScore
            || signals.repetition.maxConsecutiveIdenticalLines >= calibration.minConsecutiveRepeatedLines {
            guard let candidate = pickInstalledSpecialist(preferred: scriptCandidate) else {
                return makeDecision(
                    trigger: .none,
                    candidate: nil,
                    reason: "Repetition loop detected (score=\(signals.repetition.score), run=\(signals.repetition.maxConsecutiveIdenticalLines)) but no alternative installed local specialist."
                )
            }
            return makeDecision(
                trigger: .repetitionLoop,
                candidate: candidate,
                reason: "Repetition loop detected (score=\(signals.repetition.score), consecutive=\(signals.repetition.maxConsecutiveIdenticalLines)); escalating to \(candidate)."
            )
        }

        // 5. Corroborated script specialist mismatch (from Full Indra 1.2 script.onnx / ScriptRouter).
        if let scriptDecision = signals.scriptDecision,
           let recommended = scriptCandidate,
           recommended != signals.firstModelID,
           scriptDecision.evidence.dominantProbability >= calibration.minScriptProbability,
           scriptDecision.evidence.dominantCoverage >= calibration.minScriptCoverage,
           signals.installedLocalModelIDs.contains(recommended) {
            return makeDecision(
                trigger: .scriptSpecialist,
                candidate: recommended,
                reason: "Corroborated script specialist \(recommended) (group=\(scriptDecision.evidence.dominantGroup.rawValue), p=\(String(format: "%.2f", scriptDecision.evidence.dominantProbability)), cov=\(String(format: "%.2f", scriptDecision.evidence.dominantCoverage)))."
            )
        }

        // 6. Coverage shortfall: first reading captured far fewer words than geometry/control expects.
        if !isCJK, let expected = signals.expectedWordCount,
           expected >= calibration.minExpectedWordsForCoverage,
           let ratio = signals.coverageRatio,
           ratio < calibration.minCoverageRatio {
            guard let candidate = pickInstalledSpecialist(preferred: scriptCandidate) else {
                return makeDecision(
                    trigger: .none,
                    candidate: nil,
                    reason: "Coverage shortfall (\(signals.firstWordCount)/\(expected) words) but no alternative installed local specialist."
                )
            }
            return makeDecision(
                trigger: .coverageShortfall,
                candidate: candidate,
                reason: "Coverage shortfall (\(signals.firstWordCount)/\(expected) words, ratio=\(String(format: "%.2f", ratio)) < \(calibration.minCoverageRatio)); escalating to \(candidate)."
            )
        }

        // 7. Severe layout/vertical order risk with an installed specialist.
        if let disorder = signals.layoutDisorderScore,
           disorder >= calibration.minLayoutDisorderScore {
            guard let candidate = pickInstalledSpecialist(preferred: scriptCandidate) else {
                return makeDecision(
                    trigger: .none,
                    candidate: nil,
                    reason: "Layout disorder (\(String(format: "%.2f", disorder))) detected but no alternative installed local specialist."
                )
            }
            return makeDecision(
                trigger: .layoutOrder,
                candidate: candidate,
                reason: "Layout disorder (\(String(format: "%.2f", disorder)) >= \(calibration.minLayoutDisorderScore)); escalating to \(candidate)."
            )
        }

        // 8. Reference-calibrated Vision line confidence on printed/typed photographs (`ocr-selective-retry.md`).
        if !isVertical, signals.isPrintedTypedPhoto,
           let conf = signals.visionLineConfidence,
           conf.isFinite, conf > 0, conf <= calibration.maxVisionLineConfidence {
            let preferredPhotoReader = signals.installedLocalModelIDs.contains("ATH-MaaS/OvisOCR3")
                ? "ATH-MaaS/OvisOCR3"
                : "ovisocr3"
            guard let candidate = pickInstalledSpecialist(preferred: preferredPhotoReader) else {
                return makeDecision(
                    trigger: .none,
                    candidate: nil,
                    reason: "Calibrated Vision confidence (\(String(format: "%.4f", conf))) below \(calibration.maxVisionLineConfidence) but no installed specialist."
                )
            }
            return makeDecision(
                trigger: .lowCalibratedConfidence,
                candidate: candidate,
                reason: "Calibrated printed/typed photo Vision confidence \(String(format: "%.4f", conf)) <= \(calibration.maxVisionLineConfidence); escalating to \(candidate)."
            )
        }

        return makeDecision(
            trigger: .none,
            candidate: nil,
            reason: "Primary reading passed calibrated quality checks; no second local read needed."
        )
    }

    /// Decides whether to adopt the second local specialist's output or preserve the usable first reading.
    ///
    /// Enforces `LOCAL_MODEL_INTEGRATION.md` §6:
    /// - Usable first text is ALWAYS preserved on candidate failure, empty output, or candidate repetition loop.
    /// - A second completion or higher word count alone is NEVER sufficient to replace a strong first reading
    ///   without a calibrated trigger and evidence retention.
    public static func evaluateAcceptance(
        trigger: Trigger,
        firstText: String?,
        firstOutcome: PrimaryOutcome,
        candidateText: String?,
        candidateOutcome: PrimaryOutcome,
        calibration: Calibration = .referenceCalibrated
    ) -> Acceptance {
        let firstTrimmed = firstText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let candidateTrimmed = candidateText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasUsableFirst = firstOutcome == .usable && !firstTrimmed.isEmpty

        guard candidateOutcome == .usable, !candidateTrimmed.isEmpty else {
            return .keepFirst(reason: "Candidate specialist failed (\(candidateOutcome.rawValue)) or returned empty text; preserving first reading.")
        }

        let candidateRep = RepetitionMetrics.analyze(candidateTrimmed)
        let candidateLooping = candidateRep.score >= calibration.minRepetitionLoopScore
            || candidateRep.maxConsecutiveIdenticalLines >= calibration.minConsecutiveRepeatedLines
        // Never adopt a looping candidate for ANY trigger (including primary failure recovery).
        if candidateLooping {
            return .keepFirst(reason: "Candidate specialist exhibited repetition loop (score=\(candidateRep.score)); rejecting looping candidate.")
        }

        if !hasUsableFirst {
            return .acceptCandidate(reason: "Recovered failed primary reading (\(firstOutcome.rawValue)).")
        }

        let firstTokens = firstTrimmed.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let candTokens = candidateTrimmed.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let firstWords = firstTokens.count
        let candWords = candTokens.count

        switch trigger {
        case .failure:
            return .acceptCandidate(reason: "Primary failure recovered by specialist.")
        case .repetitionLoop:
            let firstRep = RepetitionMetrics.analyze(firstTrimmed)
            let firstUnique = Set(firstTokens)
            let candUnique = Set(candTokens)
            // Require the candidate to both reduce repetition AND retain non-repeated evidence
            // (so a tiny 2-word fragment cannot replace an otherwise useful transcript).
            let minRetainedUnique = firstUnique.count >= 8 ? max(4, Int(Double(firstUnique.count) * 0.40)) : 0
            let reduced = candidateRep.score < firstRep.score ||
                (candidateRep.score == firstRep.score
                    && candidateRep.maxConsecutiveIdenticalLines < firstRep.maxConsecutiveIdenticalLines)
            if reduced && candUnique.count >= minRetainedUnique {
                return .acceptCandidate(reason: "Specialist resolved repetition loop (\(firstRep.score) -> \(candidateRep.score)) while retaining \(candUnique.count) unique words.")
            }
            return .keepFirst(reason: "Specialist did not resolve repetition while retaining non-repeated evidence (\(candUnique.count) unique vs \(firstUnique.count)); keeping first.")
        case .coverageShortfall:
            // Must actually recover meaningful missing text, not drop content.
            if candWords >= max(firstWords + 5, Int(Double(firstWords) * 1.25)) {
                return .acceptCandidate(reason: "Specialist recovered missing coverage (\(firstWords) -> \(candWords) words).")
            }
            return .keepFirst(reason: "Specialist did not materially recover coverage (\(firstWords) -> \(candWords) words); keeping first.")
        case .scriptSpecialist:
            // Guard against catastrophic truncation by the specialist.
            if firstWords >= calibration.strongFirstMinWords && Double(candWords) < Double(firstWords) * 0.35 {
                return .keepFirst(reason: "Script specialist output severely truncated (\(candWords) vs \(firstWords) words); keeping first.")
            }
            return .acceptCandidate(reason: "Corroborated script specialist produced valid non-looping reading.")
        case .layoutOrder, .lowCalibratedConfidence:
            // Guard against severe evidence loss when replacing a usable first reading.
            if firstWords >= calibration.strongFirstMinWords && Double(candWords) < Double(firstWords) * 0.50 {
                return .keepFirst(reason: "Specialist lost >50% of words (\(candWords) vs \(firstWords)); preserving first reading.")
            }
            return .acceptCandidate(reason: "Calibrated \(trigger.rawValue) reread passed non-loop and evidence-retention checks.")
        case .none:
            return .keepFirst(reason: "No cascade trigger active; keeping first reading.")
        }
    }

    /// Run-level shadow/active baseline telemetry comparing always-primary, failure-only,
    /// selective-cascade, and always-specialist trigger rates.
    public struct BaselineCounters: Codable, Equatable, Sendable {
        public var totalPages: Int = 0
        public var failureOnlyTriggers: Int = 0
        public var selectiveCascadeTriggers: Int = 0
        public var executedRereads: Int = 0
        public var acceptedRereads: Int = 0
        public var preservedFirstOnFailureOrReject: Int = 0
        public var triggersByKind: [String: Int] = [:]

        public init() {}

        public mutating func record(decision: Decision, executed: Bool = false, acceptance: Acceptance? = nil) {
            totalPages += 1
            if decision.failureOnlyWouldTrigger {
                failureOnlyTriggers += 1
            }
            if decision.shouldTrigger {
                selectiveCascadeTriggers += 1
                triggersByKind[decision.trigger.rawValue, default: 0] += 1
            }
            if executed {
                executedRereads += 1
                if let acceptance {
                    if acceptance.accepted {
                        acceptedRereads += 1
                    } else {
                        preservedFirstOnFailureOrReject += 1
                    }
                }
            }
        }

        public var selectiveTriggerShare: Double {
            totalPages > 0 ? Double(selectiveCascadeTriggers) / Double(totalPages) : 0
        }

        public var failureOnlyShare: Double {
            totalPages > 0 ? Double(failureOnlyTriggers) / Double(totalPages) : 0
        }
    }
}
