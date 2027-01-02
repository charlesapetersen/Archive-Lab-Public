import SwiftUI
import ProcessorCore

/// Set up a subscription reader and choose how much of a weekly plan the Setup Wizard can recommend.
struct SettingsSubscriptionsTab: View {
    @EnvironmentObject private var scope: SettingsScopeModel
    @AppStorage(DefaultsKeys.localAgentTool) private var localAgentTool: LocalAgentTool = .claude
    @AppStorage(DefaultsKeys.localAgentBinaryPath) private var localAgentBinaryPath = ""
    @AppStorage(DefaultsKeys.localAgentModel) private var localAgentModel = ""
    @ObservedObject private var claudeUsage = ClaudeCLIUsage.shared
    /// Re-renders when the login-shell CLI scan lands after this view mounted (S-355).
    @ObservedObject private var agentDiscovery = LocalAgentDiscovery.Observer.shared
    @State private var localAgentStatus = ""
    @State private var localAgentChecking = false
    @State private var showLocalAgentWizard = false

    @State private var verificationTask: Task<Void, Never>?
    private var resolvedBinary: String? {
        LocalAgentClient.resolveBinaryPath(tool: localAgentTool, override: localAgentBinaryPath)
    }

    var body: some View {
        Form {
            subscriptionsSection
            Section("AI subscription budget") {
                SubscriptionBudgetField()
                    .id(scope.effectiveScope == .collection ? scope.folder : nil)
                    .id(SettingsSearchDestination.weeklyBudget)
                SubscriptionTierField()
            }
        }
        .formStyle(.grouped)
        .onChange(of: localAgentConfig) { _, _ in cancelVerification() }
        .onDisappear { cancelVerification() }
        .sheet(isPresented: $showLocalAgentWizard) { LocalAgentWizard { showLocalAgentWizard = false } }
    }

    // MARK: Subscriptions

    private var toolSelection: Binding<LocalAgentTool> {
        Binding(
            get: { localAgentTool },
            set: { tool in
                if tool != localAgentTool { cancelVerification() }
                Self.selectTool(tool)
            }
        )
    }

    /// Switch the selected CLI tool and clear any path/model override from the previous tool.
    static func selectTool(_ tool: LocalAgentTool, in defaults: UserDefaults = .standard) {
        LocalAgentConfig.selectTool(tool, in: defaults)
    }

    @ViewBuilder private var subscriptionsSection: some View {
        Section("Subscriptions — no per-page fee") {
            Picker(selection: toolSelection) {
                ForEach(LocalAgentTool.allCases, id: \.self) { Text($0.displayName).tag($0) }
            } label: {
                HelpLabel("Command-line agent", help: "Which locally installed CLI reads pages when it is the Reader. Each uses its own sign-in. Claude Code bills its API key if it is signed in with one.")
            }
            .accessibilityIdentifier("ap.settings.localAgentToolPicker")
            .id(SettingsSearchDestination.subscriptions)
            Text(claudeUsage.costHeadline(binary: resolvedBinary, tool: localAgentTool))
                .font(.caption).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ap.settings.localAgentStatus")
            HStack {
                if resolvedBinary != nil {
                    Button {
                        runLocalAgentDetectVerify()
                    } label: {
                        Label(localAgentChecking ? "Checking…" : "Detect & Verify", systemImage: "checkmark.seal")
                    }
                    .disabled(verificationTask != nil)
                    .help("Checks that the CLI is installed and signed in by running one tiny prompt. It sends no document. Claude Code can charge for the prompt if it is signed in with an API key.")
                }
                Button { showLocalAgentWizard = true } label: {
                    Label("Set up (guided)…", systemImage: "wand.and.stars")
                }
                .accessibilityIdentifier("ap.settings.localAgentGuidedSetup")
                .help("Set up and verify Claude Code, OpenAI Codex CLI, or Antigravity CLI.")
            }
            if !localAgentStatus.isEmpty {
                Text(localAgentStatus).font(.caption).foregroundStyle(.primary)
            }
            Text("The CLI uses its own sign-in. You can override its path and model in Settings › Advanced.")
                .font(.caption2).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            if localAgentTool == .gemini {
                Text(LocalAgentSpec.geminiModelGuidance)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ap.settings.geminiModelGuidance")
            }
        }
    }

