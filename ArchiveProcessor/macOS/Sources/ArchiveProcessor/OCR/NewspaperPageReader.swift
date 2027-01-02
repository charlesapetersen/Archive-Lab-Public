import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import NaturalLanguage
import UniformTypeIdentifiers
import Vision
import VisionOCRKit

/// PP-DocLayoutV3 is the default and the only option for photographed newspapers (W47.wh-yolo-scans).
/// DocLayout-YOLO is optional for scans (owner call 15). Its 4.6-point lead on 15 L9 scans used raw benchmark
/// crops. Qwen3.6 27B now bypasses both detectors. See scan-layout-parity.md.
enum NewspaperDetector: String, Sendable, Equatable {
    case ppDocLayoutV3, docLayoutYOLO

    /// A frozen settings snapshot's choice for scanned newspapers; the built-in default without one.
    static func scans(_ values: [String: ResolvedSetting]?) -> Self {
        values?[SettingsKey.scanNewspapersDocLayoutYOLO.rawValue]?.value.bool == true ? .docLayoutYOLO : .ppDocLayoutV3
    }

    /// Resolve the bookmark before asking the kit about either detector. Only a deliberate
    /// choice of internal storage removes the override. An unavailable folder must throw.
    static func environment(storage: LocalModelStorage = .shared,
                            base: [String: String] = ProcessInfo.processInfo.environment) throws -> [String: String] {
        var result = base
        result[NewspaperLayout.weightsHomeKey] = try storage.externalRoot()?.path
        return result
    }

    static var storageProblem: String? {
        do {
            _ = try LocalModelStorage.shared.externalRoot()
            return nil
        } catch { return error.localizedDescription }
    }

    /// A photograph always uses PP-DocLayoutV3. Scans also use it while the selected
    /// scan detector is missing. An explicit environment is for scratch fixtures.
    static func forPage(photographed: Bool, scans: Self, environment: [String: String]? = nil) -> Self {
        guard !photographed, scans == .docLayoutYOLO, scans.isInstalled(environment: environment) else { return .ppDocLayoutV3 }
        return .docLayoutYOLO
    }

    func isInstalled(environment: [String: String]? = nil) -> Bool {
        guard let environment = environment ?? (try? Self.environment()) else { return false }
        switch self {
        case .ppDocLayoutV3: return NewspaperLayout.isInstalled(environment)
        case .docLayoutYOLO: return ScanNewspaperLayout.isInstalled(environment)
        }
    }

    var weightsMB: Int {
        switch self {
        case .ppDocLayoutV3: NewspaperLayout.weightsMB
        case .docLayoutYOLO: ScanNewspaperLayout.weightsMB
        }
    }

    var runtimeDownloadMB: Int { NewspaperLayout.runtimeDownloadMB() }

    var downloadMB: Int {
        guard let environment = try? Self.environment() else { return weightsMB + runtimeDownloadMB }
        switch self {
        case .ppDocLayoutV3: return NewspaperLayout.downloadMB(environment: environment)
        case .docLayoutYOLO: return ScanNewspaperLayout.downloadMB(environment: environment)
        }
    }

    func download(storage: LocalModelStorage = .shared,
                  base: [String: String] = ProcessInfo.processInfo.environment,
                  progress: @escaping @Sendable (Double) -> Void) async throws {
        let environment = try Self.environment(storage: storage, base: base)
        let validate: @Sendable () throws -> Void = {
            guard try storage.externalRoot()?.path == environment[NewspaperLayout.weightsHomeKey] else {
                throw LocalModelStorage.Failure.unavailable
            }
        }
        switch self {
        case .ppDocLayoutV3:
            try await NewspaperLayout.download(environment: environment, progress: progress, validateStorage: validate)
        case .docLayoutYOLO:
            try await ScanNewspaperLayout.download(environment: environment, progress: progress, validateStorage: validate)
        }
    }

    func detect(_ image: CGImage, isCancelled: () -> Bool) throws -> [NewspaperLayout.Region] {
        let environment = try Self.environment()
        switch self {
        case .ppDocLayoutV3: return try NewspaperLayout.detect(image: image, environment: environment, isCancelled: isCancelled)
        case .docLayoutYOLO: return try ScanNewspaperLayout.detect(image: image, environment: environment, isCancelled: isCancelled)
        }
    }
}

/// The fixed layout stage (W46.layout-newspapers). The selected reader reads every region, pictures included,
/// in PP's native order. A failed region replaces the assembled reading with a whole-page reading.
/// An illustration the reader reports has no text contributes an empty region. Never use
/// textual deduplication: repeated headings and repeated words on a newspaper can both be real.
struct NewspaperPageReader: PageReader {
    /// Set by the run's call boundary, inherited by cascade/refusal readers. It outlives a cancelled read.
    @TaskLocal static var spend: NewspaperReadingSpend?
    @TaskLocal static var hasBasePageAllowance = true
    /// The run's detector for scanned newspapers (W47.wh-yolo-scans), set at the same call boundary from its frozen
    /// settings (`NewspaperDetector.scans(_:)`). Photographed newspapers always use PP-DocLayoutV3.
    @TaskLocal static var scanDetector: NewspaperDetector = .ppDocLayoutV3
    let client: any PageReader<OCRResult>
    var estimatedPrice: (@Sendable (PageReaderInput) -> Double)? = nil
    /// Compare a page read in regions with Vision reading the same images, for the read-poorly flag
    /// (W49.proc-read-flag-newspaper-app): every reader but Apple Vision.
    var checksReading = false
    /// Allow substituting default `en-US` Vision outside-line text (`vision-near`, W52.newspaper-outside-near)
    /// when the page also passes `NewspaperPagePlan.isVerifiedEnglishLatin`. Set only for local Mac readers
    /// and Apple Vision; cloud/frontier readers keep `crop-near` so the chosen reader transcribes outside lines
    /// in their true script/language (W46.p30-newspaper-outside-and-gemma-ct).
    var allowVisionOutsideText = false
    var route: String { client.route }

    static let queue = VisionQueue(name: "ArchiveProcessor.NewspaperLayout", width: 1)

    /// Readers that read a newspaper page whole, with no detector (W47.wh-whole-page-large; owner, 2026-11-19, call
    /// 15). Qwen3.6 27B scored 0.967 whole against 0.965 on DocLayout-YOLO's raw regions on the 15 L9 scans
    /// (NewsBench overall, E-layout.md claim 34): a tie, and one whole-page request is faster and cheaper than one per
    /// region, so the tie goes to the whole page. Measured on raw regions, not the app's partition. No other reader has
    /// that tie measured, so every other one keeps the detector (call 5).
    static let wholePageReaderIDs: Set<String> = ["qwen/qwen3.6-27b"]

