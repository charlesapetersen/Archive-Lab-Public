import Combine
import Foundation
import ProcessorCore

/// Keeps all the clients looking at the same store after a selection or a volume change.
/// Selecting a different store never migrates files, changes the Reader or queues work.
@MainActor
final class LocalAIStorageStatus: ObservableObject {
    static let shared = LocalAIStorageStatus()
    @Published private(set) var issue = LocalModelStorage.shared.issue
    @Published private(set) var folder = LocalModelStorage.shared.externalPath
    @Published private(set) var switching = false
    /// Monotonic revision bumped on every storage refresh so `LocalAIInventoryStore` invalidates its cached snapshot.
    private(set) var refreshRevision = 0

    func refresh(changedFolder: Bool = false) {
        let previous = issue
        issue = LocalModelStorage.shared.issue
        folder = LocalModelStorage.shared.externalPath
        refreshRevision += 1
        if issue != nil {
            LocalModelSupervisor.shared.weightsUnavailable()
            NewspaperLayoutDownload.shared.cancel()
            NewspaperLayoutDownload.scans.cancel()
        }
        let reset = changedFolder || previous != issue
        ManagedLocalOCR.shared.refresh(changedFolder: reset)
        ManagedSpecialist.publication.refresh(changedFolder: reset)
        ManagedSpecialist.segmenter.refresh(changedFolder: reset)
        if reset || (folder != nil && LocalModelSupervisor.runtimeInstalled && !ManagedGemma.shared.installed) {
            ManagedGemma.shared.refresh()
        }
        NewspaperLayoutDownload.shared.refresh()
        NewspaperLayoutDownload.scans.refresh()
        LocalAIInventoryStore.shared.invalidate()
    }

    func select(_ folder: URL?) async throws {
        guard !switching, !LocalAIInventory().busy else { throw LocalModelStorage.Failure.busy }
        switching = true
        defer { switching = false }
        try await LocalModelSupervisor.shared.setWeightsFolder(folder)
        refresh(changedFolder: true)
    }
}

extension LocalAIPlan.Model {
    var reader: ManagedOCRModel? {
        switch self {
        case .qwen9: .qwen35_9B
        case .qwenVL: .qwen3VL8B
        case .lightOn: .lightOnOCR3_4B
        case .ovis: .ovisOCR3
        case .miniCPM: .miniCPMOCR
        case .churro: .churro3B
        case .ememIndic: .ememIndic
        case .paddle18: .paddleOCR_VL18
        case .xiaomi: .xiaomiOCR0
        case .qari: .qariOCR2B
        case .altslateIndic: .altslateIndic
        case .bdrcTibetan: .bdrcTibetan
        case .sinhalaPali: .sinhalaPaliLightOn
        case .banditHanja: .banditHanja
        case .krakenMannheim: .krakenMannheim
        case .krakenCATMuSMedieval: .krakenCATMuSMedieval
        case .krakenMcCATMuS: .krakenMcCATMuS
        case .krakenRevCity: .krakenRevCity
        case .krakenBBAWGreek: .krakenBBAWGreek
        case .krakenMuharaf: .krakenMuharaf
        case .krakenOpenITIPersian: .krakenOpenITIPersian
        case .krakenOpenITIOttoman: .krakenOpenITIOttoman
        case .krakenQoruyoSyriac: .krakenQoruyoSyriac
        case .krakenMiDRASH: .krakenMiDRASH
        case .krakenBiblIA: .krakenBiblIA
        case .krakenOldCyrillic: .krakenOldCyrillic
        case .krakenSkoropis12: .krakenSkoropis12
        case .krakenPPOCRv6: .krakenPPOCRv6
        case .urduNastaliq: .urduNastaliq
        case .honkokuOCR: .honkokuOCR
        case .suryaFidelEthiopic: .suryaFidelEthiopic
        case .mangaOCR: .mangaOCR
        case .tesseractCalfaArmenian: .tesseractCalfaArmenian
        case .tesseractHebrew: .tesseractHebrew
        case .tesseractYiddish: .tesseractYiddish
        case .tesseractJavanese: .tesseractJavanese
        case .tesseractIndonesian: .tesseractIndonesian
        case .tesseractLatin: .tesseractLatin
        case .indraFull12: .indraFull12
        case .graniteDoclingV2: .graniteDoclingV2
        default: nil
        }
    }

