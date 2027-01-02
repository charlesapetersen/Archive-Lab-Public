import CryptoKit
import Foundation

/// Runtime backend family for an app-managed local model (W52.proc-local-runtime-mlx-specialists).
/// Preserves the single-supervisor residency model across MLX and upcoming non-MLX specialist runtimes.
public enum LocalModelRuntimeKind: String, Codable, Hashable, CaseIterable, Sendable {
    case mlxStandard = "mlx-standard"
    case mlxCompact = "mlx-compact"
    case krakenCPU = "kraken-cpu"
    case llamaGGUF = "llama-gguf"
    case onnx = "onnx"
    case tesseract = "tesseract"
    case indraCPU = "indra-cpu"

    public var isMLX: Bool { self == .mlxStandard || self == .mlxCompact }
    public var requiresCompactMLXRuntime: Bool { self == .mlxCompact }

    public var displayName: String {
        switch self {
        case .mlxStandard: "MLX (standard)"
        case .mlxCompact: "MLX (compact)"
        case .krakenCPU: "Kraken (CPU)"
        case .llamaGGUF: "llama.cpp (GGUF)"
        case .onnx: "ONNX Runtime"
        case .tesseract: "Tesseract"
        case .indraCPU: "Indra (CPU)"
        }
    }
}

/// Versioned Historian's Atlas & benchmark data catalog (`atlas-catalog.json`), bundled in `ProcessorCore`
/// with a bundle checksum, authenticated background updates, schema validation, and offline fallback
/// (W50.beta2-proc-r8-flexible-local-atlas, F1 & F13).
public struct AtlasCatalog: Codable, Equatable, Sendable {
    public static let supportedSchemaVersion = 1

    public struct LanguageGuidanceData: Codable, Equatable, Sendable {
        public let broaderExamples: [String]
        public let limitedExamples: [String]
        public let strataCounts: [String: Int]
        public let sampleNotes: [String: String]

        public init(broaderExamples: [String], limitedExamples: [String],
                    strataCounts: [String: Int] = [:], sampleNotes: [String: String] = [:]) {
            self.broaderExamples = broaderExamples
            self.limitedExamples = limitedExamples
            self.strataCounts = strataCounts
            self.sampleNotes = sampleNotes
        }
    }

    public struct ScriptGuidanceData: Codable, Equatable, Sendable {
        public let measured: [String]
        public let strataCounts: [String: Int]

        public init(measured: [String], strataCounts: [String: Int] = [:]) {
            self.measured = measured
            self.strataCounts = strataCounts
        }
    }

    public struct LocalModelEntry: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let benchmarkRouteID: String
        public let name: String
        public let precision: String
        public let runtimeKind: LocalModelRuntimeKind?
        public let minMemoryGB: Double
        public let peakGB: Double
        public let downloadGB: Double
        public let installedGB: Double?
        public let stagingGB: Double?
        public let secondsPerPage: Double
        public let overallNES: Double
        public let printedNES: Double?
        public let typewrittenNES: Double?
        public let handwrittenNES: Double
        /// Provenance of the catalog's numeric scores (`"96-page-benchmark"` for the archival Mac comparison,
        /// `"scriptBenchmark"` for Mac-verified script specialists with benchmark transfer, else `nil`).
        public let scoreBasis: String?
        public var hasComparableMacScore: Bool {
            scoreBasis == "96-page-benchmark" || scoreBasis == "96-page-benchmark"
        }

        public let roles: [String]
        public let strengthLanguages: [String]
        public let strengthScripts: [String]
        public let strengthKinds: [String]
        public let strengthEras: [String]
        public let requiresNonCommercialClickThrough: Bool
        public let licenseCategory: String?
        public let overlapCaveat: String?
        public let atlasSummary: String

        public var effectiveRuntimeKind: LocalModelRuntimeKind { runtimeKind ?? .mlxStandard }
        public var effectiveInstalledGB: Double { installedGB ?? downloadGB }
        public var effectiveStagingGB: Double { stagingGB ?? downloadGB }