    static func readsWhole(modelID: String) -> Bool { wholePageReaderIDs.contains(modelID) }

    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        try Task.checkCancellation()
        let prepared = try await Self.preparePage(page, allowVisionOutsideText: allowVisionOutsideText)
        guard let plan = prepared.plan else {
            if let reason = prepared.fallback { return try await whole(page, reason: reason) }
            var read = try await client.read(page)
            // A page the classifier calls a newspaper without the confidence to find its regions is still checked as
            // one read whole (W49.proc-read-flag-newspaper-whole-app).
            if checksReading, prepared.uncertainNewspaper { read.detail.newspaperReadWhole = true }
            return read
        }
        defer { plan.removeScratch() }
        // Scanned PDFs obtains approval for each request from the ledger, with no base read reserved up front.
        let requestsToCheck = plan.images.count - (Self.spend?.usesPaidLedger == true ? 0 : 1)
        if let price = estimatedPrice, plan.images.count > 1,
           await Self.spend?.allowsExtra(Double(requestsToCheck) * price(page)) == false {
            return try await whole(page, reason: "the monthly spending limit did not allow the region reads")
        }
        return try await readRegions(page, plan: plan)
    }

    /// `uncertainNewspaper`: no plan and no fallback, because the classifier called the page a newspaper below the
    /// confidence that sends it to the detector (`NewspaperPagePlan.usesRegions`).
    static func preparePage(_ page: PageReaderInput, allowVisionOutsideText: Bool = false) async throws
        -> (plan: NewspaperPagePlan?, fallback: String?, uncertainNewspaper: Bool) {
        let cancelled = CancellationFlag()
        let scans = scanDetector
        return try await withTaskCancellationHandler {
            let prepared = try await Preparation.shared.prepare(page, scans: scans,
                                                                allowVisionOutsideText: allowVisionOutsideText,
                                                                cancelled: cancelled)
            switch prepared {
            case .whole(let reason): return (nil, reason, false)
            case .uncertainNewspaper: return (nil, nil, true)
            case .regions(let plan): return (plan, nil, false)
            }
        } onCancel: { cancelled.cancel() }
    }

    /// The page's kind alone, under the same one-at-a-time gate as the layout stage, for a reader that reads newspapers
    /// whole (`NewspaperWholeReader`).
    static func pageKind(_ page: PageReaderInput) async throws -> PageKind? {
        try await Preparation.shared.kind(page)
    }

    func readRegions(_ page: PageReaderInput, plan: NewspaperPagePlan) async throws -> PageReading<OCRResult> {
            let spendID = UUID()
            var readings: [PageReading<OCRResult>] = []
            var attempts = 0
            for image in plan.images {
                try Task.checkCancellation()
                var crop = page
                crop.imageURL = image
                crop.visionLines = [] // page coordinates do not describe a crop
                let read: PageReading<OCRResult>
                attempts += 1
                do {
                    read = try await client.read(crop)
                } catch let error as ProcessFilesMonthlySpend.ReadingDeclined {
                    throw error
                } catch {
                    try Task.checkCancellation()
                    return try await whole(page, reason: "a region could not be read", previous: readings, attempts: attempts, spendID: spendID)
                }
                readings.append(read)
                Self.spend?.add(read.dollars ?? 0, id: spendID, source: page.imageURL,
                               baseAllowance: Self.hasBasePageAllowance)
                let noText = read.detail.text == nil && ["vision_no_text", IndraTinyClient.noTextCode, "fm_no_text"]
                    .contains(read.detail.errorCode ?? "")
                guard noText || (read.detail.text != nil && read.detail.errorCode == nil) else {
                    try Task.checkCancellation()
                    return try await whole(page, reason: "a region could not be read", previous: readings, attempts: attempts, spendID: spendID)
                }
            }
            var combined = Self.combine(readings, regions: plan.regionImages, coverage: plan.coverage, filled: plan.hasFill,
                                        outsideText: plan.outsideText,
                                        outsideCropAfterRegion: plan.outsideCropAfterRegion)
            if (combined.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return try await whole(page, reason: "the regions contained no readable text",
                                       previous: readings, attempts: attempts, spendID: spendID)
            }
            combined.detail.newspaperLayout?.spendIDs = [spendID]
            // The plan's images are removed when this reading returns, so Vision reads them now.
            // Compare only the independently read crops so outside Vision text never dilutes disagreement,
            // while tying the digest to the final assembled page text.
            if checksReading, let text = combined.detail.text,
               let vision = await ReadQualityDisagreement.regionVisionText(plan.images) {
                let cropText = readings.compactMap(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
                combined.detail.newspaperLayout?.visionCheck = .init(visionText: vision, readerText: cropText, digestText: text)
            }
            return combined
    }

    private enum Prepared: Sendable { case whole(String?), uncertainNewspaper, regions(NewspaperPagePlan) }

    /// Prepares known, unrotated pages before the managed OCR stage to avoid switching workers between pages.
    /// Cache misses take the detector's supervisor turn during the read.
    final class PrecomputedPlans: @unchecked Sendable {
        private let lock = NSLock()
        private var plans: [String: (plan: NewspaperPagePlan, allowVisionOutsideText: Bool)] = [:]

        func put(_ plan: NewspaperPagePlan, for url: URL, allowVisionOutsideText: Bool = false) {
            let key = url.standardizedFileURL.path
            lock.lock()
            let old = plans.updateValue((plan, allowVisionOutsideText), forKey: key)
            lock.unlock()
            old?.plan.removeScratch()
        }

        func take(for url: URL, allowVisionOutsideText: Bool = false) -> NewspaperPagePlan? {
            let key = url.standardizedFileURL.path
            lock.lock()
            defer { lock.unlock() }
            guard let entry = plans[key], entry.allowVisionOutsideText == allowVisionOutsideText else { return nil }
            plans.removeValue(forKey: key)
            return entry.plan
        }

        func cleanupAll() {
            lock.lock()
            let remaining = Array(plans.values)
            plans.removeAll()
            lock.unlock()
            for entry in remaining { entry.plan.removeScratch() }
        }
    }

    @TaskLocal static var precomputedPlans: PrecomputedPlans? = nil

    /// Pre-prepares `NewspaperPagePlan`s for pages already known to be `.newspapers` in `readers` before a managed
    /// local OCR stage starts (WP-1c). Runs outside any `withInstalledStage` so `PP-DocLayoutV3` never contends with
    /// or deadlocks the resident VLM.
    static func preprepare(urls: [URL], readers: PageReaderPlan, scans: NewspaperDetector,
                           allowVisionOutsideTextForPrimary: Bool = true) async -> PrecomputedPlans? {
        var targets: [(URL, PageKind, Bool)] = []
        for url in urls {
            if let entry = readers.entry(for: url), let kind = entry.kind, NewspaperPagePlan.usesRegions(kind) {
                let allow = entry.choice.provider == .appleVision
                    || (!entry.choice.reason.routes && allowVisionOutsideTextForPrimary)
                targets.append((url, kind, allow))
            }
        }
        guard !targets.isEmpty else { return nil }
        let cache = PrecomputedPlans()
        for (url, kind, allow) in targets {
            guard !Task.isCancelled else { break }
            let detector = NewspaperDetector.forPage(photographed: kind.photographed, scans: scans)
            guard detector.isInstalled() else { continue }
            let cancelled = CancellationFlag()
            let made = PlanHandoff()
            do {
                let photographed = kind.photographed
                let plan = try await LocalModelSupervisor.serving.withExternalServerTurn(named: "newspaper layout") {
                    try await withTaskCancellationHandler {
                        let plan = try await NewspaperPageReader.queue.run {
                            try NewspaperPagePlan.prepare(url, photographed: photographed, detector: detector,
                                                          allowVisionOutsideText: allow,
                                                          isCancelled: { cancelled.isCancelled })
                        }
                        made.put(plan)
                        return plan
                    } onCancel: { cancelled.cancel() }
                }
                if Task.isCancelled { plan.removeScratch(); break }
                cache.put(plan, for: url, allowVisionOutsideText: allow)
            } catch {
                made.take()?.removeScratch()
                if Task.isCancelled { break }
            }
        }
        return cache
    }

    /// Classification itself holds an upright page and its grey copy. Serialize it as well as detection, including
    /// across async Vision calls; an HTTP-worker-sized set of those copies can exhaust a small Mac.
    private actor Preparation {
        static let shared = Preparation()
        private var busy = false
        func kind(_ page: PageReaderInput) async throws -> PageKind? {
            while busy { try await Task.sleep(for: .milliseconds(50)) }
            try Task.checkCancellation()
            busy = true
            defer { busy = false }
            guard let source = CGImageSourceCreateWithURL(page.imageURL as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Double,
                  let height = props[kCGImagePropertyPixelHeight] as? Double,
                  width > 0, height > 0, width * height <= 80_000_000 else { return nil }
            let kind = await PageKindClassifier.classify(url: page.imageURL)
            try Task.checkCancellation()
            return kind
        }

        // Release the preparation gate before waiting for a supervisor turn. A different stage can need the gate
        // to finish its own newspaper page before this caller can take a turn.
        nonisolated func prepare(_ page: PageReaderInput, scans: NewspaperDetector,
                                 allowVisionOutsideText: Bool, cancelled: CancellationFlag) async throws -> Prepared {
            if let precomputed = NewspaperPageReader.precomputedPlans?.take(for: page.imageURL,
                                                                            allowVisionOutsideText: allowVisionOutsideText) {
                return .regions(precomputed)
            }
            let kind = try await kind(page)
            guard NewspaperPagePlan.usesRegions(kind) else { return kind?.kind == .newspapers ? .uncertainNewspaper : .whole(nil) }
            let detector = NewspaperDetector.forPage(photographed: kind?.photographed == true, scans: scans)
            guard detector.isInstalled() else {
                return .whole(NewspaperDetector.storageProblem ?? "download the newspaper layout helper in Settings › Models")
            }
            // A plan made inside the supervisor's turn is handed back through `made`, so one the turn drops on its way
            // out (cancelled, or the local models stopped) still has its scratch removed.
            let made = PlanHandoff()
            do {
                let photographed = kind?.photographed == true, url = page.imageURL
                let plan = try await LocalModelSupervisor.serving.withExternalServerTurn(named: "newspaper layout") {
                    // The supervisor runs the body in its own task. Cancelling that task must stop the process too.
                    try await withTaskCancellationHandler {
                        let plan = try await self.detect(url, photographed: photographed, detector: detector,
                                                         allowVisionOutsideText: allowVisionOutsideText,
                                                         cancelled: cancelled)
                        made.put(plan)
                        return plan
                    } onCancel: { cancelled.cancel() }
                }
                if Task.isCancelled { plan.removeScratch(); throw CancellationError() }
                return .regions(plan)
            } catch {
                made.take()?.removeScratch()
                try Task.checkCancellation()
                // The local models were stopped while the detector waited for its turn: the page is not read, as a
                // managed reading stopped the same way is not, rather than reloading the model for a whole-page read.
                if case LocalModelSupervisor.ExternalServerFailure.stopped = error { throw error }
                return .whole(NewspaperDetector.storageProblem ?? "the layout helper could not prepare the page")
            }
        }

        private func detect(_ url: URL, photographed: Bool, detector: NewspaperDetector,
                            allowVisionOutsideText: Bool, cancelled: CancellationFlag) async throws -> NewspaperPagePlan {
            while busy { try await Task.sleep(for: .milliseconds(50)) }
            try Task.checkCancellation()
            busy = true
            defer { busy = false }
            return try await NewspaperPageReader.queue.run {
                try NewspaperPagePlan.prepare(url, photographed: photographed, detector: detector,
                                              allowVisionOutsideText: allowVisionOutsideText,
                                              isCancelled: { cancelled.isCancelled })
            }
        }
    }

    /// The plan a detector turn made, kept until the turn returns (W49.proc-s344-verify).
    private final class PlanHandoff: @unchecked Sendable {
        private let lock = NSLock()
        private var plan: NewspaperPagePlan?
        func put(_ p: NewspaperPagePlan) { lock.lock(); plan = p; lock.unlock() }
        func take() -> NewspaperPagePlan? { lock.lock(); defer { plan = nil; lock.unlock() }; return plan }
    }

    private func whole(_ page: PageReaderInput, reason: String,
                       previous: [PageReading<OCRResult>] = [], attempts: Int = 0,
                       spendID: UUID = UUID()) async throws -> PageReading<OCRResult> {
        try Task.checkCancellation()
        // When there is no base allowance, the Scanned PDFs paid scope judges the fallback request itself.
        if Self.spend?.usesPaidLedger != true, attempts > 0, let price = estimatedPrice,
           await Self.spend?.allowsExtra(price(page)) == false {
            throw ProcessFilesMonthlySpend.ReadingDeclined()
        }
        var read = try await client.read(page)
        Self.spend?.add(read.dollars ?? 0, id: spendID, source: page.imageURL,
                       baseAllowance: Self.hasBasePageAllowance)
        read.seconds += previous.reduce(0) { $0 + $1.seconds }
        if let dollars = read.dollars { read.dollars = dollars + previous.compactMap(\.dollars).reduce(0, +) }
        read.detail.newspaperLayout = NewspaperLayoutRecord(regions: 0, requests: attempts + 1,
                                                          coverage: nil, filled: false, fallback: reason,
                                                          estimatedExtraCost: previous.compactMap(\.dollars).reduce(0, +),
                                                          standardFallbackCost: previous.compactMap(\.dollars).reduce(0, +))
        read.detail.newspaperLayout?.spendIDs = [spendID]
        return read
    }

    static func combine(_ readings: [PageReading<OCRResult>], regions: Int, coverage: Double?, filled: Bool,
                        outsideText: [NewspaperPagePlan.OutsideText] = [],
                        outsideCropAfterRegion: [Int?] = [])
        -> PageReading<OCRResult> {
        let first = readings.first { $0.detail.text != nil }?.detail
        let text = NewspaperPagePlan.assemble(readings.map(\.text), regions: regions, outsideText: outsideText,
                                              outsideCropAfterRegion: outsideCropAfterRegion)
        var result = OCRResult(text: text, classification: first?.classification, rotationDegrees: first?.rotationDegrees ?? 0,
                               errorMessage: nil, errorCode: nil, enclosure: first?.enclosure)
        result.newspaperLayout = NewspaperLayoutRecord(regions: regions, requests: readings.count,
                                                      coverage: coverage, filled: filled, fallback: nil,
                                                      estimatedExtraCost: readings.dropFirst().compactMap(\.dollars).reduce(0, +),
                                                      standardFallbackCost: readings.dropFirst().compactMap(\.dollars).reduce(0, +))
        return PageReading(text: text, seconds: readings.reduce(0) { $0 + $1.seconds },
                           dollars: readings.contains { $0.dollars != nil }
                               ? readings.compactMap(\.dollars).reduce(0, +) : nil, detail: result)
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isCancelled: Bool { lock.withLock { value } }
        func cancel() { lock.withLock { value = true } }
    }
}

/// A reader that reads newspapers whole (`NewspaperPageReader.wholePageReaderIDs`) reads every page whole; this asks the
/// page's kind first so a newspaper's reading is marked for the read-poorly flag's tile check
/// (W49.proc-read-flag-newspaper-whole-app). The kind costs one classification a page; the reading is the client's.
struct NewspaperWholeReader: PageReader {
    let client: any PageReader<OCRResult>
    var route: String { client.route }

    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        try Task.checkCancellation()
        let newspaper = try await NewspaperPageReader.pageKind(page)?.kind == .newspapers
        var read = try await client.read(page)
        if newspaper { read.detail.newspaperReadWhole = true }
        return read
    }
}