    @MainActor var managedModel: LocalModelSupervisor.Model? {
        switch self {
        case .gemma: ManagedGemma.model
        case .publication: ManagedSpecialist.publication.model
        case .segmenter: ManagedSpecialist.segmenter.model
        default: reader?.model
        }
    }

    @MainActor var title: String {
        switch self {
        case .layout: "Newspaper layout"
        case .segmenter: "Document grouping"
        case .gemma: ManagedGemma.model.name
        case .publication: ManagedSpecialist.publication.model.name
        default: reader?.model.name ?? ""
        }
    }
}

/// Snapshot used for both preview and confirmation. The managers own the tasks even
/// after Settings closes. Their supervisor serializes MLX installations.
@MainActor
struct LocalAIInventory {
    typealias Model = LocalAIPlan.Model
    private var sizesInBytes: [Model: Int] = [:]
    var sizes: [Model: Int] { sizesInBytes.mapValues { Int((Double($0) / 1_000_000).rounded(.up)) } }
    var installed: Set<Model> = []
    /// A portable folder may have complete weights before this Mac has the support software.
    var needsSoftware: Set<Model> = []
    var downloading: Set<Model> = []
    var busy = false
    var hasActiveDownloads = false
    var failures: [String] = []
    /// Runtimes installed on this Mac when this snapshot was built (reused by `LocalAIDownload` without re-statting disk).
    var readyRuntimes: Set<LocalModelRuntimeKind> = []
    var doclingReady = false
    /// External weights folder when this snapshot was built (nil = Application Support).
    var externalFolder: String?
#if DEBUG
    nonisolated(unsafe) static var debugInitCount = 0
#endif

    init() {
#if DEBUG
        Self.debugInitCount += 1
#endif
        let offered = ManagedOCRModel.offered()
        let folder = LocalModelStorage.shared.externalPath
        let ready = Set(LocalModelRuntimeKind.allCases.filter { LocalModelSupervisor.isRuntimeInstalled($0) })
        self.externalFolder = folder
        self.readyRuntimes = ready
        self.doclingReady = LocalModelSupervisor.doclingRuntimeInstalled()
        func record(_ model: Model, _ managed: LocalModelSupervisor.Model, _ state: ManagedLocalOCR.State) {
            sizesInBytes[model] = Int((managed.installedGB * 1_000_000_000).rounded())
            let needsRuntime = !ready.contains(managed.runtimeKind) && (managed.runtimeKind != .mlxStandard || folder != nil)
            if needsRuntime || (managed.docLangConvert && !doclingReady),
               LocalModelSupervisor.hasDownloadedWeights(managed) {
                installed.insert(model)
                needsSoftware.insert(model)
            }
            switch state {
            case .installed: installed.insert(model)
            case .installing: downloading.insert(model); busy = true; hasActiveDownloads = true
            case .removing: busy = true
            case .failed(let why): failures.append("\(model.title) — \(why)")
            case .notInstalled: break
            }
        }
        for model in Model.allCases {
            guard let reader = model.reader, offered.contains(reader) else { continue }
            record(model, reader.model, ManagedLocalOCR.shared.state(reader))
        }
        if ManagedSpecialist.publication.supported {
            record(.publication, ManagedSpecialist.publication.model, ManagedSpecialist.publication.state)
        }
        let gemma = ManagedGemma.shared
        if ManagedGemma.supported {
            record(.gemma, ManagedGemma.model, gemma.installed ? .installed : .notInstalled)
            if gemma.installing { downloading.insert(.gemma); busy = true; hasActiveDownloads = true }
            else if gemma.removing { busy = true }
            else if let issue = gemma.installStatus { failures.append(issue) }
        }
        if ManagedGemma.supportedArchitecture {
            sizesInBytes[.layout] = NewspaperDetector.ppDocLayoutV3.weightsMB * 1_000_000
            switch NewspaperLayoutDownload.shared.state {
            case .installed: installed.insert(.layout)
            case .fetching: downloading.insert(.layout); busy = true; hasActiveDownloads = true
            case .failed(let why): failures.append(why)
            case .idle: break
            }
            switch NewspaperLayoutDownload.scans.state {
            case .fetching: busy = true; hasActiveDownloads = true
            case .failed(let why): failures.append("Scanned newspaper layout — \(why)")
            default: break
            }
        }
        let segmenter = ManagedSpecialist.segmenter
        if segmenter.supported {
            record(.segmenter, segmenter.model, segmenter.state)
        }
    }