        public init(id: String, benchmarkRouteID: String, name: String, precision: String,
                    runtimeKind: LocalModelRuntimeKind? = nil,
                    minMemoryGB: Double, peakGB: Double, downloadGB: Double,
                    installedGB: Double? = nil, stagingGB: Double? = nil,
                    secondsPerPage: Double,
                    overallNES: Double, printedNES: Double? = nil, typewrittenNES: Double? = nil,
                    handwrittenNES: Double, scoreBasis: String? = nil, roles: [String],
                    strengthLanguages: [String], strengthScripts: [String],
                    strengthKinds: [String], strengthEras: [String],
                    requiresNonCommercialClickThrough: Bool,
                    licenseCategory: String? = nil, overlapCaveat: String? = nil,
                    atlasSummary: String) {
            self.id = id
            self.benchmarkRouteID = benchmarkRouteID
            self.name = name
            self.precision = precision
            self.runtimeKind = runtimeKind
            self.minMemoryGB = minMemoryGB
            self.peakGB = peakGB
            self.downloadGB = downloadGB
            self.installedGB = installedGB
            self.stagingGB = stagingGB
            self.secondsPerPage = secondsPerPage
            self.overallNES = overallNES
            self.printedNES = printedNES
            self.typewrittenNES = typewrittenNES
            self.handwrittenNES = handwrittenNES
            self.scoreBasis = scoreBasis
            self.roles = roles
            self.strengthLanguages = strengthLanguages
            self.strengthScripts = strengthScripts
            self.strengthKinds = strengthKinds
            self.strengthEras = strengthEras
            self.requiresNonCommercialClickThrough = requiresNonCommercialClickThrough
            self.licenseCategory = licenseCategory
            self.overlapCaveat = overlapCaveat
            self.atlasSummary = atlasSummary
        }
    }

    /// Measurements only. The app keeps each runnable route's identity and access restrictions in its built-in table.
    public struct ReadingMeasurement: Codable, Equatable, Sendable {
        public let id: String
        public let family: String
        public let appRoute: String?
        public let figures: [String: AtlasJSONValue]
        public let cost: AtlasJSONValue?
        public let time: AtlasJSONValue?
    }

    /// Reference rates in dollars per million tokens. An OpenRouter rate is scoped to its measured pin.
    public struct CloudTokenRate: Codable, Equatable, Sendable {
        public struct IntroductoryRate: Codable, Equatable, Sendable {
            public let endsAt: String
            public let inputPer1M: Double
            public let outputPer1M: Double
        }

        public let provider: String
        public let modelID: String
        public let providerTag: String?
        public let precision: String?
        public let inputPer1M: Double
        public let outputPer1M: Double
        public let cachedInputPer1M: Double?
        public let introductory: IntroductoryRate?

        public func effectiveRates(at now: Date) -> (input: Double, output: Double) {
            if let introductory, let end = try? Date.ISO8601FormatStyle().parse(introductory.endsAt), now < end {
                return (introductory.inputPer1M, introductory.outputPer1M)
            }
            return (inputPer1M, outputPer1M)
        }
    }

    public struct CloudPageRate: Codable, Equatable, Sendable {
        public let provider: String
        public let modelID: String
        public let perPageUSD: Double
    }

    public struct ReadQualityCutoffs: Codable, Equatable, Sendable {
        public let visionFlagBelow: Double
        public let newspaperRegionCut: Double
        public let newspaperWholeCut: Double
        public let routeCuts: [String: Double]

        public static let defaults = ReadQualityCutoffs(
            visionFlagBelow: 0.9815,
            newspaperRegionCut: 0.45,
            newspaperWholeCut: 0.20,
            routeCuts: [:]
        )
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case unsupportedSchemaVersion(Int)
        case checksumMismatch(expected: String, actual: String)
        case invalidPayload(String)
    }

    public let schemaVersion: Int
    public let catalogVersion: String
    public let generatedAt: String
    public let atlasStrataCount: Int
    public let sha256: String?
    public let languages: LanguageGuidanceData
    public let scripts: ScriptGuidanceData
    public let localModels: [LocalModelEntry]
    public let cloudTokenRates: [CloudTokenRate]?
    public let cloudPageRates: [CloudPageRate]?
    public let readingMeasurements: [ReadingMeasurement]?
    public let readQualityCutoffs: ReadQualityCutoffs

    public init(schemaVersion: Int, catalogVersion: String, generatedAt: String,
                atlasStrataCount: Int, sha256: String?, languages: LanguageGuidanceData,
                scripts: ScriptGuidanceData, localModels: [LocalModelEntry],
                readQualityCutoffs: ReadQualityCutoffs, readingMeasurements: [ReadingMeasurement]? = nil,
                cloudTokenRates: [CloudTokenRate]? = nil, cloudPageRates: [CloudPageRate]? = nil) {
        self.schemaVersion = schemaVersion
        self.catalogVersion = catalogVersion
        self.generatedAt = generatedAt
        self.atlasStrataCount = atlasStrataCount
        self.sha256 = sha256
        self.languages = languages
        self.scripts = scripts
        self.localModels = localModels
        self.cloudTokenRates = cloudTokenRates
        self.cloudPageRates = cloudPageRates
        self.readingMeasurements = readingMeasurements
        self.readQualityCutoffs = readQualityCutoffs
    }

    /// Decodes and validates a catalog payload. The bundled resource also checks its build-time checksum.
    /// Remote and cached catalogs must authenticate their bytes before calling this method.
    public static func decodeAndValidate(
        data: Data,
        expectedBytesSHA256: String? = nil,
        requireChecksum: Bool = false
    ) throws -> AtlasCatalog {
        let trimmedHash = expectedBytesSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if requireChecksum || !trimmedHash.isEmpty {
            guard isSHA256Hex(trimmedHash) else {
                throw ValidationError.invalidPayload("missing or malformed SHA-256 checksum")
            }
            let actual = sha256Hex(of: data)
            guard actual == trimmedHash else {
                throw ValidationError.checksumMismatch(expected: trimmedHash, actual: actual)
            }
        }
        let catalog = try JSONDecoder().decode(AtlasCatalog.self, from: data)
        try catalog.validate()
        return catalog
    }

    private static func isSHA256Hex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public func validate() throws {
        // The compiled fallback intentionally contains guidance but no measured models.
        if self == Self.fallbackBuiltIn { return }
        guard schemaVersion == Self.supportedSchemaVersion else {
            throw ValidationError.unsupportedSchemaVersion(schemaVersion)
        }
        guard !catalogVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.invalidPayload("catalogVersion is empty")
        }
        guard (try? Date.ISO8601FormatStyle().parse(generatedAt)) != nil, atlasStrataCount > 0 else {
            throw ValidationError.invalidPayload("invalid catalog date or strata count")
        }
        // The generator checks the canonical payload digest. At runtime the
        // resource checksum or the remote signature authenticates the exact bytes.
        if let sha256, !Self.isSHA256Hex(sha256) {
            throw ValidationError.invalidPayload("malformed embedded SHA-256")
        }
        guard !languages.broaderExamples.isEmpty else {
            throw ValidationError.invalidPayload("languages.broaderExamples is empty")
        }
        guard !scripts.measured.isEmpty else {
            throw ValidationError.invalidPayload("scripts.measured is empty")
        }
        guard !localModels.isEmpty else {
            throw ValidationError.invalidPayload("localModels is empty")
        }
        guard Set(localModels.map(\.id)).count == localModels.count,
              localModels.allSatisfy({ entry in
                  !entry.id.isEmpty && entry.minMemoryGB > 0 && entry.peakGB > 0 && entry.downloadGB > 0
                      && (entry.installedGB.map { $0.isFinite && $0 > 0 } ?? true)
                      && (entry.stagingGB.map { $0.isFinite && $0 > 0 } ?? true)
                      && entry.overallNES.isFinite && entry.overallNES >= 0 && entry.overallNES <= 100
                      && entry.handwrittenNES.isFinite && entry.handwrittenNES >= 0 && entry.handwrittenNES <= 100
                      && (entry.printedNES.map { $0.isFinite && $0 >= 0 && $0 <= 100 } ?? true)
                      && (entry.typewrittenNES.map { $0.isFinite && $0 >= 0 && $0 <= 100 } ?? true)
              }),
              readingMeasurements.map({ Set($0.map(\.id)).count == $0.count }) ?? true else {
            throw ValidationError.invalidPayload("duplicate or invalid reader rows")
        }
        if let rates = cloudTokenRates {
            let keys = rates.map { [$0.provider, $0.modelID, $0.providerTag ?? "", $0.precision ?? ""] }
            guard Set(keys).count == rates.count, rates.allSatisfy({ rate in
                rate.inputPer1M.isFinite && rate.inputPer1M > 0
                    && rate.outputPer1M.isFinite && rate.outputPer1M > 0
                    && (rate.cachedInputPer1M.map { $0.isFinite && $0 >= 0 && $0 <= rate.inputPer1M } ?? true)
                    && (rate.introductory.map {
                        (try? Date.ISO8601FormatStyle().parse($0.endsAt)) != nil
                            && $0.inputPer1M > 0 && $0.inputPer1M <= rate.inputPer1M
                            && $0.outputPer1M > 0 && $0.outputPer1M <= rate.outputPer1M
                    } ?? true)
                    && (rate.provider == "openrouter" ? rate.providerTag?.isEmpty == false && rate.precision != nil
                        : rate.providerTag == nil && rate.precision == nil)
            }) else { throw ValidationError.invalidPayload("duplicate or invalid token rates") }
        }
        if let rates = cloudPageRates {
            let keys = rates.map { [$0.provider, $0.modelID] }
            guard Set(keys).count == rates.count, rates.allSatisfy({ rate in
                rate.provider == "mistral" && !rate.modelID.isEmpty && rate.perPageUSD.isFinite && rate.perPageUSD > 0
            }) else { throw ValidationError.invalidPayload("duplicate or invalid per-page rates") }
        }
        // Validate read-quality cutoffs stay strictly within (0, 1) so a bad payload can never
        // silence all flags (-1) or flag every page (2).
        let cuts = readQualityCutoffs
        guard cuts.visionFlagBelow > 0 && cuts.visionFlagBelow < 1,
              cuts.newspaperRegionCut > 0 && cuts.newspaperRegionCut < 1,
              cuts.newspaperWholeCut > 0 && cuts.newspaperWholeCut < 1,
              cuts.routeCuts.values.allSatisfy({ $0 > 0 && $0 < 1 }) else {
            throw ValidationError.invalidPayload("readQualityCutoffs out of (0, 1) range")
        }
    }

    /// Single acceptance rule shared by both remote refresh and startup cache loading:
    /// candidate must be strictly newer (by ISO-8601 `generatedAt` timestamp, ordering intra-day
    /// revisions) with at most one day of clock skew. New evidence can retract earlier strata.
    public static func shouldAccept(_ candidate: AtlasCatalog, over current: AtlasCatalog, now: Date = Date()) -> Bool {
        let style = Date.ISO8601FormatStyle()
        guard candidate.atlasStrataCount > 0,
              let date = try? style.parse(candidate.generatedAt),
              let currentDate = try? style.parse(current.generatedAt) else { return false }
        return date > currentDate && date <= now.addingTimeInterval(24 * 60 * 60)
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Bundled & live store

    /// Bundled catalog compiled into `ProcessorCore`'s module resources (offline fallback).
    public static let bundled: AtlasCatalog = {
        if let url = Bundle.module.url(forResource: "atlas-catalog", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let sidecar = try? String(contentsOf: url.appendingPathExtension("sha256"), encoding: .utf8),
           let hash = sidecar.split(whereSeparator: \.isWhitespace).first.map(String.init),
           let decoded = try? decodeAndValidate(data: data, expectedBytesSHA256: hash, requireChecksum: true) {
            return decoded
        }
        return fallbackBuiltIn
    }()

    /// Minimal compiled fallback used only if the bundled JSON resource cannot be loaded.
    public static let fallbackBuiltIn = AtlasCatalog(
        schemaVersion: supportedSchemaVersion,
        catalogVersion: "builtin-fallback",
        generatedAt: "2026-12-27T00:00:00Z",
        atlasStrataCount: 0,
        sha256: nil,
        languages: LanguageGuidanceData(
            broaderExamples: ["en", "de"],
            limitedExamples: ["nl", "es", "pt", "ar", "ru", "grc", "he", "zh", "ja", "fa", "ko", "jv"]
        ),
        scripts: ScriptGuidanceData(
            measured: ["latin", "kurrent", "fraktur", "arabic", "cyrillic", "greek", "hebrew",
                       "chinese", "devanagari", "japanese", "persianOttomanUrdu", "korean", "Java"]
        ),
        localModels: [],
        readQualityCutoffs: .defaults
    )

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var overrideCatalog: AtlasCatalog?

        var current: AtlasCatalog {
            lock.lock()
            defer { lock.unlock() }
            return overrideCatalog ?? AtlasCatalog.bundled
        }

        func install(_ catalog: AtlasCatalog?) {
            lock.lock()
            overrideCatalog = catalog
            lock.unlock()
        }
    }

    private static let store = Store()

    /// Active catalog used across `WritingCatalog`, local model routing, and read-quality cutoffs.
    /// Defaults to `bundled`; updated quietly in memory when a validated newer cached/remote catalog loads.
    public static var current: AtlasCatalog { store.current }

    /// Installs a validated catalog (from disk cache or background refresh) or resets to `bundled` when `nil`.
    public static func install(_ catalog: AtlasCatalog?) {
        store.install(catalog)
    }

    // MARK: - Derived sets & helpers

    public var broaderLanguageSet: Set<String> {
        Set(languages.broaderExamples.map { $0.lowercased() })
    }

    public var limitedLanguageSet: Set<String> {
        Set(languages.limitedExamples.map { $0.lowercased() }).subtracting(broaderLanguageSet)
    }

    public var allMeasuredLanguages: Set<String> {
        broaderLanguageSet.union(limitedLanguageSet)
    }

    public var measuredScriptSet: Set<String> {
        Set(scripts.measured)
    }

    public func sampleNote(forLanguage code: String) -> String? {
        languages.sampleNotes[code.lowercased()]
    }

    public func localModel(id: String) -> LocalModelEntry? {
        localModels.first { $0.id == id }
    }

    public func localModel(benchmarkRouteID: String) -> LocalModelEntry? {
        localModels.first { $0.benchmarkRouteID == benchmarkRouteID }
    }
}
