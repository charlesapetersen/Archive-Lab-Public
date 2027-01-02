import SwiftUI
import ArchiveCore

/// Standalone diagnostic tools (opened from the Tools menu bar item): compare OCR
/// output across models, test how image resolution affects OCR, and view history.
struct ToolsView: View {
    static let windowID = "tools"

    enum ToolAction: String {
        case compareModels
        case testResolution
    }
    @AppStorage(DefaultsKeys.selectedProvider) private var selectedProvider: LLMProvider = .gemini
    @AppStorage(DefaultsKeys.useAppleVision) private var useAppleVision = false
    @AppStorage(DefaultsKeys.useLocalAgent) private var useLocalAgent = false
    @AppStorage(DefaultsKeys.useGateway) private var useGateway = false
    @AppStorage(DefaultsKeys.gatewayManagedModel) private var gatewayManagedModel = ""
    @AppStorage(DefaultsKeys.gatewayBaseURL) private var gatewayBaseURL = ""
    @AppStorage(DefaultsKeys.gatewayModelID) private var gatewayModelID = ""
    @AppStorage(DefaultsKeys.gatewayLocalModel) private var gatewayLocalModel = false
    @AppStorage(DefaultsKeys.imageResolutionPercent) private var imageScale = 100.0

    @ObservedObject private var modelStore = ModelSelectionStore.shared
    @ObservedObject private var customModelStore = CustomModelStore.shared
    @ObservedObject private var managedOCR = ManagedLocalOCR.shared
    @ObservedObject private var settingsLayers = SettingsLayerStore.shared
    @AppStorage(OpenRouterListing.defaultsKey) private var openRouterListingData: Data?

    @State private var keyAccount: String?
    @State private var apiKey = ""
    @State private var unavailableComparisonModel = false
    @State private var resolutionPrivacyFailure: String?
    @State private var comparisonPrivacyFailure: String?

    @State private var showResolutionDropSheet = false
    @State private var showResolutionTest = false
    @State private var resolutionTestResults: [(scale: Int, text: String?)] = []
    @State private var resolutionTestImage: URL?
    @State private var isRunningResolutionTest = false
    @State private var canApplyResolutionScale = true

    @State private var showHistory = false

    @State private var showModelSelectionSheet = false
    @State private var showModelTestDropSheet = false
    @State private var showModelTestResults = false
    @State private var modelTestSelections: [ModelTestEntry] = []
    @State private var modelTestResults: [ModelTestResult] = []
    @State private var modelTestImage: URL?
    @State private var isRunningModelTest = false

    // Handles so the paid diagnostic loops can be cancelled when their sheet is dismissed (otherwise
    // they keep firing billable OCR calls for a closed view).
    @State private var resolutionTask: Task<Void, Never>?
    @State private var modelTestTask: Task<Void, Never>?

    private var reader: ReaderChoice { ReaderChoice.current(store: modelStore) }

    private var keepsPagesOnMac: Bool {
        ReaderChoice.grayOffMac(staysOnMac: settingsLayers.resolver(for: nil).resolve(.staysOnMac).value.bool == true)
    }

    private var gateway: GatewayConfig? {
        switch reader {
        case .gateway, .managed: GatewayConfig.fromDefaults()
        default: nil
        }
    }

    private var requiredAccount: String? {
        switch reader {
        case .direct(let provider, _): provider.rawValue
        case .gateway where !GatewayConfig.readsOnThisMac(): "Gateway"
        default: nil
        }
    }

    private var resolutionBlock: String? {
        if keepsPagesOnMac, !reader.readsOnThisMac(gatewayLocal: GatewayConfig.readsOnThisMac()) {
            return "Choose a reader that keeps pages on this Mac in Settings › Processing."
        }
        switch reader {
        case .gateway where gateway == nil:
            return "Set the gateway URL and model in Settings › Advanced."
        case .managed where gateway == nil:
            return "Download the current reader in Settings › Models."
        case .direct(.openrouter, let id) where OpenRouterRoute.unavailableSelection(id) != nil:
            return "Choose an available OpenRouter model in Settings › Processing."
        default: break
        }
        if let account = requiredAccount, keyAccount != account || apiKey.isEmpty {
            return "Add the API key for the current route in Settings › APIs."
        }
        return nil
    }

