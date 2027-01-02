import ProcessorCore
import SwiftUI
import VisionOCRKit

/// The file list's page kinds and readers (W41.app-page-kind). Classifies each dropped image file once, on this Mac,
/// one page at a time off the main actor, and keeps the user's per-page and per-batch choices. `plan` freezes them
/// into the `PageReaderPlan` the run reads.
@MainActor
final class PageKindStore: ObservableObject {
    /// Each classified page's kind by standardized path; a nil value means it was tried and could not be told.
    @Published private(set) var kinds: [String: PageKind?] = [:]
    /// Shadow script/vertical/RTL pre-pass decisions logged alongside `PageKindClassifier`
    /// (W52.proc-local-full-indra-and-script-router). Advisory only unless automatic routing is enabled.
    @Published private(set) var shadowScriptDecisions: [String: ScriptRouter.Decision] = [:]
    /// A reader the user chose: the run's model (whichever it is at Start, so it follows a later model change), or one
    /// named model.
    enum Pick: Equatable {
        case run
        case model(PageKindRouting.Candidate)

        func resolve(_ runDefault: PageKindRouting.Candidate) -> PageKindRouting.Candidate {
            if case .model(let c) = self { return c }
            return runDefault
        }
    }

    /// The user's reader for one page; wins over the batch choice and the kind.
    @Published var overrides: [String: Pick] = [:]
    /// The user's reader for every page of the batch; nil = by kind.
    @Published var batchOverride: Pick?
    /// Pages still waiting to be classified.
    @Published private(set) var pending = 0
    /// Every built-in model the user has a key for, refreshed with the file list (one Keychain read per provider).
    @Published private(set) var available: Set<PageKindRouting.Candidate> = []
    /// The downloaded models on this Mac, for a run on Apple Vision (W49.proc-kind-split-mac), refreshed with the list.
    @Published private(set) var local: Set<PageKindRouting.Candidate> = []

    /// Test seam: replaces the classifier (headless tests have no real page). nil in production.
    nonisolated(unsafe) static var classifyOverride: (@Sendable (URL) async -> PageKind?)?
    /// Test seam: replaces the Keychain for `available`. nil in production.
    nonisolated(unsafe) static var availableOverride: Set<PageKindRouting.Candidate>?
    /// Test seam: replaces the installed models for `local`. nil in production.
    nonisolated(unsafe) static var localOverride: Set<PageKindRouting.Candidate>?

    private var worker: Task<Void, Never>?
    private var workerToken = UUID()
    private var activeKey: String?
    private var queue: [URL] = []
    /// Separate non-blocking shadow pre-pass task so script probing never delays page-kind classification.
    private var shadowWorker: Task<Void, Never>?
    private var shadowWorkerToken = UUID()
    private var shadowQueue: [(url: URL, kind: PageKind?)] = []
    private var shadowSuspended = false

    /// Pause advisory shadow script probes while a real OCR/Live-Capture run owns local models (WP-1b).
    func suspendShadowProbes() {
        shadowSuspended = true
        shadowWorkerToken = UUID()
        shadowWorker?.cancel()
        shadowWorker = nil
    }

    /// Resume advisory shadow script probes after an active run finishes, if queued items remain.
    func resumeShadowProbes() {
        shadowSuspended = false
        startShadowWorkerIfNeeded()
    }

    /// Cancel and clear all pending advisory shadow script probes (e.g. on file-list clear).
    func cancelShadowProbes() {
        shadowQueue.removeAll()
        shadowWorkerToken = UUID()
        shadowWorker?.cancel()
        shadowWorker = nil
    }