struct NewspaperLayoutRecord: Codable, Equatable, Sendable {
    let regions: Int
    let requests: Int
    let coverage: Double?
    let filled: Bool
    let fallback: String?
    var estimatedExtraCost: Double? = nil
    /// Standard-rate requests beyond an original batch reserve: a raw fallback and any later region reads.
    var standardFallbackCost: Double? = nil
    /// Matches this result to the runtime cost accumulator, so successful results are counted only once.
    var spendIDs: [UUID]? = nil
    /// Vision's reading of the same region images compared with this reading's text (`ReadQualityDisagreement`).
    var visionCheck: ReadQualityDisagreement.RegionVisionCheck? = nil

    /// The first route may have bought several successful regions before it failed. A second reader replaces
    /// its text, never its incurred request count or estimate. Its own one-page charge is counted separately.
    static func combining(_ current: Self?, after previous: Self?) -> Self? {
        guard let previous else { return current }
        guard var current else { return previous }
        current.estimatedExtraCost = (current.estimatedExtraCost ?? 0) + (previous.estimatedExtraCost ?? 0)
        current.standardFallbackCost = (current.standardFallbackCost ?? 0) + (previous.standardFallbackCost ?? 0)
        return Self(regions: current.regions, requests: current.requests + previous.requests,
                    coverage: current.coverage, filled: current.filled, fallback: current.fallback,
                    estimatedExtraCost: current.estimatedExtraCost, standardFallbackCost: current.standardFallbackCost,
                    spendIDs: (previous.spendIDs ?? []) + (current.spendIDs ?? []), visionCheck: current.visionCheck)
    }

