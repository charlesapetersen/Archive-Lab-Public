import Foundation

/// Flexible, Historian's Atlas-driven local model recommendation and routing engine
/// (W50.beta2-proc-r8-flexible-local-atlas, F13 & F29).
///
/// Ranks all validated local models in `AtlasCatalog` by language, script, era, page kind,
/// Mac memory profile, and installed availability, rather than hardcoding a fixed subset or
/// relegating specialists to Retry OCR / Improve OCR.
public enum AtlasLocalModelRouter {
    public struct Query: Equatable, Sendable {
        public var languages: [String]
        public var scripts: [String]
        public var era: String?
        public var kinds: Set<PageKindName>
        public var memoryGB: Double
        public var installedModelIDs: Set<String>
        /// Non-commercial models (e.g. CHURRO-3B) are only recommended if already installed
        /// or the user explicitly permits non-commercial/research weights.
        public var allowNonCommercial: Bool
        public var installedOnly = false

        public init(
            languages: [String] = [],
            scripts: [String] = [],
            era: String? = nil,
            kinds: Set<PageKindName> = [],
            memoryGB: Double = MacLocalModelProfile.physicalMemoryGB(),
            installedModelIDs: Set<String> = [],
            allowNonCommercial: Bool = false
        ) {
            self.languages = languages
            self.scripts = scripts
            self.era = era
            self.kinds = kinds
            self.memoryGB = memoryGB
            self.installedModelIDs = installedModelIDs
            self.allowNonCommercial = allowNonCommercial
        }
    }

    public struct Recommendation: Equatable, Sendable, Identifiable {
        public let model: AtlasCatalog.LocalModelEntry
        public let score: Double
        public let isInstalled: Bool
        public let reason: String
        fileprivate let matchesPrintedIndicSpecialty: Bool
        fileprivate let supportsHandwriting: Bool

        public var id: String { model.id }
    }

    /// Measurement noise floor (matching `SettingsSolver.readingFloor`): candidates within this many
    /// points of the leading score are treated as tied and broken by installation, generalist breadth,
    /// and speed rather than letting sub-point benchmark noise flip a recommendation (F29).
    public static let scoreNoiseFloor: Double = 1.5

