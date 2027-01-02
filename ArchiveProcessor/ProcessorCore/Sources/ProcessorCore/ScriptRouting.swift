import Foundation

/// Coarse script family emitted by Full Indra 1.2's `script.onnx` or the zero-weight Unicode/geometry control
/// (W52.proc-local-full-indra-and-script-router, `LOCAL_MODEL_INTEGRATION.md` §2).
public enum ScriptGroup: String, Codable, Hashable, CaseIterable, Sendable {
    /// Latin, Cyrillic, and Greek (Indra's `base` class).
    case base
    /// Chinese, Japanese, and Korean.
    case cjk
    /// Right-to-left scripts (Arabic, Hebrew, Persian, Ottoman, Urdu, Syriac).
    case rtl
    /// Other non-Latin scripts (Indic, Southeast Asian, Ethiopic, Armenian, Tibetan, Georgian).
    case world
    /// Insufficient or undecidable evidence.
    case unknown
}

/// Pre-pass script, orientation/vertical, RTL, and page-kind evidence for a single page.
/// Carries only numeric probabilities, coverage fractions, and enums — never raw archival text.
public struct ScriptPrePassEvidence: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Equatable, Sendable {
        case indraScriptONNX = "indra-script-onnx"
        case geometryAndTextControl = "geometry-text-control"
        case combined = "combined"
    }

    public let source: Source
    public let lineCount: Int
    /// Area-weighted script probabilities keyed by `ScriptGroup.rawValue` (`base`, `cjk`, `rtl`, `world`).
    public let scriptProbabilities: [String: Double]
    /// Fraction of detected line area (0...1) assigned to each script group.
    public let regionCoverage: [String: Double]
    public let dominantGroup: ScriptGroup
    public let dominantProbability: Double
    public let dominantCoverage: Double
    /// `orient.onnx` vertical-text class probability (0...1).
    public let verticalProbability: Double
    /// Independent geometry/text verdict from `VerticalScript.looksVertical`.
    public let verticalGeometryWarning: Bool
    /// Right-to-left probability and region coverage.
    public let rtlProbability: Double
    public let rtlCoverage: Double
    /// Fraction of detected lines flagged handwritten by `hw.onnx`, when available.
    public let handwritingLineFraction: Double?
    /// Existing `PageKindClassifier` verdict and confidence, logged alongside script evidence.
    public let pageKindHint: PageKindName?
    public let pageKindConfidence: Double?
    /// Corroborating collection-level language/script hints from setup/settings.
    public let collectionLanguages: [String]
    public let collectionScripts: [String]

    public init(
        source: Source,
        lineCount: Int,
        scriptProbabilities: [String: Double],
        regionCoverage: [String: Double],
        verticalProbability: Double = 0,
        verticalGeometryWarning: Bool = false,
        rtlProbability: Double? = nil,
        rtlCoverage: Double? = nil,
        handwritingLineFraction: Double? = nil,
        pageKindHint: PageKindName? = nil,
        pageKindConfidence: Double? = nil,
        collectionLanguages: [String] = [],
        collectionScripts: [String] = []
    ) {
        self.source = source
        self.lineCount = max(0, lineCount)
        self.scriptProbabilities = scriptProbabilities
        self.regionCoverage = regionCoverage
        self.verticalProbability = min(1, max(0, verticalProbability))
        self.verticalGeometryWarning = verticalGeometryWarning
        self.rtlProbability = min(1, max(0, rtlProbability ?? scriptProbabilities[ScriptGroup.rtl.rawValue] ?? 0))
        self.rtlCoverage = min(1, max(0, rtlCoverage ?? regionCoverage[ScriptGroup.rtl.rawValue] ?? 0))
        self.handwritingLineFraction = handwritingLineFraction.map { min(1, max(0, $0)) }
        self.pageKindHint = pageKindHint
        self.pageKindConfidence = pageKindConfidence
        self.collectionLanguages = collectionLanguages
        self.collectionScripts = collectionScripts

        // Choose dominant group by region coverage first (so a Latin title on a CJK page
        // never overrides the CJK majority), breaking ties by script probability.
        let knownGroups: [ScriptGroup] = [.base, .cjk, .rtl, .world]
        let ranked = knownGroups.map { group -> (ScriptGroup, Double, Double) in
            let cov = min(1, max(0, regionCoverage[group.rawValue] ?? 0))
            let prob = min(1, max(0, scriptProbabilities[group.rawValue] ?? 0))
            return (group, cov, prob)
        }.sorted { lhs, rhs in
            if abs(lhs.1 - rhs.1) > 1e-6 { return lhs.1 > rhs.1 }
            if abs(lhs.2 - rhs.2) > 1e-6 { return lhs.2 > rhs.2 }
            return lhs.0.rawValue < rhs.0.rawValue
        }
        if let top = ranked.first, (top.1 > 0 || top.2 > 0) {
            self.dominantGroup = top.0
            self.dominantCoverage = top.1
            self.dominantProbability = top.2
        } else {
            self.dominantGroup = .unknown
            self.dominantCoverage = 0
            self.dominantProbability = 0
        }
    }

    private struct IndraProbePayload: Decodable {
        let line_count: Int
        let script_probabilities: [String: Double]
        let region_coverage: [String: Double]
        let vertical_probability: Double?
        let rtl_probability: Double?
        let rtl_coverage: Double?
        let handwriting_line_fraction: Double?
    }

    /// Parses the JSON payload returned by `LocalModelWorker.py`'s `/v1/script-probe` endpoint.
    public static func fromIndraProbeJSON(
        _ data: Data,
        verticalGeometryWarning: Bool = false,
        pageKindHint: PageKindName? = nil,
        pageKindConfidence: Double? = nil,
        collectionLanguages: [String] = [],
        collectionScripts: [String] = []
    ) -> ScriptPrePassEvidence? {
        guard let decoded = try? JSONDecoder().decode(IndraProbePayload.self, from: data) else {
            return nil
        }
        return ScriptPrePassEvidence(
            source: verticalGeometryWarning ? .combined : .indraScriptONNX,
            lineCount: decoded.line_count,
            scriptProbabilities: decoded.script_probabilities,
            regionCoverage: decoded.region_coverage,
            verticalProbability: decoded.vertical_probability ?? 0,
            verticalGeometryWarning: verticalGeometryWarning,
            rtlProbability: decoded.rtl_probability,
            rtlCoverage: decoded.rtl_coverage,
            handwritingLineFraction: decoded.handwriting_line_fraction,
            pageKindHint: pageKindHint,
            pageKindConfidence: pageKindConfidence,
            collectionLanguages: collectionLanguages,
            collectionScripts: collectionScripts
        )
    }

    /// Cheap zero-weight Unicode-block + geometry control when Full Indra 1.2 is not installed.
    /// Classifies only scalar ranges and line counts; never retains the text itself.
    public static func fromGeometryControl(
        text: String,
        lineCount: Int? = nil,
        verticalGeometryWarning: Bool = false,
        pageKindHint: PageKindName? = nil,
        pageKindConfidence: Double? = nil,
        collectionLanguages: [String] = [],
        collectionScripts: [String] = []
    ) -> ScriptPrePassEvidence {
        var counts: [ScriptGroup: Int] = [.base: 0, .cjk: 0, .rtl: 0, .world: 0]
        var totalLetters = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0041...0x024F).contains(v) || (0x0370...0x052F).contains(v) || (0x1E00...0x1EFF).contains(v) {
                counts[.base, default: 0] += 1
                totalLetters += 1
            } else if (0x3040...0x30FF).contains(v) || (0x3400...0x9FFF).contains(v)
                || (0xAC00...0xD7AF).contains(v) || (0xF900...0xFAFF).contains(v) {
                counts[.cjk, default: 0] += 1
                totalLetters += 1
            } else if (0x0590...0x08FF).contains(v) || (0xFB1D...0xFDFF).contains(v) || (0xFE70...0xFEFF).contains(v) {
                counts[.rtl, default: 0] += 1
                totalLetters += 1
            } else if (0x0530...0x058F).contains(v) || (0x0900...0x137F).contains(v)
                || (0x1780...0x17FF).contains(v) || (0xA980...0xA9DF).contains(v) {
                counts[.world, default: 0] += 1
                totalLetters += 1
            }
        }
        let detectedLines = lineCount ?? text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        var probs: [String: Double] = [:]
        var cov: [String: Double] = [:]
        if totalLetters > 0 {
            for g in [ScriptGroup.base, .cjk, .rtl, .world] {
                let share = Double(counts[g, default: 0]) / Double(totalLetters)
                probs[g.rawValue] = share
                cov[g.rawValue] = share
            }
        }
        return ScriptPrePassEvidence(
            source: .geometryAndTextControl,
            lineCount: detectedLines,
            scriptProbabilities: probs,
            regionCoverage: cov,
            verticalProbability: verticalGeometryWarning ? 0.90 : 0.0,
            verticalGeometryWarning: verticalGeometryWarning,
            pageKindHint: pageKindHint,
            pageKindConfidence: pageKindConfidence,
            collectionLanguages: collectionLanguages,
            collectionScripts: collectionScripts
        )
    }
}