    var summary: String {
        if let fallback { return "Whole page: \(fallback)." }
        return "\(regions) newspaper regions in reading order" + (filled ? ", plus text outside them." : ".")
    }
}

/// Completed readings remain billable if Stop or a throwing fallback prevents the page result returning.
/// Only a run owns this accumulator; it never looks at current controller state or another run's ledger ID.
final class NewspaperReadingSpend: @unchecked Sendable {
    /// Legacy runs without a persisted settings ID still need an idempotent identity during Stop's two updates.
    let parentLedgerID = UUID()
    @MainActor var monthlyAdmission: (@MainActor (Double?) -> Bool)?
    @MainActor var hasMonthlyLimit: Bool { monthlyAdmission != nil }

    let usesPaidLedger: Bool

    init(usesPaidLedger: Bool = false) {
        self.usesPaidLedger = usesPaidLedger
    }

    @MainActor func allowsExtra(_ price: Double?) -> Bool {
        price == 0 || (monthlyAdmission?(price) ?? true)
    }

    private struct Reading {
        let source: URL
        let first: Double?
        let sequence: Int
        var total: Double
    }
    private let lock = NSLock()
    private var readings: [UUID: Reading] = [:]

    func add(_ dollars: Double, id: UUID, source: URL, baseAllowance: Bool = true) {
        guard !usesPaidLedger, dollars.isFinite, dollars >= 0 else { return }
        let source = OCRProcessor.ReadingPage.original ?? source
        lock.withLock {
            if readings[id] == nil {
                readings[id] = Reading(source: source, first: baseAllowance ? dollars : nil, sequence: readings.count, total: 0)
            }
            readings[id]?.total += dollars
        }
    }