    func plan(budgetGB: Double, enabled: Set<LocalAIPlan.Capability>,
              atlasQuery: AtlasLocalModelRouter.Query? = nil) -> LocalAIPlan {
        let budget = Int((min(32, max(0, budgetGB)) * 1_000_000_000).rounded())
        let rankedReaders = atlasQuery.map { query in
            let offered = Model.allCases.filter { sizesInBytes[$0] != nil && $0.reader != nil }
            return ManagedOCRModel.recommended(for: query).compactMap { reader in
                offered.first { $0.reader == reader }
            }
        }
        let restrictedReaders = Set((rankedReaders ?? []).filter { $0.reader?.license.requiresClickThrough == true })
        return LocalAIPlan(budgetBytes: budget, enabled: enabled, sizes: sizesInBytes, installed: installed,
                           downloading: downloading, rankedReaders: rankedReaders, restrictedReaders: restrictedReaders)
    }

    static func enabled(omissions: String) -> Set<LocalAIPlan.Capability> {
        Set(LocalAIPlan.Capability.allCases).subtracting(
            omissions.split(separator: ",").compactMap { LocalAIPlan.Capability(rawValue: String($0)) })
            .filter { $0.manualModel == nil }
    }

    /// Called synchronously after preflight and a successful save, on the main actor.
    fileprivate func start(_ plan: LocalAIPlan, setup: [Model]) {
        var models = setup + plan.downloads.filter { sizesInBytes[$0] != nil && !installed.contains($0) }
        if !LocalModelSupervisor.compactRuntimeInstalled,
           let compactIndex = models.firstIndex(where: { $0.managedModel?.requiresCompactRuntime == true }) {
            let compact = models.remove(at: compactIndex)
            models.insert(compact, at: 0)
        }
        for model in models {
            switch model {
            case .layout: NewspaperLayoutDownload.shared.start()
            case .publication: ManagedSpecialist.publication.download()
            case .gemma: ManagedGemma.shared.download()
            case .segmenter: ManagedSpecialist.segmenter.download()
            default: if let reader = model.reader { ManagedLocalOCR.shared.download(reader) }
            }
        }
    }

    static func cancelDownloads() {
        ManagedLocalOCR.shared.cancelAll()
        ManagedSpecialist.publication.cancel()
        ManagedSpecialist.segmenter.cancel()
        ManagedGemma.shared.pauseDownload()
        NewspaperLayoutDownload.shared.cancel()
        NewspaperLayoutDownload.scans.cancel()
    }
}

/// Caches the most recent `LocalAIInventory` snapshot across SwiftUI renders (S-498).
/// Invalidates automatically whenever any manager's coarse state or `LocalAIStorageStatus` changes,
/// while ignoring 500 ms download-progress fraction ticks so renders do zero disk I/O.
@MainActor
final class LocalAIInventoryStore {
    static let shared = LocalAIInventoryStore()

    private enum CoarseOCRState: Equatable {
        case notInstalled
        case installing
        case installed
        case removing
        case failed(String)

        init(_ state: ManagedLocalOCR.State) {
            switch state {
            case .notInstalled: self = .notInstalled
            case .installing: self = .installing
            case .installed: self = .installed
            case .removing: self = .removing
            case .failed(let why): self = .failed(why)
            }
        }
    }

    private enum CoarseLayoutState: Equatable {
        case idle
        case fetching
        case installed
        case failed(String)

        init(_ state: NewspaperLayoutDownload.State) {
            switch state {
            case .idle: self = .idle
            case .fetching: self = .fetching
            case .installed: self = .installed
            case .failed(let why): self = .failed(why)
            }
        }
    }

    private struct Signature: Equatable {
        let storageRevision: Int
        let storageIssue: String?
        let storageFolder: String?
        let storageSwitching: Bool
        let memoryGB: Double
        let ocrStates: [ManagedOCRModel: CoarseOCRState]
        let publicationState: CoarseOCRState
        let segmenterState: CoarseOCRState
        let gemmaInstalled: Bool
        let gemmaInstalling: Bool
        let gemmaRemoving: Bool
        let gemmaInstallStatus: String?
        let newspaperState: CoarseLayoutState
        let scansState: CoarseLayoutState