/// Shadow-first script, vertical, and RTL pre-pass router (`LOCAL_MODEL_INTEGRATION.md` §2).
///
/// - Runs in **shadow mode by default** (`automaticRoutingEnabled = false`), recording what route it would
///   propose while the active run reader still reads each page.
/// - **Explicit per-page or batch user overrides are unconditionally authoritative.**
/// - Automatic routing activates only on demonstrated strata with corroborating region/collection evidence
///   and an already-installed compatible specialist pack.
/// - Unknown, unsupported, mixed, or weak classifications retain the run's reader.
public enum ScriptRouter {
    /// Minimum dominant script probability to trust a non-Latin script call.
    public static let minimumScriptProbability: Double = 0.90
    /// Minimum detected line-area share (0...1) so a Latin title on a CJK/RTL page never flips the page.
    public static let minimumRegionCoverage: Double = 0.70
    /// Minimum `orient.onnx` vertical probability when `VerticalScript` geometry did not fire.
    public static let minimumVerticalProbability: Double = 0.85
    /// Minimum detected lines to avoid routing on blank or single-line sparse noise.
    public static let minimumLineCount: Int = 2

    /// Strata with demonstrated local specialist wins where automatic routing may be enabled.
    public enum DemonstratedStratum: String, Codable, Hashable, CaseIterable, Sendable {
        case verticalCJK = "vertical-cjk"
        case rtlPrint = "rtl-print"
        case cjkPrint = "cjk-print"
        case worldScript = "world-script"
    }