    /// Add only calls missing from the returned page records. A completed record consumes that source's base
    /// page allowance. Otherwise subtract the first call once when the normal estimate already prices it.
    /// nil baseSources means the final estimate prices every original page; a partial run names its read pages.
    func unreported(layouts: [NewspaperLayoutRecord], baseSources: Set<URL>?, allPDFPagesRead: Bool = false) -> Double {
        unreportedCharges(layouts: layouts, baseSources: baseSources, allPDFPagesRead: allPDFPagesRead).values.reduce(0, +)
    }

    func unreportedCharges(layouts: [NewspaperLayoutRecord], baseSources: Set<URL>?,
                           allPDFPagesRead: Bool = false) -> [UUID: Double] {
        let reported = Set(layouts.flatMap { $0.spendIDs ?? [] })
        return lock.withLock {
            var consumed = Set(reported.compactMap { readings[$0]?.source })
            var charges: [UUID: Double] = [:]
            for (id, read) in readings.sorted(by: { $0.value.sequence < $1.value.sequence }) where !reported.contains(id) {
                let hasBase = baseSources == nil || baseSources!.contains(read.source) || allPDFPagesRead
                let subtract: Double
                if let first = read.first, hasBase, consumed.insert(read.source).inserted {
                    subtract = first
                } else {
                    subtract = 0
                }
                charges[id] = max(0, read.total - subtract)
            }
            return charges
        }
    }
}

/// All scratch belongs to this one reading. The source is opened read-only. Preparation is serialized, so a
/// full-size image, Vision and the 794 MB detector never multiply by the run's network-worker count.
struct NewspaperPagePlan: Sendable {
    /// A group of Vision lines no region touched, kept as its own Vision text instead of an outside crop
    /// (W52.newspaper-outside-near). Placed right after `afterRegion` (0-based index into the read region crops),
    /// or after every region when `afterRegion` is nil.
    struct OutsideText: Codable, Equatable, Sendable {
        let afterRegion: Int?
        let text: String
    }

    static let coverageFloor = 0.95
    static let padding = 0.004
    static let maximumRegions = 128
    let directory: URL
    /// The region crops read, in native order, then `fillCount` crops of text outside every region
    /// (`outside-regions.png` only when Vision found no lines on the page).
    let images: [URL]
    /// Regions detected and kept; a region whose crop masking left blank is among them but not read.
    let regionCount: Int
    let coverage: Double?
    let fillCount: Int
    /// Groups of Vision lines no region touched, in `groups(_:)` order, each placed after its nearest read region.
    let outsideText: [OutsideText]
    /// For each trailing fill crop (`images[regionImages...]`), the 0-based read region index to place its reading
    /// right after (`crop-near`, W46.p30-newspaper-outside-and-gemma-ct), or `nil` for trailing placement.
    let outsideCropAfterRegion: [Int?]

    init(directory: URL, images: [URL], regionCount: Int, coverage: Double?, fillCount: Int,
         outsideText: [OutsideText] = [], outsideCropAfterRegion: [Int?] = []) {
        self.directory = directory
        self.images = images
        self.regionCount = regionCount
        self.coverage = coverage
        self.fillCount = fillCount
        self.outsideText = outsideText
        self.outsideCropAfterRegion = outsideCropAfterRegion
    }

    var hasFill: Bool { fillCount > 0 || !outsideText.isEmpty }
    var regionImages: Int { images.count - fillCount }

    static func usesRegions(_ kind: PageKind?) -> Bool {
        kind?.kind == .newspapers && (kind?.confidence ?? 0) >= PageKindRouting.minimumConfidence
    }

    func removeScratch() { try? FileManager.default.removeItem(at: directory) }

    enum Failure: Error { case image, geometry, regions, cancelled }