    /// Classify the image files among `urls` that have not been classified yet, and refresh `available`. PDFs are
    /// left out: their pages are drawn to images only during the run, so they keep the run's model.
    func update(_ urls: [URL]) {
        available = Self.availableOverride ?? PageKindRouting.keyedCandidates()
        local = Self.localOverride ?? PageKindRouting.localCandidates()
        let wanted = Set(urls.map(PageReaderPlan.key))
        overrides = overrides.filter { wanted.contains($0.key) }
        shadowQueue.removeAll { !wanted.contains(PageReaderPlan.key($0.url)) }
        if urls.isEmpty { cancelShadowProbes() }
        queue.removeAll { !wanted.contains(PageReaderPlan.key($0)) }
        if let activeKey, !wanted.contains(activeKey) {
            workerToken = UUID()
            worker?.cancel()
            worker = nil
            self.activeKey = nil
        }
        var queuedKeys = Set(queue.map(PageReaderPlan.key))
        if let activeKey { queuedKeys.insert(activeKey) }
        for url in urls where !Self.isPDF(url) {
            let key = PageReaderPlan.key(url)
            guard kinds[key] == nil, queuedKeys.insert(key).inserted else { continue }
            queue.append(url)
        }
        pending = queue.count + (activeKey == nil ? 0 : 1)
        guard worker == nil, !queue.isEmpty else { return }
        let token = UUID()
        workerToken = token
        worker = Task { [weak self] in
            while let self, self.workerToken == token, !Task.isCancelled, !self.queue.isEmpty {
                let url = self.queue.removeFirst()
                let key = PageReaderPlan.key(url)
                self.activeKey = key
                self.pending = self.queue.count + 1
                if self.kinds[key] == nil {
                    let classified = await Self.classify(url)
                    guard self.workerToken == token, !Task.isCancelled else { return }
                    self.kinds[key] = .some(classified)
                    if Self.classifyOverride == nil {
                        self.enqueueShadowScriptProbe(url: url, kind: classified)
                    }
                }
                self.activeKey = nil
                self.pending = self.queue.count
            }
            if let self, self.workerToken == token {
                self.activeKey = nil
                self.worker = nil
                self.pending = self.queue.count
            }
        }
    }

    private func enqueueShadowScriptProbe(url: URL, kind: PageKind?) {
        let key = PageReaderPlan.key(url)
        guard shadowScriptDecisions[key] == nil else { return }
        shadowQueue.append((url, kind))
        startShadowWorkerIfNeeded()
    }

    private func startShadowWorkerIfNeeded() {
        guard !shadowSuspended, shadowWorker == nil, !shadowQueue.isEmpty else { return }
        let token = UUID()
        shadowWorkerToken = token
        // Each advisory probe asks for a single, non-queuing turn. Pinning a stage here
        // would keep runs and installs waiting while this file list drains.
        shadowWorker = Task(priority: .utility) { [weak self] in
            while let self, self.shadowWorkerToken == token, !Task.isCancelled, !self.shadowSuspended, !self.shadowQueue.isEmpty {
                let item = self.shadowQueue.removeFirst()
                let itemKey = PageReaderPlan.key(item.url)
                guard self.shadowScriptDecisions[itemKey] == nil else { continue }
                let runDefaultID = Self.resolvedRunDefaultModelID()
                let activeOverride: String? = switch self.overrides[itemKey] ?? self.batchOverride {
                case .model(let candidate): candidate.modelID
                case .run: runDefaultID
                case nil: nil
                }
                let cachedVision = PageVisionCache.shared.latestSnapshot(for: item.url)
                let cachedText = cachedVision?.lines.map(\.text).joined(separator: "\n")
                let verticalWarn = cachedVision?.verticalColumns == true
                if let decision = await ScriptPrePassRouter.evaluateShadow(
                    imageURL: item.url,
                    pageKind: item.kind,
                    verticalGeometryWarning: verticalWarn,
                    controlText: cachedText,
                    runDefaultModelID: runDefaultID,
                    userOverrideModelID: activeOverride
                ), self.shadowWorkerToken == token, !Task.isCancelled, !self.shadowSuspended {
                    self.shadowScriptDecisions[itemKey] = decision
                }
            }
            if let self, self.shadowWorkerToken == token {
                self.shadowWorker = nil
            }
        }
    }

    /// Resolves the active run's default reader model ID using the same precedence as `OCRView.pageKindRunDefault`,
    /// guaranteeing a non-empty model ID even when `DefaultsKeys.gatewayManagedModel` is `""`.
    static func resolvedRunDefaultModelID(
        defaults d: UserDefaults = .standard,
        modelStore: ModelSelectionStore = .shared
    ) -> String {
        let fallback = LLMModel.appleVisionModels.first?.id ?? "apple-vision"
        if d.bool(forKey: DefaultsKeys.useAppleVision) {
            let id = modelStore.model(for: .appleVision).id
            return id.isEmpty ? fallback : id
        }
        if d.bool(forKey: DefaultsKeys.useLocalAgent), let agent = LocalAgentConfig.fromDefaults(d) {
            let id = PageKindRouting.runCandidate(localAgent: agent).modelID
            return id.isEmpty ? fallback : id
        }
        if d.bool(forKey: DefaultsKeys.useGateway), let gateway = GatewayConfig.fromDefaults(d), !gateway.modelID.isEmpty {
            return gateway.modelID
        }
        let provider = d.string(forKey: DefaultsKeys.selectedProvider).flatMap(LLMProvider.init(rawValue:)) ?? .gemini
        let id = modelStore.model(for: provider).id
        return id.isEmpty ? fallback : id
    }