    public enum Mode: String, Codable, Equatable, Sendable {
        case shadow
        case active
    }

    public enum Reason: String, Codable, Equatable, Sendable {
        case userOverride = "user_override"
        case shadowOnly = "shadow_only"
        case routedDemonstratedStratum = "routed_demonstrated_stratum"
        case insufficientLines = "insufficient_lines"
        case weakOrMixedScript = "weak_or_mixed_script"
        case uncorroboratedScript = "uncorroborated_script"
        case noInstalledSpecialist = "no_installed_specialist"
        case baseScriptRetainsDefault = "base_script_retains_default"
        case stratumNotEnabled = "stratum_not_enabled"
    }

    public struct Decision: Codable, Equatable, Sendable {
        public let mode: Mode
        /// Non-nil only when an override applies or automatic routing is enabled on a demonstrated stratum.
        public let activeModelID: String?
        /// What the router would pick based on script/vertical/RTL evidence, logged in shadow mode.
        public let shadowProposedModelID: String?
        public let matchedStratum: DemonstratedStratum?
        public let reason: Reason
        public let evidence: ScriptPrePassEvidence

        /// Privacy-safe structured telemetry summary (contains only metrics and IDs, never archival text).
        public var logSummary: String {
            let p = String(format: "%.2f", evidence.dominantProbability)
            let c = String(format: "%.2f", evidence.dominantCoverage)
            let v = String(format: "%.2f", evidence.verticalProbability)
            let r = String(format: "%.2f", evidence.rtlProbability)
            let kind = evidence.pageKindHint?.rawValue ?? "none"
            let stratum = matchedStratum?.rawValue ?? "none"
            let proposed = shadowProposedModelID ?? "keep-default"
            let active = activeModelID ?? "keep-default"
            return "script-router[\(mode.rawValue)] src=\(evidence.source.rawValue) lines=\(evidence.lineCount) "
                + "dom=\(evidence.dominantGroup.rawValue)(p=\(p),cov=\(c)) vert=\(v)/warn=\(evidence.verticalGeometryWarning) "
                + "rtl=\(r) kind=\(kind) stratum=\(stratum) proposed=\(proposed) active=\(active) reason=\(reason.rawValue)"
        }
    }