        @MainActor
        static func current() -> Signature {
            let storage = LocalAIStorageStatus.shared
            let ocr = ManagedLocalOCR.shared
            let gemma = ManagedGemma.shared
            var memory = LocalModelRoute.thisMacMemoryGB
#if DEBUG
            memory = ProcessorUITestConfiguration.managedOCRMemoryGB ?? memory
#endif
            return Signature(
                storageRevision: storage.refreshRevision,
                storageIssue: storage.issue,
                storageFolder: storage.folder,
                storageSwitching: storage.switching,
                memoryGB: memory,
                ocrStates: ocr.states.mapValues(CoarseOCRState.init),
                publicationState: CoarseOCRState(ManagedSpecialist.publication.state),
                segmenterState: CoarseOCRState(ManagedSpecialist.segmenter.state),
                gemmaInstalled: gemma.installed,
                gemmaInstalling: gemma.installing,
                gemmaRemoving: gemma.removing,
                gemmaInstallStatus: gemma.installStatus,
                newspaperState: CoarseLayoutState(NewspaperLayoutDownload.shared.state),
                scansState: CoarseLayoutState(NewspaperLayoutDownload.scans.state)
            )
        }
    }

    private var cachedSignature: Signature?
    private var cachedSnapshot: LocalAIInventory?

    func current() -> LocalAIInventory {
        let signature = Signature.current()
        if signature == cachedSignature, let cachedSnapshot {
            return cachedSnapshot
        }
        let fresh = LocalAIInventory()
        cachedSignature = signature
        cachedSnapshot = fresh
        return fresh
    }

    func invalidate() {
        cachedSignature = nil
        cachedSnapshot = nil
    }
}

/// Settings and Setup confirm the same models, location and space checks. Keep
/// the snapshot until the click, so a different folder or plan needs a new review.
@MainActor
struct LocalAIDownload: Equatable {
    let plan: LocalAIPlan
    let folder: String?
    let softwareSetup: [LocalAIPlan.Model]
    let softwareMB: Int

    init(plan: LocalAIPlan, inventory: LocalAIInventory) {
        self.init(plan: plan, cached: inventory.needsSoftware, readyRuntimes: inventory.readyRuntimes,
                  doclingReady: inventory.doclingReady, folder: .some(inventory.externalFolder))
    }

    init(plan: LocalAIPlan, cached: Set<LocalAIPlan.Model>? = nil,
         readyRuntimes: Set<LocalModelRuntimeKind>? = nil, doclingReady: Bool? = nil,
         folder: String?? = nil) {
        self.plan = plan
        self.folder = folder ?? LocalModelStorage.shared.externalPath
        let cached = cached ?? LocalAIInventory().needsSoftware
        let ready = readyRuntimes ?? Set(LocalModelRuntimeKind.allCases.filter {
            LocalModelSupervisor.isRuntimeInstalled($0)
        })
        // A download normally sets up its own runtime. An existing compact
        // environment can still need Docling, which only a Docling install adds.
        let cachedModels = LocalAIPlan.Model.allCases.filter { cached.contains($0) && plan.selected.contains($0) }
        let downloadRuntimes = Set(plan.downloads.compactMap { $0.managedModel?.runtimeKind })
        let planned = downloadRuntimes.union(cachedModels.compactMap { $0.managedModel?.runtimeKind })
        var needsRuntime = planned.subtracting(ready)
        if planned.contains(.mlxCompact) || ready.contains(.mlxCompact) { needsRuntime.remove(.mlxStandard) }
        var requiresSetup = needsRuntime.subtracting(downloadRuntimes)
        let cachedDocling = cachedModels.first { $0.managedModel?.docLangConvert == true }
        let downloadsDocling = plan.downloads.contains { $0.managedModel?.docLangConvert == true }
        let hasDocling = ready.contains(.mlxCompact)
            && (doclingReady ?? (readyRuntimes == nil && LocalModelSupervisor.doclingRuntimeInstalled()))
        let needsDocling = !hasDocling && (cachedDocling != nil || downloadsDocling)
        // A fresh compact install provisions Docling too, regardless of which pack downloads first.
        let doclingSetup = needsDocling && !downloadsDocling
            && (ready.contains(.mlxCompact) || !downloadRuntimes.contains(.mlxCompact)) ? cachedDocling : nil
        if doclingSetup != nil { requiresSetup.remove(.mlxCompact) }
        if needsDocling { needsRuntime.insert(.mlxCompact) }
        softwareSetup = cachedModels.filter { model in
            if model == doclingSetup { return true }
            guard let runtime = model.managedModel?.runtimeKind else { return false }
            return requiresSetup.remove(runtime) != nil
        }
        let layoutRuntimeMB = plan.downloads.contains(.layout) && NewspaperDetector.ppDocLayoutV3.runtimeDownloadMB > 0 ? 433 : 0
        softwareMB = layoutRuntimeMB + needsRuntime.reduce(0) { total, runtime in
            total + Self.runtimeMB(runtime)
        }
    }

