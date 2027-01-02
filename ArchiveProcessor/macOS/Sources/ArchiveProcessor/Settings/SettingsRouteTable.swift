import Foundation
import ProcessorCore

// MARK: - The settings rule table (W46.settings-solver)

typealias JSONValue = AtlasJSONValue

/// `segbench-results/settings-routes.json`, written by `scripts/segbench/settings_routes.py` from the bench's result
/// files and bundled straight from there (`project.yml`), so a rebuilt table reaches the app on its next build. The
/// schema is `execution-plans/processing-review/13-stage-rules/00-index.md` §"The table schema".
struct SettingsRouteTable: Decodable, Sendable {
    static let supportedVersions: Set<Int> = [1]
    /// The app's copy (`settings_routes.py` `APP_OUT`): only the rows the Processor can run or use; every measured row
    /// stays in `settings-routes.json` and on ArchiveOCRBench (owner, 2026-11-24, W49.proc-pipeline-prune-ok 3).
    static let resourceName = "settings-routes-app"

    let version: Int
    let built: String
    private(set) var stages: [Stage]
    /// Readers trained on similar material (W52.bench-indomain-candidate-recs): advice, never a route the solver ranks.
    let inDomainCandidates: [InDomainCandidate]?

    enum CodingKeys: String, CodingKey {
        case version, built, stages
        case inDomainCandidates = "in_domain_candidates"
    }

    struct Stage: Decodable, Sendable {
        let id: String
        let name: String
        let unit: String
        let choice: Bool
        let kinds: [String]
        /// Reading: the public strata each kind is scored on (`forms` → L4, `newspapers` → L9), beside its `source`.
        let kindStrataTable: [String: JSONValue]?
        let fallback: String?
        fileprivate(set) var routes: [Route]
        /// The stage's decision note, the file the settings sheet names as its source.
        let note: String?
        let metric: Metric?
        /// The stage's rules, as the settings sheet's rules tab shows them (W46.settings-sheet).
        let rules: [Rule]
        /// Segmentation: every pair of routes compared page by page on the same windows, with its paired interval
        /// (`segbench-results/seg-pair-ties.json`, W46.seg-truth-audit). Empty on every other stage.
        let pairs: [Pair]

        /// `a` minus `b` in points of test-box pages exact, its paired 95% interval over the truth's documents, and
        /// whether that interval holds 0 (the tie).
        struct Pair: Decodable, Sendable {
            let a: String
            let b: String
            let delta: Double
            let lo: Double
            let hi: Double
            let documents: Int
            let tie: Bool

            /// "+1.23 [−4.23, +6.29] over 142 documents"
            var citation: String {
                func f(_ x: Double) -> String { (x < 0 ? "−" : "+") + String(format: "%.2f", abs(x)) }
                return "\(f(delta)) [\(f(lo)), \(f(hi))] over \(documents) documents"
            }
        }

        /// The pair read as `a` minus `b`, whichever way the table holds it; nil when it was not measured.
        func pair(_ a: String, _ b: String) -> Pair? {
            if let p = pairs.first(where: { $0.a == a && $0.b == b }) { return p }
            guard let p = pairs.first(where: { $0.a == b && $0.b == a }) else { return nil }
            return Pair(a: a, b: b, delta: -p.delta, lo: -p.hi, hi: -p.lo, documents: p.documents, tie: p.tie)
        }

        struct Metric: Decodable, Sendable {
            let id: String
            let label: String
        }

        /// A rule with its measured source; `switchSetting` is the one switch the owner ruled for it, if any.
        struct Rule: Decodable, Sendable {
            let id: String
            let text: String
            let source: String?
            let switchSetting: Switch?

            struct Switch: Decodable, Sendable {
                let id: String
                let label: String
                let defaultValue: Bool

                enum CodingKeys: String, CodingKey {
                    case id, label
                    case defaultValue = "default"
                }
            }

            enum CodingKeys: String, CodingKey {
                case id, text, source
                case switchSetting = "switch"
            }
        }