    /// Evaluates pre-pass script/vertical/RTL evidence and produces a shadow or active routing decision.
    public static func evaluate(
        evidence: ScriptPrePassEvidence,
        installedModelIDs: Set<String>,
        runDefaultModelID: String,
        userOverrideModelID: String? = nil,
        memoryGB: Double = MacLocalModelProfile.physicalMemoryGB(),
        automaticRoutingEnabled: Bool = false,
        enabledStrata: Set<DemonstratedStratum> = [.verticalCJK, .rtlPrint],
        catalog: AtlasCatalog = .current
    ) -> Decision {
        let mode: Mode = automaticRoutingEnabled ? .active : .shadow
        let proposal = proposeRoute(
            evidence: evidence,
            installedModelIDs: installedModelIDs,
            runDefaultModelID: runDefaultModelID,
            memoryGB: memoryGB,
            catalog: catalog
        )

        // 1. Explicit per-page or batch user override is ALWAYS authoritative.
        if let overrideID = userOverrideModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideID.isEmpty {
            return Decision(
                mode: mode,
                activeModelID: overrideID,
                shadowProposedModelID: proposal.modelID,
                matchedStratum: proposal.stratum,
                reason: .userOverride,
                evidence: evidence
            )
        }

        guard let proposedModel = proposal.modelID, let stratum = proposal.stratum else {
            return Decision(
                mode: mode,
                activeModelID: nil,
                shadowProposedModelID: nil,
                matchedStratum: proposal.stratum,
                reason: proposal.reason,
                evidence: evidence
            )
        }

        // 2. Shadow mode logs the proposal while keeping the run's reader unchanged.
        guard automaticRoutingEnabled else {
            return Decision(
                mode: .shadow,
                activeModelID: nil,
                shadowProposedModelID: proposedModel,
                matchedStratum: stratum,
                reason: .shadowOnly,
                evidence: evidence
            )
        }

        // 3. Automatic routing activates ONLY on explicitly enabled demonstrated strata.
        guard enabledStrata.contains(stratum) else {
            return Decision(
                mode: .active,
                activeModelID: nil,
                shadowProposedModelID: proposedModel,
                matchedStratum: stratum,
                reason: .stratumNotEnabled,
                evidence: evidence
            )
        }

        return Decision(
            mode: .active,
            activeModelID: proposedModel,
            shadowProposedModelID: proposedModel,
            matchedStratum: stratum,
            reason: .routedDemonstratedStratum,
            evidence: evidence
        )
    }

    private struct Proposal {
        let modelID: String?
        let stratum: DemonstratedStratum?
        let reason: Reason
    }