    var hasWork: Bool { !plan.downloads.isEmpty || !softwareSetup.isEmpty }
    var destination: String { folder ?? "this Mac’s Application Support folder" }
    /// Downloads in this plan that carry non-commercial or research-use-only terms requiring explicit click-through.
    var nonCommercialModels: [ManagedOCRModel] {
        plan.downloads.compactMap(\.reader).filter { $0.license.requiresClickThrough }
    }
    /// Remaining weights + temporary staging headroom required on disk, accounting for reusable partial files.
    private var requiredWeightsMB: Int {
        var total = 0
        var maxExtraStaging = 0
        for model in plan.downloads {
            if let managed = model.managedModel {
                let alreadyMB = Int(LocalModelSupervisor.serving.downloadedBytes(managed) / 1_000_000)
                let installedMB = Int((managed.installedGB * 1000).rounded(.up))
                let stagingMB = Int((managed.stagingGB * 1000).rounded(.up))
                total += max(0, installedMB - alreadyMB)
                maxExtraStaging = max(maxExtraStaging, max(0, stagingMB - max(installedMB, alreadyMB)))
            } else if let mb = LocalAIInventory().sizes[model] {
                total += mb
            }
        }
        return total + maxExtraStaging
    }

    var summary: String {
        let details = plan.downloads.isEmpty ? "The existing model files will be reused."
            : plan.downloads.map(\.title).joined(separator: " · ") + "\n"
                + "About \(Self.size(plan.downloadMB)) of model weights in \(destination)."
        return details + " " + softwareNote
    }

    static func size(_ mb: Int) -> String {
        mb < 1000 ? "\(mb) MB" : "\((Double(mb) / 1000).formatted(.number.precision(.fractionLength(0...2)))) GB"
    }

    private static func runtimeMB(_ kind: LocalModelRuntimeKind) -> Int {
        switch kind {
        case .mlxStandard: Int(ManagedOCRModel.softwareGB * 1000)
        case .mlxCompact: LocalModelSupervisor.compactRuntimeMB
        case .krakenCPU: LocalModelSupervisor.krakenRuntimeMB
        case .llamaGGUF: LocalModelSupervisor.llamaRuntimeMB
        case .onnx: LocalModelSupervisor.onnxRuntimeMB
        case .tesseract: LocalModelSupervisor.tesseractRuntimeMB
        case .indraCPU: LocalModelSupervisor.indraRuntimeMB
        }
    }

    var softwareNote: String {
        let mb = softwareMB
        return mb == 0 ? "Support software stays on this Mac." : "Allow about \(Self.size(mb)) more on this Mac for shared software."
    }

    /// No suspension between validation, saving the wizard and dispatching
    /// to the managers. A failed save must never start background work.
    func confirm(budgetGB: Double, enabled: Set<LocalAIPlan.Capability>,
                 atlasQuery: AtlasLocalModelRouter.Query? = nil, save: () -> String? = { nil }) -> String? {
        let storage = LocalAIStorageStatus.shared
        let fresh = LocalAIInventory()
        guard !storage.switching, !fresh.busy else {
            return "Wait for the current model operation to finish, or choose to download later."
        }
        guard let root = try? LocalModelStorage.shared.weightsRoot() else {
            storage.refresh()
            return LocalModelStorage.Failure.unavailable.localizedDescription
        }
        guard self == LocalAIDownload(plan: fresh.plan(budgetGB: budgetGB, enabled: enabled, atlasQuery: atlasQuery),
                                      inventory: fresh) else {
            return "The available models or folder changed. Review the selection and try again."
        }
        let internalDisk = URL.applicationSupportDirectory
        let location = folder == nil ? internalDisk : root
        let sharedDisk = LocalModelStorage.sharesRuntimeVolume(location)
        if let spaceIssue = LocalModelSupervisor.checkDiskSpace(
            weightsMB: requiredWeightsMB, softwareMB: softwareMB,
            internalDisk: internalDisk, weightsLocation: location, sharedDisk: sharedDisk,
            insufficientWeightsMessage: "There isn’t enough space for these models. Reduce the limit or choose another drive.",
            availableBytes: LocalModelSupervisor.serving.availableBytes(at:)
        ) {
            return spaceIssue
        }
        if let error = save() { return error }
        fresh.start(plan, setup: softwareSetup)
        return nil
    }
}