        enum CodingKeys: String, CodingKey {
            case id, name, unit, choice, kinds, fallback, routes, note, metric, rules, pairs
            case kindStrataTable = "kind_strata"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            unit = try c.decode(String.self, forKey: .unit)
            choice = try c.decode(Bool.self, forKey: .choice)
            kinds = try c.decode([String].self, forKey: .kinds)
            kindStrataTable = try c.decodeIfPresent([String: JSONValue].self, forKey: .kindStrataTable)
            fallback = try c.decodeIfPresent(String.self, forKey: .fallback)
            routes = try c.decode([Route].self, forKey: .routes)
            note = try c.decodeIfPresent(String.self, forKey: .note)
            metric = try c.decodeIfPresent(Metric.self, forKey: .metric)
            rules = try c.decodeIfPresent([Rule].self, forKey: .rules) ?? []
            pairs = try c.decodeIfPresent([Pair].self, forKey: .pairs) ?? []
        }

        var kindStrata: [String: [String]] {
            (kindStrataTable ?? [:]).compactMapValues { v in
                v.array?.compactMap { if case .string(let s) = $0 { return s } else { return nil } }
            }
        }

        func route(_ id: String) -> Route? { routes.first { $0.id == id } }
    }

    enum Family: String, Decodable, Sendable {
        case mac, cloud, plan, cluster, manual, kit
    }

    /// What a route needs. Access is any one of a key in `key`, every plan in `plan`, or `cluster`; a row with none of
    /// the three runs on the Mac alone. `mac` means it runs on this Mac, so its memory has to fit.
    struct Needs: Decodable, Sendable, Equatable {
        let key: [String]
        let plan: [String]
        let cluster: Bool
        let gpus: Int?
        let mac: Bool
        let macGB: Double?
        let builtIn: Bool

        enum CodingKeys: String, CodingKey {
            case key, plan, cluster, gpus, mac
            case macGB = "mac_gb"
            case builtIn = "built_in"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decodeIfPresent([String].self, forKey: .key) ?? []
            plan = try c.decodeIfPresent([String].self, forKey: .plan) ?? []
            cluster = try c.decodeIfPresent(Bool.self, forKey: .cluster) ?? false
            gpus = try c.decodeIfPresent(Int.self, forKey: .gpus)
            mac = try c.decodeIfPresent(Bool.self, forKey: .mac) ?? false
            macGB = try c.decodeIfPresent(Double.self, forKey: .macGB)
            builtIn = try c.decodeIfPresent(Bool.self, forKey: .builtIn) ?? false
        }

        fileprivate init(macGB: Double) {
            key = []
            plan = []
            cluster = false
            gpus = nil
            mac = true
            self.macGB = macGB
            builtIn = false
        }

        /// The route is reached some other way than this Mac alone.
        var needsAccess: Bool { !key.isEmpty || !plan.isEmpty || cluster }
    }

    struct Route: Decodable, Sendable {
        let id: String
        let name: String
        let family: Family
        /// The Processor's `provider|model` id when the app offers this route; nil when it does not yet.
        let appRoute: String?

        /// W41.app-openrouter-any: the app route for a user whose keys are `keys`: the row's own, unless the user has
        /// no key for its provider but has an OpenRouter key, which reaches the same model on its maker's endpoint
        /// (`OpenRouterRoute.makerRoutes`; `gemini|gemini-3.8-flash` → `openrouter|google/gemini-3.8-flash`).
        func appRoute(keys: Set<String>) -> String? {
            guard let ar = appRoute, let provider = ar.split(separator: "|").first.map(String.init),
                  !keys.contains(provider), keys.contains("openrouter"),
                  let through = OpenRouterRoute.appRoute(throughOpenRouter: ar) else { return appRoute }
            return through
        }
        let status: String
        let needs: Needs
        fileprivate(set) var figures: [String: JSONValue]
        fileprivate(set) var cost: JSONValue?
        fileprivate(set) var time: JSONValue?
        let memory: JSONValue?
        let caveats: [String]
        let kindRules: [String]
        let fallback: String?
        let conditions: [String]
        /// Dating: the pipeline steps the route serves.
        let step: [Int]?
        /// A cascade: its readers in order, and what sends a page on.
        let stages: [String]?
        let trigger: String?
        /// An after-training row: the trained model's licence, its base model's (W46.kit-licence-statement).
        let licence: String?