    private static let rtlScripts: Set<String> = ["arabic", "hebrew", "persianOttomanUrdu", "syriac"]
    private static let cjkScripts: Set<String> = ["chinese", "japanese", "korean"]
    private static let baseScripts: Set<String> = ["latin", "fraktur", "kurrent", "cyrillic", "greek"]
    private static let aliases = [
        "Arab": "arabic", "Hebr": "hebrew", "Syrc": "syriac",
        "Hani": "han", "Hans": "chinese", "Hant": "chinese",
        "Jpan": "japanese", "Kana": "japanese", "Hira": "japanese",
        "Kore": "korean", "Hang": "korean",
        "Latn": "latin", "Latf": "fraktur", "Cyrl": "cyrillic", "Grek": "greek",
    ]

    private static func proposeRoute(
        evidence: ScriptPrePassEvidence,
        installedModelIDs: Set<String>,
        runDefaultModelID: String,
        memoryGB: Double,
        catalog: AtlasCatalog
    ) -> Proposal {
        let isVertical = evidence.verticalGeometryWarning
            || (evidence.verticalProbability >= minimumVerticalProbability
                && (evidence.dominantGroup == .cjk || (evidence.regionCoverage[ScriptGroup.cjk.rawValue] ?? 0) >= 0.35))

        if !isVertical && evidence.lineCount < minimumLineCount {
            return Proposal(modelID: nil, stratum: nil, reason: .insufficientLines)
        }

        let targetKind: PageKindName = {
            if let hw = evidence.handwritingLineFraction, hw >= 0.65 { return .handwritten }
            return evidence.pageKindHint ?? .printed
        }()

        // Demonstrated stratum 1: Vertical CJK columns (where Apple Vision fails).
        // Require script/language compatibility before proposing Japanese-only or Korean-only specialists
        // so a vertical Chinese page is never routed to Honkoku or manga-ocr.
        if isVertical {
            let effectiveScripts = normalizedCollectionScripts(evidence)
            let langs = Set(evidence.collectionLanguages.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            let isJapanese = langs.contains("ja") || effectiveScripts.contains("japanese") || effectiveScripts.contains("Jpan")
            let isKorean = langs.contains("ko") || effectiveScripts.contains("korean") || effectiveScripts.contains("Kore")
            let isChinese = langs.contains("zh") || effectiveScripts.contains("chinese") || effectiveScripts.contains("han")
            var verticalPriority: [String] = []
            if isJapanese && !isChinese && !isKorean {
                verticalPriority.append("yuta1984/honkoku-ocr")
                verticalPriority.append("mayocream/manga-ocr")
            }
            if isKorean && !isChinese && !isJapanese {
                verticalPriority.append("dhchoi/bandit-ocr")
            }
            verticalPriority.append("mlx-community/Qwen3-VL-8B-Instruct-4bit")
            verticalPriority.append("datalab-to/indra-ocr")
            if let pick = firstInstalledEligible(
                candidates: verticalPriority,
                installedModelIDs: installedModelIDs,
                runDefaultModelID: runDefaultModelID,
                memoryGB: memoryGB,
                catalog: catalog
            ) {
                return Proposal(modelID: pick, stratum: .verticalCJK, reason: .routedDemonstratedStratum)
            }
            return Proposal(modelID: nil, stratum: .verticalCJK, reason: .noInstalledSpecialist)
        }

        // Base script (Latin / Cyrillic / Greek) retains the run's reader.
        if evidence.dominantGroup == .base {
            return Proposal(modelID: nil, stratum: nil, reason: .baseScriptRetainsDefault)
        }

        // Unknown, weak, or mixed classifications retain the run's reader.
        guard evidence.dominantGroup != .unknown,
              evidence.dominantProbability >= minimumScriptProbability,
              evidence.dominantCoverage >= minimumRegionCoverage else {
            return Proposal(modelID: nil, stratum: nil, reason: .weakOrMixedScript)
        }

        let effectiveScripts = normalizedCollectionScripts(evidence)
        switch evidence.dominantGroup {
        case .rtl, .cjk, .world:
            let stratum: DemonstratedStratum
            let scripts: Set<String>
            switch evidence.dominantGroup {
            case .rtl:
                stratum = .rtlPrint
                scripts = effectiveScripts.intersection(rtlScripts)
            case .cjk:
                stratum = .cjkPrint
                scripts = effectiveScripts.intersection(cjkScripts)
            default:
                stratum = .worldScript
                scripts = effectiveScripts.subtracting(baseScripts.union(rtlScripts).union(cjkScripts).union(["han"]))
            }

            // Script groups do not distinguish Arabic from Hebrew or Chinese from Japanese.
            guard scripts.count == 1 else {
                return Proposal(modelID: nil, stratum: stratum, reason: .uncorroboratedScript)
            }
            let matchingLanguages = evidence.collectionLanguages.filter {
                !WritingCatalog.typicalScripts(for: [$0]).isDisjoint(with: scripts)
            }
            let pick = bestInstalledSpecialist(
                kind: targetKind, languages: matchingLanguages, scripts: scripts.sorted(),
                installedModelIDs: installedModelIDs, runDefaultModelID: runDefaultModelID,
                memoryGB: memoryGB, catalog: catalog
            )
            return Proposal(modelID: pick, stratum: stratum,
                            reason: pick == nil ? .noInstalledSpecialist : .routedDemonstratedStratum)

        case .base, .unknown:
            return Proposal(modelID: nil, stratum: nil, reason: .baseScriptRetainsDefault)
        }
    }

    private static func normalizedCollectionScripts(_ evidence: ScriptPrePassEvidence) -> Set<String> {
        var scripts = Set(evidence.collectionScripts)
        if scripts.isEmpty {
            // Persian, Ottoman Turkish and Urdu have a dedicated routing key. Do not count
            // their shared Arabic alphabet as another candidate language in the collection.
            for language in evidence.collectionLanguages {
                var inferred = WritingCatalog.typicalScripts(for: [language])
                if inferred.contains("persianOttomanUrdu") { inferred.remove("arabic") }
                scripts.formUnion(inferred)
            }
        }
        return Set(scripts.map { aliases[$0] ?? $0 })
    }

    private static func firstInstalledEligible(
        candidates: [String],
        installedModelIDs: Set<String>,
        runDefaultModelID: String,
        memoryGB: Double,
        catalog: AtlasCatalog
    ) -> String? {
        let profile = MacLocalModelProfile.forMemoryGB(memoryGB)
        for id in candidates {
            guard id != runDefaultModelID, installedModelIDs.contains(id) else { continue }
            guard let entry = catalog.localModel(id: id) else { continue }
            let isLowRAMCPU = entry.effectiveRuntimeKind == .tesseract || entry.effectiveRuntimeKind == .indraCPU
            let ceiling = (isLowRAMCPU && memoryGB >= 8) ? max(profile.memoryCeilingGB, 1.2) : profile.memoryCeilingGB
            if memoryGB >= entry.minMemoryGB, entry.peakGB <= ceiling {
                return id
            }
        }
        return nil
    }

    private static func bestInstalledSpecialist(
        kind: PageKindName,
        languages: [String],
        scripts: [String],
        installedModelIDs: Set<String>,
        runDefaultModelID: String,
        memoryGB: Double,
        catalog: AtlasCatalog
    ) -> String? {
        let filteredInstalled = installedModelIDs.subtracting([runDefaultModelID])
        guard !filteredInstalled.isEmpty else { return nil }
        return AtlasLocalModelRouter.bestInstalledModelID(
            for: kind,
            installedModelIDs: filteredInstalled,
            memoryGB: memoryGB,
            languages: languages,
            scripts: scripts,
            catalog: catalog
        )
    }
}