    nonisolated private static func classify(_ url: URL) async -> PageKind? {
        if let o = classifyOverride { return await o(url) }
        let job = Task.detached(priority: .utility) { await PageKindClassifier.classify(url: url) }
        return await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            job.cancel()
        }
    }

    static func isPDF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "pdf" }

    func kind(for url: URL) -> PageKind?? { kinds[PageReaderPlan.key(url)] }

    /// The readers a run can send pages to: the models on this Mac for a run on Apple Vision (or a gateway), which keeps
    /// its pages on the Mac; the CLI's maker's models for a Local Agent run; the keyed cloud models otherwise.
    func candidates(for runDefault: PageKindRouting.Candidate) -> Set<PageKindRouting.Candidate> {
        // A subscription run's pages stay on the subscription (the CLI's own maker's models, no key), and a gateway's
        // may go to this Mac; neither goes to a keyed API the run did not choose.
        if case .localAgent(let tool) = runDefault.route { return PageKindRouting.agentCandidates(tool) }
        guard runDefault.provider == .appleVision else { return available }
        return local
    }

    /// The user's choices made for one kind of run do not carry to the other (a cloud model chosen for a page is not
    /// offered on Apple Vision, nor a model on this Mac on a key).
    func clearChoices() {
        overrides = [:]
        batchOverride = nil
    }

    /// The page's reader now, with the choices as they stand.
    func choice(for url: URL, guidance: OCRPageGuidance?, runDefault: PageKindRouting.Candidate,
                assignment: PageKindRouting.Assignment? = nil) -> PageKindRouting.Choice? {
        guard let told = kind(for: url) else { return nil }   // not classified yet
        return PageKindRouting.choose(kind: told, guidance: guidance, available: candidates(for: runDefault),
                                      runDefault: runDefault,
                                      override: (overrides[PageReaderPlan.key(url)] ?? batchOverride)?.resolve(runDefault),
                                      assignment: assignment)
    }

    /// The run's plan: every classified image file among `urls`. A page still waiting is left out (the run's model).
    func plan(_ urls: [URL], guidance: OCRPageGuidance?, runDefault: PageKindRouting.Candidate,
              assignment: PageKindRouting.Assignment? = nil) -> PageReaderPlan {
        var plan = PageReaderPlan()
        for url in urls {
            guard let told = kind(for: url), let c = choice(for: url, guidance: guidance, runDefault: runDefault, assignment: assignment)
            else { continue }
            plan.pages[PageReaderPlan.key(url)] = .init(kind: told, choice: c)
        }
        return plan
    }

    /// Readers to offer in the menus, by provider then name.
    func menuCandidates(for runDefault: PageKindRouting.Candidate) -> [(PageKindRouting.Candidate, LLMModel)] {
        candidates(for: runDefault).compactMap { c in PageKindRouting.model(c).map { (c, $0) } }
            .sorted { ($0.1.provider.rawValue, $0.1.displayName) < ($1.1.provider.rawValue, $1.1.displayName) }
    }
}

extension CostEstimate {
    /// The same estimate with `delta` added to its standard-rate OCR cost (the per-page readers, W41.app-page-kind).
    /// The batch rate is left alone: a paid batch reads every page with the run's model.
    func addingOCR(_ delta: Double) -> CostEstimate {
        CostEstimate(ocrCost: max(0, ocrCost + delta), classificationCost: classificationCost, taggingCost: taggingCost,
                     collectionCost: collectionCost, rotationCost: rotationCost, batchOcrCost: batchOcrCost,
                     fileCount: fileCount, model: model, datingCost: datingCost, itemFieldCost: itemFieldCost,
                     namesCost: namesCost)
    }
}

/// One file row's kind and reader, with a menu to choose another reader for that page.
struct PageKindRowLine: View {
    @ObservedObject var store: PageKindStore
    let url: URL
    let guidance: OCRPageGuidance?
    let runDefault: PageKindRouting.Candidate
    let runModel: LLMModel
    var assignment: PageKindRouting.Assignment?