    private var localAgentConfig: LocalAgentConfig {
        let model = localAgentModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalAgentConfig(tool: localAgentTool,
                                binaryPath: localAgentBinaryPath.trimmingCharacters(in: .whitespacesAndNewlines),
                                modelOverride: model.isEmpty ? nil : model)
    }

    private func cancelVerification() {
        verificationTask?.cancel()
        verificationTask = nil
        localAgentChecking = false
        localAgentStatus = ""
    }

    /// The explicit check sends only the CLI's tiny verification prompt.
    private func runLocalAgentDetectVerify() {
        guard verificationTask == nil else { return }
        let config = localAgentConfig
        localAgentChecking = true
        localAgentStatus = ""
        verificationTask = Task {
            guard !Task.isCancelled, config == localAgentConfig else { return }
            let status = await LocalAgentValidator.detectAndVerify(config: config)
            guard !Task.isCancelled, config == localAgentConfig else { return }
            localAgentStatus = status.message(tool: config.tool)
            localAgentChecking = false
            if config.tool == .claude { _ = await claudeUsage.refresh(config: config) }
            guard !Task.isCancelled, config == localAgentConfig else { return }
            verificationTask = nil
        }
    }
}

private struct SubscriptionBudgetField: View {
    @EnvironmentObject private var scope: SettingsScopeModel
    @State private var draft: String?
    @FocusState private var editing: Bool

    private var savedText: String {
        guard let percent = scope.resolve(.weeklyPlanLimit).value.double, (0...100).contains(percent) else { return "" }
        return percent.formatted(.number.grouping(.never))
    }

    private var enteredPercent: Double? {
        draft.flatMap { AdvisorWizard.subscriptionPercent($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsField("Weekly AI subscription budget (%)") {
                TextField("Weekly AI subscription budget (%)", text: Binding(get: { draft ?? savedText }, set: { draft = $0 }),
                          prompt: Text("No limit"))
                    .focused($editing)
                    .onSubmit(apply)
                    .onChange(of: editing) { _, focused in if !focused { apply() } }
                    .accessibilityIdentifier("ap.settings.weeklyPlanLimit")
            }
            if let draft, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, enteredPercent == nil {
                Text("Enter a percentage from 0 to 100, or leave it blank for no limit.")
                    .font(.caption).foregroundStyle(.primary)
            } else {
                Text("The Setup Wizard uses this limit when recommending subscription readers.")
                    .font(.caption).foregroundStyle(.primary)
            }
            LayeredSourceLine(key: .weeklyPlanLimit)
        }
    }

    private func apply() {
        guard let draft else { return }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            scope.set(.weeklyPlanLimit, .double(-1))
        } else if let percent = enteredPercent {
            scope.set(.weeklyPlanLimit, .double(percent))
        } else {
            return
        }
        if scope.problem == nil { self.draft = nil }
    }
}

private struct SubscriptionTierField: View {
    @EnvironmentObject private var scope: SettingsScopeModel

    private var savedTier: SubscriptionTier? {
        scope.resolve(.subscriptionTier).value.string.flatMap(SubscriptionTier.init(rawValue:))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(selection: Binding(
                get: { savedTier },
                set: { scope.set(.subscriptionTier, .string($0?.rawValue ?? "")) }
            )) {
                Text("Not set").tag(SubscriptionTier?.none)
                ForEach(SubscriptionTier.allCases, id: \.self) { tier in
                    Text(tier.rawValue.capitalized).tag(SubscriptionTier?.some(tier))
                }
            } label: {
                HelpLabel("AI subscription plan tier",
                          help: "For Claude, ChatGPT, or Gemini plans: choose Low for an entry plan, Medium for a larger plan, or High for the largest plan. Used by the Setup Wizard to estimate weekly page capacity.")
            }
            .accessibilityIdentifier("ap.settings.subscriptionTier")
            if let savedTier {
                Text("Rough average across AI subscriptions: \(savedTier.averageCapacity.formatted()) pages per week.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LayeredSourceLine(key: .subscriptionTier)
        }
    }
}
