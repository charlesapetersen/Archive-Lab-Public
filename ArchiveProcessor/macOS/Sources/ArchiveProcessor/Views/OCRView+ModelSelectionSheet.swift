import SwiftUI
import UniformTypeIdentifiers
import PDFKit
import ImageIO

// MARK: - Model Selection Sheet

struct ModelSelectionSheet: View {
    let currentProvider: LLMProvider
    let privacy: ToolsOCRPrivacy
    let onStart: ([ModelTestEntry]) -> Void
    let onDismiss: () -> Void

    @State private var selections: [String: Bool] = [:]
    @State private var apiKeys: [String: String] = [:]    // provider.rawValue -> key

    @State private var savedKeys: [String: String] = [:]

    private func comparisonModels(for provider: LLMProvider) -> [LLMModel] {
        guard provider != .appleVision else { return [] }
        let models: [LLMModel]
        if provider == .openrouter {
            let typedIDs = Set(OpenRouterListing.typedModels().map(\.id))
            models = provider.models.filter { OpenRouterRoute.forModel($0.id) != nil || typedIDs.contains($0.id) }
        } else {
            models = provider.models
        }
        return models.filter { privacy.block(provider: provider, modelID: $0.id) == nil }
    }

    private var allModels: [(provider: LLMProvider, model: LLMModel)] {
        LLMProvider.allCases.flatMap { provider in
            comparisonModels(for: provider).map { (provider: provider, model: $0) }
        }
    }

    private func selectionKey(_ provider: LLMProvider, _ model: LLMModel) -> String {
        "\(provider.rawValue)|\(model.id)"
    }

    /// Models sorted by cost descending (most expensive first)
    private var sortedModels: [(provider: LLMProvider, model: LLMModel)] {
        allModels.sorted { $0.model.inputCostPer1M + $0.model.outputCostPer1M > $1.model.inputCostPer1M + $1.model.outputCostPer1M }
    }

    private var selectedEntries: [ModelTestEntry] {
        // Return selected models sorted by cost descending (most expensive = baseline first)
        sortedModels
            .filter { selections[selectionKey($0.provider, $0.model)] == true }
            .compactMap { pair in
                guard let key = apiKeys[pair.provider.rawValue], !key.isEmpty else { return nil }
                return ModelTestEntry(provider: pair.provider, model: pair.model, apiKey: key,
                                      usesSavedKey: key == savedKeys[pair.provider.rawValue])
            }
    }

    /// Every ticked model, with or without a key. `selectedEntries` drops the keyless ones, so counting it
    /// read "0 models selected" with a model ticked (W40.fix-processor-compare-count).
    private var tickedCount: Int {
        allModels.filter { selections[selectionKey($0.provider, $0.model)] == true }.count
    }

    /// "1 model selected", or "3 models selected, 2 can run" when some ticked models have no key.
    static func selectionSummary(ticked: Int, runnable: Int) -> String {
        let selected = "\(ticked) model\(ticked == 1 ? "" : "s") selected"
        return runnable == ticked ? selected : "\(selected), \(runnable) can run"
    }

    private var missingKeys: Set<String> {
        var providers = Set<String>()
        for pair in allModels where selections[selectionKey(pair.provider, pair.model)] == true {
            let key = apiKeys[pair.provider.rawValue] ?? ""
            if key.isEmpty { providers.insert(pair.provider.rawValue) }
        }
        return providers
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Select Models to Compare")
                    .font(.headline)
                Spacer()
                Button("Cancel") { onDismiss() }
                    .buttonStyle(.bordered)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(LLMProvider.allCases.filter { !comparisonModels(for: $0).isEmpty }) { provider in
                        providerSection(provider)
                    }
                }
                .padding()
            }

            Divider()

            HStack {
                Text(Self.selectionSummary(ticked: tickedCount, runnable: selectedEntries.count))
                    .accessibilityIdentifier("compareModels.selectionSummary")
                    .font(.caption)
                    .foregroundStyle(.primary)
                if !missingKeys.isEmpty {
                    Text("— missing API key for: \(missingKeys.sorted().joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("ap.compareModels.missingKeys")
                }
                Spacer()
                Button("Select Image…") {
                    UserDefaults.standard.set(selections, forKey: DefaultsKeys.modelTestSelectionsByProvider)
                    onStart(selectedEntries)
                }
                .prominentButtonStyle()
                .disabled(selectedEntries.count < 2)
            }
            .padding()
        }
        .frame(width: 500, height: 520)
        .onAppear {
            // Load saved API keys for all providers
            for provider in LLMProvider.allCases where provider != .appleVision {
                savedKeys[provider.rawValue] = KeychainHelper.load(account: provider.rawValue) ?? ""
                apiKeys[provider.rawValue] = savedKeys[provider.rawValue]
            }
            // Restore previously saved model selections, or default to current provider's first model
            let defaults = UserDefaults.standard
            if let saved = defaults.dictionary(forKey: DefaultsKeys.modelTestSelectionsByProvider) as? [String: Bool] {
                selections = saved
            } else if let saved = defaults.dictionary(forKey: DefaultsKeys.modelTestSelections) as? [String: Bool], !saved.isEmpty {
                for (provider, model) in allModels {
                    selections[selectionKey(provider, model)] = saved[model.id]
                }
            } else if let firstModel = comparisonModels(for: currentProvider).first {
                selections[selectionKey(currentProvider, firstModel)] = true
            }
        }
    }

    private func providerSection(_ provider: LLMProvider) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(provider.rawValue)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
                let key = Binding(
                    get: { apiKeys[provider.rawValue] ?? "" },
                    set: { apiKeys[provider.rawValue] = $0 }
                )
                SecureField("API Key", text: key)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                    .font(.caption)
            }

            ForEach(comparisonModels(for: provider)) { model in
                let key = selectionKey(provider, model)
                let isOn = Binding(
                    get: { selections[key] ?? false },
                    set: { selections[key] = $0 }
                )
                HStack {
                    Toggle(model.displayName, isOn: isOn)
                        .font(.caption)
                    Spacer()
                    if !OpenRouterRoute.isUnpriced(model) {
                        Text(formatCost(model))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.primary)
                    }
                }
                .padding(.leading, 16)
            }
        }
    }

    private func formatCost(_ model: LLMModel) -> String {
        let total = model.inputCostPer1M + model.outputCostPer1M
        if total < 1.0 {
            return String(format: "$%.3f/M", total)
        } else {
            return String(format: "$%.2f/M", total)
        }
    }
}