    static func prepare(_ url: URL, photographed: Bool, detector: NewspaperDetector = .ppDocLayoutV3,
                        allowVisionOutsideText: Bool = false, isCancelled: () -> Bool) throws -> Self {
        guard !isCancelled() else { throw Failure.cancelled }
        guard let upright = PageKindClassifier.loadImage(url) else { throw Failure.image }
        let image: CGImage
        if photographed {
            guard let corrected = quad(upright) else { throw Failure.geometry }
            image = corrected
        } else { image = upright }
        let regions = try detector.detect(image, isCancelled: isCancelled)
        guard !regions.isEmpty, regions.count <= maximumRegions else { throw Failure.regions }
        let rawBoxes = regions.compactMap { pixelBox($0.box, width: image.width, height: image.height) }
        guard rawBoxes.count == regions.count else { throw Failure.regions }
        // Retain every class. A box wholly covered by earlier boxes adds no pixels; omit only that redundant
        // read. Partly overlapping boxes are read with the earlier boxes whitened, so pixels have one owner.
        var boxes: [CGRect] = []
        for box in rawBoxes where unionArea(boxes.map { box.intersection($0) }) < box.width * box.height - 0.5 {
            boxes.append(box)
        }
        let page = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let vision = TextLayer.visionLines(of: image)?.lines ?? []
        let normalized = boxes.map { CGRect(x: $0.minX / Double(image.width), y: $0.minY / Double(image.height),
                                            width: $0.width / Double(image.width), height: $0.height / Double(image.height)) }
        let coverage = coverage(lines: vision.map(\.box), crops: normalized)
        let lines = vision.map { l in
            CGRect(x: l.box.minX * Double(image.width), y: l.box.minY * Double(image.height),
                   width: l.box.width * Double(image.width), height: l.box.height * Double(image.height))
                .integral.intersection(page)
        }
        // W46.layout-partition-fix: every Vision line is read once, whole, by the region holding most of it.
        // A line is never moved out of its region, and owning one never pulls in its neighbours.
        let owners = owners(of: lines, boxes: boxes)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ap-newspaper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ProcessorScratch.excludeFromBackup(dir)
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: dir) } }
        var images: [URL] = []
        var readBoxes: [CGRect] = []
        for (i, box) in boxes.enumerated() {
            guard !isCancelled() else { throw Failure.cancelled }
            let owned = lines.indices.filter { owners[$0] == i }.map { lines[$0] }
            let others = lines.indices.filter { owners[$0] != i }.map { lines[$0] }
            // Earlier regions own their overlap pixels; the region's own lines are restored over them whole,
            // and lines another reader owns are whitened. A crop widens only to hold its own lines.
            let frame = owned.reduce(box) { $0.union($1) }.intersection(page)
            // Where two lines' rectangles overlap across owners, the earlier region keeps the shared pixels.
            let earlier = lines.indices.filter { owners[$0].map { $0 < i } ?? false }.map { lines[$0] }
            guard let crop = compose(image, frame: frame, keep: [box], erase: Array(boxes.prefix(i)) + others,
                                     restore: owned, trim: overlaps(owned, earlier)) else { throw Failure.image }
            // Masking can leave a crop with nothing on it, and a reader invents text on a blank image.
            if owned.isEmpty && !hasInk(crop) { continue }
            let target = dir.appendingPathComponent("region-\(i).png")
            try write(crop, to: target)
            images.append(target)
            readBoxes.append(box)
        }
        var fill = 0
        var outsideText: [OutsideText] = []
        var outsideCropAfterRegion: [Int?] = []
        let leftover = lines.indices.filter { owners[$0] == nil && !lines[$0].isNull && lines[$0].width * lines[$0].height > 0 }
        let leftoverVision = leftover.map { vision[$0] }
        if vision.isEmpty {
            // No Vision geometry to place: whole-page geometry, only the pixels no region owns. Covered rectangles
            // are whitened, never textually subtracted afterwards.
            // Not ink-checked: a few lines of text are a tiny share of a whole page.
            guard let masked = masked(image, boxes: boxes) else { throw Failure.image }
            let target = dir.appendingPathComponent("outside-regions.png")
            try write(masked, to: target)
            images.append(target)
            fill = 1
            outsideCropAfterRegion.append(nil)
        } else if allowVisionOutsideText && Self.isVerifiedEnglishLatin(vision)
                    && Self.isVerifiedEnglishLatinOutside(leftoverVision) {
            // W52.newspaper-outside-near / W46.p30-newspaper-outside-and-gemma-ct: substitute default en-US Vision
            // text only for local readers when both the page and its leftover lines pass the English Latin check.
            guard !isCancelled() else { throw Failure.cancelled }
            outsideText = Self.outsideTexts(lines: lines, texts: vision.map(\.text), owners: owners, readBoxes: readBoxes)
        } else {
            // Cloud/frontier readers, or any non-English, non-Latin, Fraktur, or low-confidence page/outside block:
            // crop outside lines for the chosen reader and place each crop's reading right after its nearest read
            // region (crop-near), keeping collapsed >32-group page-spanning crops trailing (`nil`).
            let margin = padding * Double(max(image.width, image.height))
            let read = lines.indices.filter { owners[$0] != nil }.map { lines[$0] }
            let leftoverBoxes = leftover.map { lines[$0] }
            let rawGroups = groups(leftoverBoxes, maxGroups: nil)
            let collapsed = rawGroups.count > maximumOutsideCrops
            let cropGroups = collapsed ? (leftoverBoxes.isEmpty ? [] : [Array(leftoverBoxes.indices)]) : rawGroups
            for (n, group) in cropGroups.enumerated() {
                guard !isCancelled() else { throw Failure.cancelled }
                let members = group.map { leftover[$0] }
                guard members.reduce(0, { $0 + vision[$1].text.filter { $0.isLetter || $0.isNumber }.count }) >= 3 else { continue }
                let held = members.map { lines[$0] }
                let extent = held.dropFirst().reduce(held[0]) { $0.union($1) }
                let frame = extent.insetBy(dx: -margin, dy: -margin).integral.intersection(page)
                guard let crop = compose(image, frame: frame, keep: [], erase: [], restore: held,
                                         trim: overlaps(held, read)) else { throw Failure.image }
                let target = dir.appendingPathComponent("outside-\(n).png")
                try write(crop, to: target)
                images.append(target)
                fill += 1
                let nearest: Int? = collapsed ? nil : readBoxes.indices.min {
                    (rectangleGap(extent, readBoxes[$0]), $0) < (rectangleGap(extent, readBoxes[$1]), $1)
                }
                outsideCropAfterRegion.append(nearest)
            }
        }
        // If masking left no readable region crops, fall back to a whole-page read by the chosen reader rather
        // than returning Vision-only outside text.
        guard !images.isEmpty else { throw Failure.regions }
        success = true
        return Self(directory: dir, images: images, regionCount: boxes.count, coverage: coverage, fillCount: fill,
                    outsideText: outsideText, outsideCropAfterRegion: outsideCropAfterRegion)
    }

    /// True only when default `en-US` Vision lines are clearly high-confidence ASCII-Latin English text.
    /// Rejects non-Latin scripts (Tibetan/CJK/Arabic/etc.), Fraktur/diacritic corruption, non-English Latin
    /// languages (Indonesian/Italian/German/isiXhosa), and low-confidence Vision guesses
    /// (W46.p30-newspaper-outside-and-gemma-ct).
    static func isVerifiedEnglishLatin(_ lines: [PageLine]) -> Bool {
        guard !lines.isEmpty else { return false }
        let meanConfidence = lines.reduce(0.0) { $0 + Double($1.confidence) } / Double(lines.count)
        guard meanConfidence >= 0.70 else { return false }
        let joined = lines.map(\.text).joined(separator: "\n")
        let (totalLetters, asciiLatin) = latinLetterCounts(joined)
        guard totalLetters >= 20, Double(asciiLatin) / Double(totalLetters) >= 0.95 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(joined)
        guard recognizer.dominantLanguage == .english else { return false }
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        return (hypotheses[.english] ?? 0) >= 0.85
    }

    /// Outside-line guard paired with `isVerifiedEnglishLatin`: prevents a mostly English page from substituting
    /// low-confidence, non-Latin, Fraktur, or non-English outside lines (e.g. a bilingual column or foreign sidebar).
    static func isVerifiedEnglishLatinOutside(_ leftoverLines: [PageLine]) -> Bool {
        guard !leftoverLines.isEmpty else { return true }
        let meanConfidence = leftoverLines.reduce(0.0) { $0 + Double($1.confidence) } / Double(leftoverLines.count)
        guard meanConfidence >= 0.70 else { return false }
        let joined = leftoverLines.map(\.text).joined(separator: "\n")
        let (totalLetters, asciiLatin) = latinLetterCounts(joined)
        if totalLetters > 0 {
            guard Double(asciiLatin) / Double(totalLetters) >= 0.95 else { return false }
        }
        if totalLetters >= 20 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(joined)
            guard recognizer.dominantLanguage == .english else { return false }
            let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
            guard (hypotheses[.english] ?? 0) >= 0.80 else { return false }
        }
        return true
    }

    private static func latinLetterCounts(_ text: String) -> (total: Int, asciiLatin: Int) {
        var total = 0
        var asciiLatin = 0
        for scalar in text.unicodeScalars where CharacterSet.letters.contains(scalar) {
            total += 1
            if (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A) {
                asciiLatin += 1
            }
        }
        return (total, asciiLatin)
    }

    /// The Euclidean gap between two rectangles (0 when they touch or overlap), in page pixels.
    static func rectangleGap(_ a: CGRect, _ b: CGRect) -> Double {
        let dx = max(0, b.minX - a.maxX, a.minX - b.maxX)
        let dy = max(0, b.minY - a.maxY, a.minY - b.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Leftover Vision lines (no region owner) grouped into column-like runs, filtered by the 3-alphanumeric floor,
    /// paired with the nearest read region's 0-based index (ties broken by earlier reading order), and coalesced
    /// per destination so even pages with >32 outside groups stay bounded without collapsing distant columns.
    static func outsideTexts(lines: [CGRect], texts: [String], owners: [Int?], readBoxes: [CGRect]) -> [OutsideText] {
        let leftover = lines.indices.filter { owners[$0] == nil && !lines[$0].isNull && lines[$0].width * lines[$0].height > 0 }
        guard !leftover.isEmpty else { return [] }
        var byRegion: [Int: [String]] = [:]
        var orphans: [String] = []
        for group in groups(leftover.map { lines[$0] }, maxGroups: nil) {
            let members = group.map { leftover[$0] }
            guard members.reduce(0, { $0 + texts[$1].filter { $0.isLetter || $0.isNumber }.count }) >= 3 else { continue }
            let held = members.map { lines[$0] }
            let extent = held.dropFirst().reduce(held[0]) { $0.union($1) }
            let nearest = readBoxes.indices.min { (rectangleGap(extent, readBoxes[$0]), $0) < (rectangleGap(extent, readBoxes[$1]), $1) }
            let text = members.map { texts[$0] }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let nearest { byRegion[nearest, default: []].append(text) } else { orphans.append(text) }
        }
        var result = byRegion.keys.sorted().map { idx in
            OutsideText(afterRegion: idx, text: byRegion[idx]!.joined(separator: "\n\n"))
        }
        if !orphans.isEmpty {
            result.append(OutsideText(afterRegion: nil, text: orphans.joined(separator: "\n\n")))
        }
        return result
    }

    /// Interleave region texts (0..<regions) with `outsideText` and any `outsideCropAfterRegion`-placed fill crops
    /// (each placed right after its nearest region), followed by any unplaced fill-crop texts (`texts[regions...]`)
    /// and any orphan `outsideText` (`afterRegion == nil` or out of range). Empty pieces are omitted; non-empty
    /// pieces are joined by `\n\n`.
    static func assemble(_ texts: [String?], regions: Int, outsideText: [OutsideText],
                         outsideCropAfterRegion: [Int?] = [], trim: Bool = false) -> String {
        let regionCount = min(max(0, regions), texts.count)
        var byRegion: [Int: [String]] = [:]
        var orphans: [String] = []
        func clean(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let t = trim ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
            return t.isEmpty ? nil : t
        }
        for entry in outsideText {
            guard let t = clean(entry.text) else { continue }
            if let idx = entry.afterRegion, idx >= 0, idx < regionCount {
                byRegion[idx, default: []].append(t)
            } else {
                orphans.append(t)
            }
        }
        var trailingCrops: [String] = []
        if regionCount < texts.count {
            for (offset, i) in (regionCount..<texts.count).enumerated() {
                guard let t = clean(texts[i]) else { continue }
                let after = offset < outsideCropAfterRegion.count ? outsideCropAfterRegion[offset] : nil
                if let idx = after, idx >= 0, idx < regionCount {
                    byRegion[idx, default: []].append(t)
                } else {
                    trailingCrops.append(t)
                }
            }
        }
        var pieces: [String] = []
        for i in 0..<regionCount {
            if let t = clean(texts[i]) { pieces.append(t) }
            if let extras = byRegion[i] { pieces.append(contentsOf: extras) }
        }
        pieces.append(contentsOf: trailingCrops)
        pieces.append(contentsOf: orphans)
        return pieces.joined(separator: "\n\n")
    }

    /// The region that reads each line: the one with most of the line's pixels it owns (earlier regions own an
    /// overlap), the earlier on a tie; nil for a line no region touches. Pixel rectangles, page coordinates.
    static func owners(of lines: [CGRect], boxes: [CGRect]) -> [Int?] {
        lines.map { line in
            var best: (index: Int, area: Double)?
            for (k, box) in boxes.enumerated() {
                let hit = line.intersection(box)
                guard !hit.isNull, hit.width > 0, hit.height > 0 else { continue }
                let owned = hit.width * hit.height - unionArea(boxes.prefix(k).map { hit.intersection($0) })
                if owned > 1e-9, owned > (best?.area ?? 0) { best = (k, owned) }
            }
            return best?.index
        }
    }

    static let maximumOutsideCrops = 32

    /// Leftover lines grouped into column-like runs: lines that overlap across and sit within a line height of
    /// each other, transitively, in reading order (top first, then left). When `maxGroups` is set and exceeded,
    /// the lines are collapsed into one group.
    static func groups(_ lines: [CGRect], maxGroups: Int? = maximumOutsideCrops) -> [[Int]] {
        var parent = Array(lines.indices)
        func root(_ i: Int) -> Int { var i = i; while parent[i] != i { i = parent[i] }; return i }
        for i in lines.indices {
            for j in lines.indices where j > i {
                let a = lines[i], b = lines[j]
                let gap = max(a.minY, b.minY) - min(a.maxY, b.maxY)
                if min(a.maxX, b.maxX) > max(a.minX, b.minX), gap <= max(a.height, b.height) {
                    let (ri, rj) = (root(i), root(j))
                    if ri != rj { parent[rj] = ri }
                }
            }
        }
        let grouped = Dictionary(grouping: lines.indices, by: root).values.map { $0.sorted() }
        if let maxGroups, grouped.count > maxGroups { return lines.isEmpty ? [] : [Array(lines.indices)] }
        func top(_ g: [Int]) -> (Double, Double) { (g.map { lines[$0].minY }.min()!, g.map { lines[$0].minX }.min()!) }
        return grouped.sorted { top($0) < top($1) }
    }

    /// Every non-empty intersection of a rectangle in `a` with one in `b`.
    static func overlaps(_ a: [CGRect], _ b: [CGRect]) -> [CGRect] {
        a.flatMap { r in b.map { r.intersection($0) } }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
    }

    /// A crop of `frame` on white: `keep` rectangles copied from the page, then `erase` whitened, then `restore`
    /// copied again, then `trim` whitened. Integral page-pixel rectangles; what lies outside `frame` is ignored.
    static func compose(_ image: CGImage, frame: CGRect, keep: [CGRect], erase: [CGRect], restore: [CGRect],
                        trim: [CGRect] = []) -> CGImage? {
        let f = frame.integral
        guard f.width >= 1, f.height >= 1,
              let ctx = CGContext(data: nil, width: Int(f.width), height: Int(f.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: f.width, height: f.height))
        func local(_ r: CGRect) -> CGRect? {
            let clip = r.intersection(f)
            guard !clip.isNull, clip.width > 0, clip.height > 0 else { return nil }
            return clip
        }
        func place(_ r: CGRect) -> CGRect { CGRect(x: r.minX - f.minX, y: f.maxY - r.maxY, width: r.width, height: r.height) }
        func copy(_ rects: [CGRect]) -> Bool {
            for r in rects.compactMap(local) {
                guard let piece = image.cropping(to: r) else { return false }
                ctx.draw(piece, in: place(r))
            }
            return true
        }
        guard copy(keep) else { return nil }
        for r in erase.compactMap(local) { ctx.fill(place(r)) }
        guard copy(restore) else { return nil }
        for r in trim.compactMap(local) { ctx.fill(place(r)) }
        return ctx.makeImage()
    }

    /// Whether a crop carries any mark: at least 0.3% of its pixels darker than 160/255, sampled (nearest
    /// neighbour, never averaged, so thin strokes keep their darkness) at 512 px at most. A picture or a column of
    /// text passes easily; a crop masked down to slivers does not.
    static func hasInk(_ image: CGImage) -> Bool {
        let scale = min(1, 512 / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return true }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return true }
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h)
        let dark = (0..<(w * h)).reduce(0) { $0 + (pixels[$1] < 160 ? 1 : 0) }
        return Double(dark) >= 0.003 * Double(w * h)
    }

    /// Benchmark crop geometry: 0.004 of each page dimension, ties-to-even, clipped, at least 32 px a side.
    static func pixelBox(_ box: CGRect, width: Int, height: Int) -> CGRect? {
        var x0 = max(0, ((box.minX - padding) * Double(width)).rounded(.toNearestOrEven))
        var y0 = max(0, ((box.minY - padding) * Double(height)).rounded(.toNearestOrEven))
        var x1 = min(Double(width), ((box.maxX + padding) * Double(width)).rounded(.toNearestOrEven))
        var y1 = min(Double(height), ((box.maxY + padding) * Double(height)).rounded(.toNearestOrEven))
        if x1 - x0 < 32 {
            x0 = max(0, ((x0 + x1) / 2 - 16).rounded(.toNearestOrEven)); x1 = min(Double(width), x0 + 32)
            x0 = max(0, x1 - 32)
        }
        if y1 - y0 < 32 {
            y0 = max(0, ((y0 + y1) / 2 - 16).rounded(.toNearestOrEven)); y1 = min(Double(height), y0 + 32)
            y0 = max(0, y1 - 32)
        }
        guard x1 > x0, y1 > y0 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Vision line-box coverage, not dark-pixel ink and not OCR accuracy. Exact rectangle unions avoid counting
    /// overlapping lines twice. The 95% engineering floor fills 7/15 cached L9 pages; sensitivity is recorded in
    /// segbench-results/layout-coverage-fallback.md. No Vision lines means an unconditional fill.
    static func coverage(lines: [CGRect], crops: [CGRect]) -> Double? {
        let total = unionArea(lines)
        guard total > 0 else { return nil }
        return min(1, unionArea(lines.flatMap { line in crops.map { line.intersection($0) } }) / total)
    }

    static func unionArea(_ rectangles: [CGRect]) -> Double {
        let boxes = rectangles.filter { !$0.isNull && !$0.isInfinite && $0.width > 0 && $0.height > 0 }
        let xs = Array(Set(boxes.flatMap { [$0.minX, $0.maxX] })).sorted()
        guard xs.count > 1 else { return 0 }
        var area = 0.0
        for i in 1..<xs.count {
            let a = xs[i - 1], b = xs[i]
            let ys = boxes.filter { $0.minX < b && $0.maxX > a }.map { ($0.minY, $0.maxY) }.sorted { $0.0 < $1.0 }
            var top = 0.0, bottom = 0.0, span = 0.0
            for (lo, hi) in ys {
                if lo > bottom { span += bottom - top; top = lo; bottom = hi }
                else { bottom = max(bottom, hi) }
            }
            area += (b - a) * (span + bottom - top)
        }
        return area
    }

    static func masked(_ image: CGImage, boxes: [CGRect], restore: [CGRect] = []) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        for r in boxes { ctx.fill(CGRect(x: r.minX, y: Double(image.height) - r.maxY, width: r.width, height: r.height)) }
        for r in restore {
            guard let crop = image.cropping(to: r) else { return nil }
            ctx.draw(crop, in: CGRect(x: r.minX, y: Double(image.height) - r.maxY, width: r.width, height: r.height))
        }
        return ctx.makeImage()
    }

    static func write(_ image: CGImage, to url: URL) throws {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.image
        }
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw Failure.image }
    }

    static func quad(_ image: CGImage) -> CGImage? {
        let request = VNDetectDocumentSegmentationRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil,
              let r = request.results?.first, r.confidence >= 0.5 else { return nil }
        let w = Double(image.width), h = Double(image.height)
        func point(_ p: CGPoint) -> CIVector { CIVector(x: p.x * w, y: p.y * h) }
        let corrected = CIImage(cgImage: image).applyingFilter("CIPerspectiveCorrection", parameters: [
            "inputTopLeft": point(r.topLeft), "inputTopRight": point(r.topRight),
            "inputBottomLeft": point(r.bottomLeft), "inputBottomRight": point(r.bottomRight)])
        guard corrected.extent.width > 0, corrected.extent.height > 0,
              corrected.extent.width * corrected.extent.height <= w * h * 2 else { return nil }
        return CIContext().createCGImage(corrected, from: corrected.extent)
    }
}