        enum CodingKeys: String, CodingKey {
            case id, name, family, status, needs, figures, cost, time, memory, caveats, fallback, conditions, step
            case stages, trigger, licence
            case appRoute = "app_route"
            case kindRules = "kind_rules"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            family = try c.decode(Family.self, forKey: .family)
            appRoute = try c.decodeIfPresent(String.self, forKey: .appRoute)
            status = try c.decode(String.self, forKey: .status)
            needs = try c.decode(Needs.self, forKey: .needs)
            figures = try c.decodeIfPresent([String: JSONValue].self, forKey: .figures) ?? [:]
            cost = try c.decodeIfPresent(JSONValue.self, forKey: .cost)
            time = try c.decodeIfPresent(JSONValue.self, forKey: .time)
            memory = try c.decodeIfPresent(JSONValue.self, forKey: .memory)
            caveats = try c.decodeIfPresent([String].self, forKey: .caveats) ?? []
            kindRules = try c.decodeIfPresent([String].self, forKey: .kindRules) ?? []
            fallback = try c.decodeIfPresent(String.self, forKey: .fallback)
            conditions = try c.decodeIfPresent([String].self, forKey: .conditions) ?? []
            step = try c.decodeIfPresent([Int].self, forKey: .step)
            stages = try c.decodeIfPresent([String].self, forKey: .stages)
            trigger = try c.decodeIfPresent(String.self, forKey: .trigger)
            licence = try c.decodeIfPresent(String.self, forKey: .licence)
        }

        init(localTrial reader: ManagedOCRModel) {
            id = reader.benchmarkRouteID
            name = reader.pick.name
            family = .mac
            appRoute = "managed|\(reader.rawValue)"
            status = "available"
            needs = Needs(macGB: reader.model.peakGB)
            figures = [:]
            cost = nil
            time = .object(["per_unit_s": .number(reader.pick.secondsPerPage)])
            memory = .object(["peak_gb": .number(reader.model.peakGB)])
            caveats = reader.license.caveat.map { [$0] } ?? []
            kindRules = []
            fallback = nil
            conditions = []
            step = nil
            stages = nil
            trigger = nil
            licence = reader.license.category.rawValue
        }

        /// A figure's value: `figures[key].value`, or the figure itself when the table gives a bare number.
        func figure(_ key: String) -> Double? {
            guard let f = figures[key] else { return nil }
            return f.double ?? f["value"]?.double
        }

        /// The strict figure beside a figure's value (reading's `overall`).
        func strict(_ key: String) -> Double? { figures[key]?["strict"]?.double }

        /// Strict NES on one public stratum of the 895 (`figures.public.<stratum>` is `[strict, answered, "a/n"]`).
        /// The pooled L1-L3 figure is `figures.public_L1-L3.value`.
        func publicStrict(_ stratum: String) -> Double? {
            if stratum == "L1-L3" { return figure("public_L1-L3") }
            return figures["public"]?[stratum]?.array?.first?.double
        }

        var listUSDPer1000: Double? { cost?["usd_1000_list"]?.double }
        var batchUSDPer1000: Double? { cost?["usd_1000_batch"]?.double }
        var secondsPerUnit: Double? { time?["per_unit_s"]?.double }
        var pagesPerHourPerGPUSet: Double? { time?["pages_per_hour_per_gpu_set"]?.double }
        /// The memory the route takes on this Mac: the whole process's footprint where it was measured, else the
        /// model's peak (the MLX peak leaves out the process around it: Xiaomi-OCR-0 2.93 GB against 4.46).
        var peakGB: Double? {
            let peak = memory?["peak_gb"]?.double, whole = memory?["whole_process_gb"]?.double
            switch (peak, whole) {
            case let (p?, w?): return max(p, w)
            default: return peak ?? whole
            }
        }