    /// The line's text and whether it names another model than the run's; nil until the page is told.
    var label: (text: String, routed: Bool)? {
        guard let told = store.kind(for: url), let c = store.choice(for: url, guidance: guidance, runDefault: runDefault, assignment: assignment)
        else { return nil }
        let name = PageKindRouting.model(.init(provider: c.provider, modelID: c.modelID))?.displayName ?? runModel.displayName
        let routed = c.reason.routes && c != runDefaultChoice(c.reason)
        return (PageKindRouting.summary(kind: told, choice: c, modelName: name), routed)
    }

    /// A reader's name in the menus: provider and model, or the model alone for one on this Mac.
    static func menuName(_ m: LLMModel) -> String {
        LocalModelRoute.pick(forModelID: m.id) != nil ? m.displayName : "\(m.provider.rawValue) · \(m.displayName)"
    }

    private func runDefaultChoice(_ r: PageKindRouting.Reason) -> PageKindRouting.Choice {
        .init(provider: runDefault.provider, modelID: runDefault.modelID, reason: r)
    }

    /// The menu's label: plain text, so the render guard can draw it (a Menu itself draws as a placeholder offscreen).
    struct Label: View {
        let text: String
        let routed: Bool
        var body: some View {
            Text(text).font(.caption2).foregroundStyle(routed ? Color.accentColor : .primary)
        }
    }

    var body: some View {
        if let label {
            Menu {
                Button("By its kind (handwriting to a handwriting reader)") { store.overrides[PageReaderPlan.key(url)] = nil }
                Button("The run's model (now \(runModel.displayName))") { store.overrides[PageReaderPlan.key(url)] = .run }
                Divider()
                ForEach(store.menuCandidates(for: runDefault), id: \.0) { cand, m in
                    Button(Self.menuName(m)) { store.overrides[PageReaderPlan.key(url)] = .model(cand) }
                }
            } label: {
                Label(text: label.text, routed: label.routed)
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .help(label.text)
            .accessibilityIdentifier("ap.ocr.pageKind")
        } else if !PageKindStore.isPDF(url) {
            Text("Identifying page type…").font(.caption2).foregroundStyle(.primary)
        }
    }
}

/// The batch's reader choice and what the per-page readers do to the estimate, for the cost pane.
struct PageKindBatchControl: View {
    @ObservedObject var store: PageKindStore
    let plan: PageReaderPlan
    let runDefault: PageKindRouting.Candidate
    let runModel: LLMModel
    var assignment: PageKindRouting.Assignment?

    private var hasPlan: Bool { assignment?.applies(to: runDefault) == true }

    var title: String {
        "Page readers: " + (store.batchOverride.flatMap { PageKindRouting.model($0.resolve(runDefault))?.displayName }
            .map { "\($0) for every page" } ?? "by page type")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Menu {
                Button("By page type") { store.batchOverride = nil }
                Button("The run's model for every page (now \(runModel.displayName))") { store.batchOverride = .run }
                Divider()
                ForEach(store.menuCandidates(for: runDefault), id: \.0) { cand, m in
                    Button("\(PageKindRowLine.menuName(m)) for every page") { store.batchOverride = .model(cand) }
                }
            } label: {
                Text(title)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("ap.ocr.pageKindBatch")
            // W47.settings-panels: these menus choose for this batch only and store nothing; say where the stored switch is.
            Text("For this batch only. Automatic routing is set in Settings › Processing.")
                .font(.caption2).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            let routed = plan.routedCounts(runModel: runModel)
            if !routed.isEmpty {
                Text("Read by another model, in the totals: "
                     + routed.map { "\($0.1) by \($0.0.displayName)" }.joined(separator: ", ") + ".")
                    .font(.caption2).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !hasPlan && runDefault.provider == .appleVision
                && PageKindRouting.bestLocal(store.candidates(for: runDefault)) == nil {
                Text("No separate handwriting reader is available on this Mac, so handwritten pages stay on \(runModel.builtInReaderName). "
                     + "Download one in Settings › Models, or set up a local server in Settings › Advanced.")
                    .font(.caption2).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if store.pending > 0 {
                Text("Identifying \(store.pending == 1 ? "1 page type" : "\(store.pending) page types")…")
                    .font(.caption2).foregroundStyle(.primary)
            }
        }
    }
}