    private func reloadKey() {
        let account = requiredAccount
        let key: String
        if account == "Gateway" {
            key = GatewayConfig.storedKey(localModel: false)
        } else {
            key = account.flatMap { KeychainHelper.load(account: $0) } ?? ""
        }
        keyAccount = account
        apiKey = key
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Tools").font(.title).fontWeight(.bold)
                toolCard(
                    title: "Compare Models",
                    systemImage: "rectangle.split.3x1",
                    detail: "Run the same image through several models/providers side by side and compare the OCR output."
                        + (keepsPagesOnMac ? " Turn off Keep pages on this Mac in Settings › General to compare cloud models." : ""),
                    buttonTitle: "Compare Models…",
                    disabled: keepsPagesOnMac || isRunningModelTest, failure: comparisonPrivacyFailure
                ) { showModelSelectionSheet = true }

                toolCard(
                    title: "Test Resolution",
                    systemImage: "arrow.down.right.and.arrow.up.left",
                    detail: "Read one image at several resolutions with the current model to compare accuracy and cost."
                        + (resolutionBlock.map { " " + $0 } ?? ""),
                    buttonTitle: "Test Resolution…",
                    disabled: resolutionBlock != nil || isRunningResolutionTest, failure: resolutionPrivacyFailure
                ) { showResolutionDropSheet = true }

                toolCard(
                    title: "Processing History",
                    systemImage: "clock.arrow.circlepath",
                    detail: "Review past Process Files runs — provider/model, file counts, and each run's estimated cost. No API key needed.",
                    buttonTitle: "View History…",
                    disabled: false
                ) { showHistory = true }

                Spacer()
            }
            .padding(24)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { reloadKey() }
        .onReceive(NotificationCenter.default.publisher(for: .openToolActionRequested)) { note in
            guard let action = note.object as? ToolAction else { return }
            switch action {
            case .compareModels:
                if !keepsPagesOnMac, !isRunningModelTest { showModelSelectionSheet = true }
            case .testResolution:
                reloadKey()
                if resolutionBlock == nil, !isRunningResolutionTest {
                    showResolutionDropSheet = true
                }
            }
        }
        .onChange(of: selectedProvider) { _, _ in reloadKey() }
        .onChange(of: [useAppleVision, useLocalAgent, useGateway, gatewayLocalModel]) { _, _ in reloadKey() }
        .onChange(of: [gatewayBaseURL, gatewayModelID, gatewayManagedModel]) { _, _ in reloadKey() }
        .onChange(of: openRouterListingData) { _, _ in reloadKey() }
        .onReceive(NotificationCenter.default.publisher(for: .apiKeyChanged)) { _ in reloadKey() }
        .onChange(of: keepsPagesOnMac) { _, keep in
            if keep {
                resolutionTask?.cancel()
                modelTestTask?.cancel()
                showResolutionTest = false
                showModelTestResults = false
            }
        }
        .onDisappear {
            resolutionTask?.cancel()
            modelTestTask?.cancel()
            isRunningResolutionTest = false
            isRunningModelTest = false
        }
        .sheet(isPresented: $showHistory) {
            ProcessingHistoryView()
        }
        .sheet(isPresented: $showResolutionDropSheet) {
            ResolutionDropSheet { url in
                showResolutionDropSheet = false
                resolutionTestImage = url
                runResolutionTest(imageURL: url)
            } onDismiss: { showResolutionDropSheet = false }
        }
        .sheet(isPresented: $showResolutionTest) {
            ResolutionTestSheet(
                imageURL: resolutionTestImage,
                results: resolutionTestResults,
                isRunning: isRunningResolutionTest,
                canApplyScale: canApplyResolutionScale,
                onSelect: { scale in
                    imageScale = Double(scale)
                    showResolutionTest = false
                },
                onDismiss: { showResolutionTest = false })
        }
        .sheet(isPresented: $showModelSelectionSheet) {
            ModelSelectionSheet(
                currentProvider: selectedProvider,
                privacy: ToolsOCRPrivacy(store: settingsLayers),
                onStart: { entries in
                    modelTestSelections = entries
                    showModelSelectionSheet = false
                    showModelTestDropSheet = true
                },
                onDismiss: { showModelSelectionSheet = false })
        }
        .sheet(isPresented: $showModelTestDropSheet) {
            ResolutionDropSheet { url in
                showModelTestDropSheet = false
                modelTestImage = url
                runModelTest(imageURL: url)
            } onDismiss: { showModelTestDropSheet = false }
        }
        .sheet(isPresented: $showModelTestResults) {
            ModelTestResultsSheet(
                imageURL: modelTestImage,
                results: modelTestResults,
                isRunning: isRunningModelTest,
                totalCount: modelTestSelections.count,
                onSelect: { provider, model in
                    modelTestTask?.cancel()   // user picked a model — stop the remaining paid test calls
                    guard !keepsPagesOnMac else { return }
                    guard provider.models.contains(where: { $0.id == model.id }) else {
                        unavailableComparisonModel = true
                        return
                    }
                    ReaderChoice.direct(provider, model.id).apply()
                    reloadKey()
                    showModelTestResults = false
                },
                onDismiss: { showModelTestResults = false })
                .alert("This reader is no longer available", isPresented: $unavailableComparisonModel) {
                    Button("OK", role: .cancel) {}
                }
        }
        // Cancel the paid diagnostic loops as soon as their sheet closes, and clear the running flag
        // unconditionally here (the in-loop reset is skipped on cancel, so it must be reset on close or
        // the tool card stays permanently disabled).
        .onChange(of: showResolutionTest) { _, shown in if !shown { resolutionTask?.cancel(); isRunningResolutionTest = false } }
        .onChange(of: showModelTestResults) { _, shown in if !shown { modelTestTask?.cancel(); isRunningModelTest = false } }
    }

    @ViewBuilder private func toolCard(title: String, systemImage: String, detail: String,
                                       buttonTitle: String, disabled: Bool, failure: String? = nil, action: @escaping () -> Void) -> some View {
        GroupBox {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: systemImage).font(.title2).foregroundStyle(.tint).frame(width: 30)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Text(detail).font(.caption).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    if let failure {
                        Text(failure).font(.caption).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    }
                    Button(buttonTitle, action: action).disabled(disabled).padding(.top, 2)
                }
                Spacer()
            }
            .padding(8)
        }
    }

    // MARK: Run logic (moved from OCRView; standalone OCR calls)

    private func runResolutionTest(imageURL: URL) {
        resolutionPrivacyFailure = nil
        reloadKey()
        guard resolutionBlock == nil else { return }
        let config = ResolvedRunConfig.fromDefaults()
        let gateway = self.gateway
        let choice = reader
        let localAgent: LocalAgentConfig? = choice == .localAgent ? config.localAgent : nil
        let provider: LLMProvider
        let model: LLMModel
        if case .direct(let selectedProvider, let id) = choice {
            guard let selected = selectedProvider.models.first(where: { $0.id == id }) else { return }
            provider = selectedProvider
            model = selected
        } else {
            provider = config.provider
            model = gateway?.asLLMModel() ?? config.model
        }
        let thinking: ThinkingLevel? = gateway == nil && localAgent == nil && model.supportsThinking ? config.thinkingLevel : nil
        let key = gateway?.isLocalModel == true ? LocalModelRoute.placeholderKey : apiKey
        let privacy = ToolsOCRPrivacy(store: settingsLayers, imageURL: imageURL)
        if let block = privacy.block(provider: provider, modelID: model.id, gateway: gateway, localAgent: localAgent) {
            resolutionPrivacyFailure = block
            return
        }
        let scales = [10, 20, 40, 60, 80, 100]
        canApplyResolutionScale = provider != .appleVision || gateway != nil || localAgent != nil
        resolutionTask?.cancel()
        isRunningResolutionTest = true
        resolutionTestResults = []
        showResolutionTest = true
        resolutionTask = Task {
            for scale in scales {
                if Task.isCancelled { break }
                let result = await OCRProcessor.performResolutionTestCall(
                    imageURL: imageURL, provider: provider, model: model,
                    thinkingLevel: thinking, apiKey: key,
                    imageScale: Double(scale) / 100.0, gatewayConfig: gateway, localAgent: localAgent,
                    rotationMode: config.rotationMode, standardImageMB: config.standardImageMB,
                    visionSettings: config.visionSettings, settingsLayers: settingsLayers)
                if Task.isCancelled { break }
                if result.errorCode == ToolsOCRPrivacy.errorCode {
                    showResolutionTest = false
                    resolutionPrivacyFailure = result.errorMessage
                    break
                }
                resolutionTestResults.append((scale: scale, text: result.text))
            }
            if !Task.isCancelled { isRunningResolutionTest = false }
        }
    }

    private func runModelTest(imageURL: URL) {
        comparisonPrivacyFailure = nil
        guard !keepsPagesOnMac else { return }
        let entries = modelTestSelections
        let privacy = ToolsOCRPrivacy(store: settingsLayers, imageURL: imageURL)
        for entry in entries {
            if let block = privacy.block(provider: entry.provider, modelID: entry.model.id,
                                         usesSavedKey: entry.usesSavedKey) {
                comparisonPrivacyFailure = block
                return
            }
        }
        modelTestTask?.cancel()   // supersede any in-flight run so results can't interleave
        isRunningModelTest = true
        modelTestResults = []
        showModelTestResults = true
        let scale = imageScale / 100.0
        let runConfig = ResolvedRunConfig.fromDefaults()
        modelTestTask = Task {
            for entry in entries {
                if Task.isCancelled { break }
                let result = await OCRProcessor.performResolutionTestCall(
                    imageURL: imageURL, provider: entry.provider, model: entry.model,
                    thinkingLevel: entry.model.supportsThinking ? .low : nil,
                    apiKey: entry.apiKey, imageScale: scale,
                    rotationMode: runConfig.rotationMode, standardImageMB: runConfig.standardImageMB,
                    settingsLayers: settingsLayers, usesSavedKey: entry.usesSavedKey)
                if Task.isCancelled { break }
                if result.errorCode == ToolsOCRPrivacy.errorCode {
                    showModelTestResults = false
                    comparisonPrivacyFailure = result.errorMessage
                    break
                }
                modelTestResults.append(ModelTestResult(
                    provider: entry.provider, model: entry.model,
                    text: result.text, errorMessage: result.errorMessage))
            }
            if !Task.isCancelled { isRunningModelTest = false }
        }
    }
}