    /// Returns validated local models this Mac can run, ordered best-first for `query`.
    /// Returns empty when `query.memoryGB` is below the 16 GB local-model floor.
    public static func recommend(
        for query: Query,
        catalog: AtlasCatalog = .current
    ) -> [Recommendation] {
        let profile = MacLocalModelProfile.forMemoryGB(query.memoryGB)
        let allowLowRAMCPUOnly = !profile.supportsLocalModels && query.memoryGB >= 8
        guard profile.supportsLocalModels || allowLowRAMCPUOnly else { return [] }

        let langs = normalizedLanguages(query.languages)
        let effectiveScripts = effectiveScripts(for: query.scripts, languages: langs)
        let nonLatin = hasNonLatinScript(effectiveScripts)
        let wantsHandwriting = query.kinds.contains(.handwritten) || query.kinds.contains(.mixed)
        let wantsNewspapers = query.kinds.contains(.newspapers) || query.kinds.contains(.clippings)
        // A specialist that reads handwriting may take a mixed page without a separate mixed benchmark.
        var requestedKinds = Set(query.kinds.map(\.rawValue))
        if query.kinds.contains(.mixed) { requestedKinds.insert(PageKindName.handwritten.rawValue) }
        let wantsTypewritten = query.kinds.contains(.typewritten)
        let isHistoricalEra = query.era == "earlyModern" || query.era == "medieval" || query.era == "ancient"

        let eligible = catalog.localModels.filter { entry in
            let isTesseractCPU = entry.runtimeKind == .tesseract
            let isIndraCPU = entry.runtimeKind == .indraCPU
            let isLowRAMCPU = isTesseractCPU || isIndraCPU
            let effectiveCeiling = (isLowRAMCPU && query.memoryGB >= 8)
                ? max(profile.memoryCeilingGB, 1.2)
                : profile.memoryCeilingGB
            guard query.memoryGB >= entry.minMemoryGB, entry.peakGB <= effectiveCeiling else { return false }
            if entry.roles.contains("demoted") { return false }
            if allowLowRAMCPUOnly && !isLowRAMCPU { return false }
            let installed = query.installedModelIDs.contains(entry.id)
            if query.installedOnly && !installed { return false }
            let fitsWriting = !effectiveScripts.isDisjoint(with: entry.strengthScripts)
                || !langs.isDisjoint(with: entry.strengthLanguages)
            if entry.roles.contains("indic") && (effectiveScripts.isEmpty
                || !effectiveScripts.isSubset(of: entry.strengthScripts)
                || !query.kinds.isSubset(of: [.printed])) { return false }
            if entry.roles.contains("bodyOnly") && wantsNewspapers { return false }
            if entry.roles.contains("newspaperColumnControl") && !wantsNewspapers { return false }
            if isTesseractCPU && wantsHandwriting && entry.handwrittenNES == 0 { return false }
            if isIndraCPU && nonLatin && !fitsWriting { return false }
            if entry.roles.contains("scriptSpecialist") {
                if !fitsWriting || (effectiveScripts.isEmpty && langs.isEmpty) { return false }
                if isTesseractCPU, !langs.isEmpty, !entry.strengthLanguages.isEmpty,
                   langs.isDisjoint(with: entry.strengthLanguages.map { $0.lowercased() }) {
                    return false
                }
            }
            if entry.roles.contains("historical") && (!fitsWriting || !isHistoricalEra) { return false }
            if entry.requiresNonCommercialClickThrough && !query.allowNonCommercial && !installed {
                return false
            }
            return true
        }

        let scored: [Recommendation] = eligible.map { entry in
            let installed = query.installedModelIDs.contains(entry.id)
            var score: Double
            if wantsHandwriting {
                // Do not substitute print/overall NES when a specialist has no handwriting measurement.
                score = entry.handwrittenNES > 0 ? entry.handwrittenNES : 0.0
            } else {
                score = entry.overallNES
            }
            var reasons: [String] = []

            let matchedLangs = langs.intersection(Set(entry.strengthLanguages.map { $0.lowercased() }))
            let matchedScripts = effectiveScripts.intersection(Set(entry.strengthScripts))
            let matchedKinds = requestedKinds.intersection(entry.strengthKinds)

            let languageCompatible = langs.isEmpty || entry.strengthLanguages.isEmpty || !matchedLangs.isEmpty
            // Catalog v1 stores absence of an 96-page-benchmark handwriting score as zero. A named script
            // specialist still qualifies on its declared material, with no benchmark points awarded.
            let matchesWriting = effectiveScripts.isEmpty ? !matchedLangs.isEmpty : !matchedScripts.isEmpty
            let supportsHandwriting = entry.handwrittenNES > 0
                || (matchesWriting && entry.strengthKinds.contains(PageKindName.handwritten.rawValue))
            let handwritingCompatible = !wantsHandwriting || supportsHandwriting
            let kindCompatible = query.kinds.isEmpty || entry.strengthKinds.isEmpty || !matchedKinds.isEmpty
            let hasVerifiedScriptBenchmark = entry.scoreBasis == "scriptBenchmark"
            let matchesLowRAMTesseractSpecialist = allowLowRAMCPUOnly
                && entry.runtimeKind == .tesseract
                && hasVerifiedScriptBenchmark
                && !matchedLangs.isEmpty
                && entry.strengthLanguages.count <= 2
                && handwritingCompatible && kindCompatible
            let matchesPrintedIndicSpecialty = (
                ((entry.roles.contains("indic") || entry.roles.contains("dedicatedScript"))
                    && hasVerifiedScriptBenchmark
                    && (!matchedScripts.isEmpty || !matchedLangs.isEmpty)
                    && languageCompatible && handwritingCompatible && kindCompatible)
                || matchesLowRAMTesseractSpecialist
            )
            if !matchedScripts.isEmpty {
                score += 4.0
                if entry.roles.contains("indic") { reasons.append("measured on this Indic script in print") }
                else if entry.roles.contains("dedicatedScript") || entry.roles.contains("scriptSpecialist") {
                    reasons.append("script specialist for this collection")
                }
            } else if nonLatin && !entry.roles.contains("nonLatin") && !entry.roles.contains("scriptSpecialist") {
                // Penalize Latin-only or narrow-script models on unmeasured non-Latin scripts.
                score -= 12.0
            }

            if !matchedLangs.isEmpty {
                score += 2.0
                if entry.runtimeKind == .tesseract && entry.strengthLanguages.count <= 2 {
                    score += 2.0
                }
            }

            if !matchedKinds.isEmpty {
                score += 2.0
                if wantsHandwriting && entry.roles.contains("handwriting") {
                    score += 2.5
                    reasons.append(entry.handwrittenNES > 0 ? "strong handwriting accuracy" : "supports handwriting")
                }
                if wantsNewspapers && entry.roles.contains("newspapers") {
                    score += 2.5
                    reasons.append("measured on newspaper layouts")
                }
                if wantsTypewritten && entry.roles.contains("typewritten") {
                    score += 1.5
                }
            }

            if let era = query.era, entry.strengthEras.contains(era) {
                score += 1.5
                if isHistoricalEra && entry.roles.contains("historical") {
                    score += 6.0
                    reasons.append("historical print & manuscript specialist")
                }
            }

            if installed {
                // Slight tie-breaker so an already-downloaded top-tier model avoids unnecessary downloads.
                score += 0.5
            }

            let reason = reasons.isEmpty
                ? entry.atlasSummary
                : reasons.joined(separator: ", ")
            return Recommendation(model: entry, score: score, isInstalled: installed, reason: reason,
                                  matchesPrintedIndicSpecialty: matchesPrintedIndicSpecialty,
                                  supportsHandwriting: supportsHandwriting)
        }

        // Strict weak ordering across three explicit bands:
        // 1. Indic script specialty matches (no comparable 96-page overall score).
        // 2. Leading non-specialty candidates within `scoreNoiseFloor` of the top score,
        //    broken by installed status, generalist breadth over compact models, speed, then score.
        // 3. Remaining candidates strictly by score, installed status, speed, then id.
        let indicMatches = scored.filter(\.matchesPrintedIndicSpecialty).sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.isInstalled != rhs.isInstalled { return lhs.isInstalled }
            if lhs.model.secondsPerPage != rhs.model.secondsPerPage {
                return lhs.model.secondsPerPage < rhs.model.secondsPerPage
            }
            return lhs.model.id < rhs.model.id
        }
        let nonIndic = scored.filter { !$0.matchesPrintedIndicSpecialty }
        guard let topScore = nonIndic.map(\.score).max() else { return indicMatches }
        let floorCut = topScore - scoreNoiseFloor
        let topBand = nonIndic.filter { $0.score >= floorCut }.sorted { lhs, rhs in
            if lhs.isInstalled != rhs.isInstalled { return lhs.isInstalled }
            let lhsGen = lhs.model.roles.contains("generalist")
            let rhsGen = rhs.model.roles.contains("generalist")
            if lhsGen != rhsGen { return lhsGen }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.model.secondsPerPage != rhs.model.secondsPerPage {
                return lhs.model.secondsPerPage < rhs.model.secondsPerPage
            }
            return lhs.model.id < rhs.model.id
        }
        let restBand = nonIndic.filter { $0.score < floorCut }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.isInstalled != rhs.isInstalled { return lhs.isInstalled }
            if lhs.model.secondsPerPage != rhs.model.secondsPerPage {
                return lhs.model.secondsPerPage < rhs.model.secondsPerPage
            }
            return lhs.model.id < rhs.model.id
        }
        let ranked = indicMatches + topBand + restBand
        // Prefer a suitable script specialist over a known Latin-only reader on other scripts.
        // The catalog lists strengths for multilingual models without claiming exhaustive coverage.
        guard nonLatin, ranked.contains(where: { rec in
            (rec.model.roles.contains("scriptSpecialist") || rec.matchesPrintedIndicSpecialty)
                && (!wantsHandwriting || rec.supportsHandwriting)
                && (requestedKinds.isEmpty || !requestedKinds.isDisjoint(with: rec.model.strengthKinds))
                && !effectiveScripts.isDisjoint(with: rec.model.strengthScripts)
        }) else { return ranked }
        let incompatibleIDs = Set(ranked.compactMap { rec in
            let scripts = Set(rec.model.strengthScripts)
            return !rec.model.roles.contains("nonLatin") && !scripts.isEmpty && !hasNonLatinScript(scripts)
                && effectiveScripts.isDisjoint(with: scripts) ? rec.id : nil
        })
        return ranked.filter { !incompatibleIDs.contains($0.id) } + ranked.filter { incompatibleIDs.contains($0.id) }
    }

    /// Picks the best already-installed local model ID for a specific page kind (used by both
    /// Process Files page-kind routing and Scanned PDFs auto item-kind routing).
    public static func bestInstalledModelID(
        for kind: PageKindName,
        installedModelIDs: Set<String>,
        memoryGB: Double = MacLocalModelProfile.physicalMemoryGB(),
        languages: [String] = [],
        scripts: [String] = [],
        era: String? = nil,
        catalog: AtlasCatalog = .current
    ) -> String? {
        guard !installedModelIDs.isEmpty else { return nil }
        var query = Query(
            languages: languages,
            scripts: scripts,
            era: era,
            kinds: [kind],
            memoryGB: memoryGB,
            installedModelIDs: installedModelIDs,
            allowNonCommercial: true
        )
        query.installedOnly = true
        let requiresHandwriting = (kind == .handwritten || kind == .mixed)
        return recommend(for: query, catalog: catalog)
            .first { rec in
                rec.isInstalled && (!requiresHandwriting || rec.supportsHandwriting)
            }?
            .model.id
    }

    private static func normalizedLanguages(_ languages: [String]) -> Set<String> {
        Set(languages.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    }

    private static func effectiveScripts(for scripts: [String], languages: Set<String>) -> Set<String> {
        scripts.isEmpty ? WritingCatalog.typicalScripts(for: Array(languages)) : Set(scripts)
    }

    private static func hasNonLatinScript(_ scripts: Set<String>) -> Bool {
        !scripts.isSubset(of: ["latin", "fraktur", "kurrent"])
    }

    // MARK: - Scanned PDFs mixed-batch auto-routing (F29)

    /// All page kinds evaluated by Scanned PDFs automatic item-kind routing
    /// (the 4 classifier kinds + layout-detected newspapers).
    public static let scannedPDFRoutableKinds: [PageKindName] = [
        .typewritten, .printed, .handwritten, .forms, .newspapers
    ]

    /// Fallback routing kind matching `PageKindName.routingKind` in the app.
    public static func fallbackRoutingKind(for kind: PageKindName) -> PageKindName {
        switch kind {
        case .handwritten, .typewritten, .printed, .forms: return kind
        case .newspapers, .clippings: return .printed
        case .registers: return .forms
        case .mixed: return .handwritten
        }
    }

    /// Routable kinds have their own reader choice. Only kinds without their own choice inherit one.
    public static func scannedPDFOverride<Value>(for kind: PageKindName,
                                                  in overrides: [PageKindName: Value]) -> Value? {
        if scannedPDFRoutableKinds.contains(kind) { return overrides[kind] }
        return overrides[kind] ?? overrides[fallbackRoutingKind(for: kind)]
    }

    /// Resolves the best reader tag for a single detected page `kind` in Scanned PDFs mode
    /// (W50.beta2-proc-r8-flexible-local-atlas, F29).
    ///
    /// - Explicit per-kind overrides in `explicitOverrides` always win.
    /// - Clean typewritten pages with Latin or unspecified writing route to `appleVisionTag`.
    /// - If the default reader is off-Mac (subscription / cloud API) and `!pagesStayOnMac`,
    ///   keep `defaultReaderTag` for harder kinds (handwriting, newspapers, printed books, forms).
    /// - Otherwise, pick the strongest installed local model via `bestInstalledModelID`,
    ///   encoded with `managedTagPrefix` (default `"managed|"`).
    public static func scannedPDFReaderTag(
        for kind: PageKindName,
        defaultReaderTag: String,
        defaultReadsOnThisMac: Bool,
        explicitOverrides: [PageKindName: String] = [:],
        installedModelIDs: Set<String>,
        memoryGB: Double = MacLocalModelProfile.physicalMemoryGB(),
        pagesStayOnMac: Bool = true,
        languages: [String] = [],
        scripts: [String] = [],
        era: String? = nil,
        appleVisionTag: String = "appleVision",
        managedTagPrefix: String = "managed|",
        catalog: AtlasCatalog = .current
    ) -> String {
        if let explicit = scannedPDFOverride(for: kind, in: explicitOverrides), !explicit.isEmpty {
            return explicit
        }
        if kind == .typewritten,
           !hasNonLatinScript(effectiveScripts(for: scripts, languages: normalizedLanguages(languages))) {
            return appleVisionTag
        }
        if !pagesStayOnMac && !defaultReadsOnThisMac {
            return defaultReaderTag
        }
        if let bestID = bestInstalledModelID(
            for: kind,
            installedModelIDs: installedModelIDs,
            memoryGB: memoryGB,
            languages: languages,
            scripts: scripts,
            era: era,
            catalog: catalog
        ) {
            return managedTagPrefix + bestID
        }
        return defaultReaderTag
    }

    /// Computes the full effective `[PageKindName: String]` override map for a Scanned PDFs run
    /// (excluding entries that match `defaultReaderTag`).
    public static func scannedPDFKindReaderTags(
        autoRoute: Bool,
        defaultReaderTag: String,
        defaultReadsOnThisMac: Bool,
        explicitOverrides: [PageKindName: String] = [:],
        installedModelIDs: Set<String>,
        memoryGB: Double = MacLocalModelProfile.physicalMemoryGB(),
        pagesStayOnMac: Bool = true,
        languages: [String] = [],
        scripts: [String] = [],
        era: String? = nil,
        appleVisionTag: String = "appleVision",
        managedTagPrefix: String = "managed|",
        catalog: AtlasCatalog = .current
    ) -> [PageKindName: String] {
        guard autoRoute else { return explicitOverrides }
        var out: [PageKindName: String] = [:]
        for kind in scannedPDFRoutableKinds {
            let tag = scannedPDFReaderTag(
                for: kind,
                defaultReaderTag: defaultReaderTag,
                defaultReadsOnThisMac: defaultReadsOnThisMac,
                explicitOverrides: explicitOverrides,
                installedModelIDs: installedModelIDs,
                memoryGB: memoryGB,
                pagesStayOnMac: pagesStayOnMac,
                languages: languages,
                scripts: scripts,
                era: era,
                appleVisionTag: appleVisionTag,
                managedTagPrefix: managedTagPrefix,
                catalog: catalog
            )
            if tag != defaultReaderTag {
                out[kind] = tag
            }
        }
        // Process Files also uses this map and collapses newspapers into printed for fallback.
        // Record an explicit newspaper choice when that fallback would select a different reader.
        if out[.newspapers] == nil, out[.printed] != nil {
            out[.newspapers] = defaultReaderTag
        }
        return out
    }
}