        /// A row the notes keep as a measured floor or a measured loss, never offered (owner call 11 and the notes'
        /// conditions: "not offered …", "never offered …").
        var offered: Bool {
            !conditions.contains { $0.hasPrefix("not offered") || $0.hasPrefix("never offered") }
        }

        /// Owner call 15 reserves previously withheld readers for explicit choice at Advanced where supported.
        /// The "lower-scoring: …" condition is the eligibility marker, independent of the paired verdict.
        var lowerScoring: Bool { conditions.contains { $0.hasPrefix("lower-scoring") } }

        var afterTraining: Bool { status == "after-training" }

        /// A model this Mac has to download first. The table marks the OS's own routes `built_in`; rows with no memory
        /// peak are rules over another route's output (Vision's rule dating, the text page), except the kraken
        /// specialists, which are models whose memory was not tabulated ("where installed", note 04 §9).
        var needsDownload: Bool {
            family == .mac && !needs.builtIn && (peakGB.map { $0 > 0 } == true || id.hasPrefix("kraken-"))
        }
    }

    func stage(_ id: String) -> Stage? { stages.first { $0.id == id } }

    // MARK: Loading

    static func decode(_ data: Data) throws -> SettingsRouteTable {
        try JSONDecoder().decode(SettingsRouteTable.self, from: data)
    }

    static func loadBundled(_ bundle: Bundle = .main) throws -> SettingsRouteTable {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try decode(Data(contentsOf: url))
    }

    /// Decoded once; nil when the resource is missing or does not decode (the self-test fails on that).
    static let bundled: SettingsRouteTable? = try? loadBundled()

    /// One snapshot for a sheet or job. Pairwise tests only apply when the reading scores still match
    /// the bundled measurements used to compute the pairs.
    static func readingSnapshot(catalog: AtlasCatalog = .current) -> (table: SettingsRouteTable, pairs: OCRPairMatrix?)? {
        guard var table = bundled, table.problems().isEmpty else { return nil }
        guard let measurements = catalog.readingMeasurements,
              let reading = table.stages.firstIndex(where: { $0.id == "reading" }) else {
            return (table, OCRPairMatrix.bundled)
        }
        let byID = Dictionary(measurements.map { (atlasReadingID($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        var figuresChanged = false
        for i in table.stages[reading].routes.indices {
            let route = table.stages[reading].routes[i]
            guard let measured = byID[atlasReadingID(route.id)], measured.family == route.family.rawValue,
                  measured.appRoute == route.appRoute, validReadingFigures(measured.figures, for: route) else { continue }
            let updated = route.figures.merging(measured.figures) { previous, update in
                mergingMeasurements(update, over: previous)
            }
            figuresChanged = figuresChanged || route.figures != updated
            table.stages[reading].routes[i].figures = updated
            if let cost = measured.cost, validReadingCost(cost, for: route) {
                table.stages[reading].routes[i].cost = mergingMeasurements(cost, over: route.cost)
            }
            if let pace = measured.time, validReadingPace(pace, for: route) {
                table.stages[reading].routes[i].time = mergingMeasurements(pace, over: route.time)
            }
        }
        return (table, figuresChanged ? nil : OCRPairMatrix.bundled)
    }

    /// The public catalog uses generic site labels for institutional runs.
    /// Normalize both IDs so a refreshed catalog can update either bundled table.
    private static func atlasReadingID(_ id: String) -> String {
        id.split(separator: "-", omittingEmptySubsequences: false).map { part in
            switch part {
            case "farmshare": return "cluster-a"
            case "sherlock": return "cluster-b"
            default: return String(part)
            }
        }.joined(separator: "-")
    }

    private static func mergingMeasurements(_ update: JSONValue, over original: JSONValue?) -> JSONValue {
        guard case .object(let newValues) = update, case .object(var values)? = original else { return update }
        for (key, value) in newValues {
            // Keep a bundled measurement's more detailed wording if its aggregate sample size is unchanged.
            if key == "n", case .string(let count) = value, case .string(let detail)? = values[key],
               detail.hasPrefix(count + " ") { continue }
            if key == "failures", values[key] == nil, value == .object([:]) { continue }
            values[key] = value
        }
        return .object(values)
    }

    private static func validReadingFigures(_ figures: [String: JSONValue], for route: Route) -> Bool {
        let scoreKeys: Set<String> = ["overall", "typewritten", "printed", "handwritten", "hands16", "mixed", "public_L1-L3"]
        guard !figures.isEmpty, Set(figures.keys).isSubset(of: scoreKeys.union(["public"])) else { return false }
        let overall = figures["overall"]
        if route.figure("overall") != nil, overall?.double == nil, overall?["value"]?.double == nil { return false }
        if route.strict("overall") != nil, overall?["strict"]?.double == nil { return false }
        let range = 0.0...100.0
        for (key, row) in figures where key != "public" {
            if let score = row.double {
                if case .object? = route.figures[key] { return false }
                guard range.contains(score) else { return false }
                continue
            }
            guard case .object(let fields) = row, fields["value"] != nil || fields["strict"] != nil,
                  route.figure(key) == nil || fields["value"] != nil,
                  route.strict(key) == nil || fields["strict"] != nil else { return false }
            for (part, value) in fields {
                switch part {
                case "value", "strict":
                    guard value.double.map(range.contains) == true else { return false }
                case "n":
                    guard nonnegativeCount(value) || ratioCount(value) else { return false }
                case "failed":
                    guard nonnegativeCount(value) else { return false }
                case "failures":
                    let categories: Set<String> = ["cap", "empty", "model", "refusal", "transport"]
                    guard case .object(let counts) = value, Set(counts.keys).isSubset(of: categories),
                          counts.values.allSatisfy(nonnegativeCount) else { return false }
                default: return false
                }
            }
        }
        guard let publicFigures = figures["public"] else { return true }
        guard case .object(let strata) = publicFigures, !strata.isEmpty else { return false }
        return strata.allSatisfy { id, row in
            guard id.wholeMatch(of: /[LN][1-9][0-9]*|all/) != nil, let fields = row.array,
                  fields.count == 3, ratioCount(fields[2]) else { return false }
            return fields.prefix(2).allSatisfy { part in
                part.double.map(range.contains) ?? (part == .null)
            }
        }
    }

    private static func nonnegativeCount(_ value: JSONValue) -> Bool {
        value.double.flatMap { Int(exactly: $0) }.map { $0 >= 0 } ?? false
    }

    private static func ratioCount(_ value: JSONValue) -> Bool {
        guard case .string(let count) = value else { return false }
        return count.wholeMatch(of: /[0-9]+\/[0-9]+/) != nil
    }

    private static func validReadingCost(_ cost: JSONValue, for route: Route) -> Bool {
        let keys: Set<String> = ["usd_1000_list", "usd_1000_batch", "api_equivalent_usd_1000", "openrouter_equivalent_usd_1000"]
        guard case .object(let fields) = cost, !fields.isEmpty, Set(fields.keys).isSubset(of: keys),
              keys.allSatisfy({ route.cost?[$0]?.double == nil || fields[$0]?.double != nil }) else { return false }
        return fields.allSatisfy { key, value in
            guard let price = value.double else { return false }
            if key == "usd_1000_list" && price == 0 { return (route.listUSDPer1000 ?? 0) == 0 }
            return price > 0
        }
    }

    private static func validReadingPace(_ time: JSONValue, for route: Route) -> Bool {
        let keys: Set<String> = ["per_unit_s", "pages_per_hour_per_gpu_set"]
        guard case .object(let fields) = time, !fields.isEmpty, Set(fields.keys).isSubset(of: keys),
              keys.allSatisfy({ route.time?[$0]?.double == nil || fields[$0]?.double != nil }) else { return false }
        return fields.values.allSatisfy { ($0.double ?? 0) > 0 }
    }

    /// What would make the solver rank on a figure the table does not hold. Empty means fit to ship.
    func problems() -> [String] {
        var out: [String] = []
        if !Self.supportedVersions.contains(version) { out.append("unknown version \(version)") }
        for id in ["reading", "segmentation", "dating", "entities", "training-kit"] where stage(id) == nil {
            out.append("no \(id) stage")
        }
        for s in stages {
            var seen = Set<String>()
            for r in s.routes where !seen.insert(r.id).inserted { out.append("\(s.id): route \(r.id) twice") }
        }
        return out
    }
}

// MARK: - The pair matrix

/// `segbench-results/ocr-pair-matrix.json` (W46.ocr-pair-matrix): every reading pair's paired gap, a minus b, with its
/// 95% interval, on the 96 (all pages, per kind, hands16) and on the 895 (per stratum, pooled L1-L3). The reading tie
/// is read from here (the owner, 2026-11-11: on the 96 a gap under the pair's floor; the interval makes no tie).
struct OCRPairMatrix: Decodable, Sendable {
    static let resourceName = "ocr-pair-matrix"

    struct Score: Decodable, Sendable {
        let n: Int
        let delta: Double
        let lo: Double?
        let hi: Double?
        let underFloor: Bool

        enum CodingKeys: String, CodingKey {
            case n, delta, lo, hi
            case underFloor = "under_floor"
        }
    }

    struct Pair: Decodable, Sendable {
        let set: String
        let group: String
        let a: String
        let b: String
        let floor: Double
        let strict: Score?
        let answered: Score?
    }

    /// One pair read as `a` minus `b`, whichever way the file holds it.
    struct Gap: Sendable {
        let set: String
        let group: String
        let score: String
        let floor: Double
        let n: Int
        let delta: Double
        let lo: Double?
        let hi: Double?
        let underFloor: Bool

        /// "−0.08 [−1.62, +1.64], n 91, 96-page-benchmark/all/answered"
        var citation: String {
            func f(_ x: Double) -> String { (x < 0 ? "−" : "+") + String(format: "%.2f", abs(x)) }
            let interval = (lo != nil && hi != nil) ? " [\(f(lo!)), \(f(hi!))]" : ""
            return "\(f(delta))\(interval), n \(n), \(set)/\(group)/\(score)"
        }
    }

    let pairs: [Pair]
    private let index: [String: Int]

    enum CodingKeys: String, CodingKey { case pairs }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pairs = try c.decode([Pair].self, forKey: .pairs)
        var index: [String: Int] = [:]
        for (i, p) in pairs.enumerated() { index[Self.key(p.set, p.group, p.a, p.b)] = i }
        self.index = index
    }

    private static func key(_ set: String, _ group: String, _ a: String, _ b: String) -> String {
        "\(set)\u{1}\(group)\u{1}\(a)\u{1}\(b)"
    }

    /// `a` minus `b` on one set, group and score (`strict` or `answered`), or nil when the pair was not measured.
    func gap(_ set: String, _ group: String, _ a: String, _ b: String, score: String) -> Gap? {
        let flipped: Bool
        let pair: Pair
        if let i = index[Self.key(set, group, a, b)] {
            pair = pairs[i]; flipped = false
        } else if let i = index[Self.key(set, group, b, a)] {
            pair = pairs[i]; flipped = true
        } else {
            return nil
        }
        guard let s = score == "answered" ? pair.answered : pair.strict else { return nil }
        return Gap(set: set, group: group, score: score, floor: pair.floor, n: s.n,
                   delta: flipped ? -s.delta : s.delta,
                   lo: flipped ? s.hi.map { -$0 } : s.lo, hi: flipped ? s.lo.map { -$0 } : s.hi,
                   underFloor: s.underFloor)
    }

    static let bundled: OCRPairMatrix? = {
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(OCRPairMatrix.self, from: data)
    }()
}
