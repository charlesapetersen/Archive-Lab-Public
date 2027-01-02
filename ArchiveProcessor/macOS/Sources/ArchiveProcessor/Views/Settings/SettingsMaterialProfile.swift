import SwiftUI
import ProcessorCore

/// Collapsed-by-default collection & material profile controls in Settings › Processing
/// (W52.proc-wizard-settings-parity): mirrors Setup Wizard Step 2 (period, languages, vertical text,
/// scripts & shares, historical Hebrew handwriting, and document-kind mix) so every Wizard intake
/// option is also directly editable in Settings.
struct SettingsMaterialProfileSection: View {
    @EnvironmentObject private var scope: SettingsScopeModel
    @State private var expanded = false
    @State private var fromDraft: String?
    @State private var toDraft: String?
    @FocusState private var fromFocused: Bool
    @FocusState private var toFocused: Bool

    private var answers: CollectionInterviewAnswers { scope.materialAnswers }

    private var readOnlyAnswersBinding: Binding<CollectionInterviewAnswers> {
        Binding(get: { answers }, set: { _ in })
    }

    private var periodError: String? {
        if let fromDraft, !SettingsAdvisor.Draft.validYear(fromDraft) {
            return "Enter years from 1 to 9999, or leave them blank."
        }
        if let toDraft, !SettingsAdvisor.Draft.validYear(toDraft) {
            return "Enter years from 1 to 9999, or leave them blank."
        }
        return nil
    }

    private var disclosureTitle: String {
        var parts: [String] = []
        if !answers.periodText.isEmpty { parts.append(answers.periodText) }
        if !answers.languages.isEmpty {
            let names = ReaderLanguageSettings.displayNames(for: answers.languages)
            parts.append(names.prefix(2).joined(separator: ", ") + (names.count > 2 ? "…" : ""))
        }
        if !answers.selectedScripts.isEmpty {
            let names = answers.selectedScripts.map(\.label)
            parts.append(names.prefix(2).joined(separator: ", ") + (names.count > 2 ? "…" : ""))
        }
        if answers.verticalText { parts.append("Vertical") }
        if parts.isEmpty { return "Collection & material profile" }
        return "Collection & material profile (\(parts.joined(separator: " · ")))"
    }

    var body: some View {
        Section {
            FormDisclosure(
                title: disclosureTitle,
                identifier: "ap.settings.materialProfile.disclosure",
                help: "Dates, languages, scripts, vertical layout, and document types for this scope. The Setup Wizard, Advisor, and local model recommendations use these answers.",
                scrollID: SettingsSearchDestination.materialProfile,
                isExpanded: $expanded
            ) {
                periodRow
                languagesRow
                LayeredToggle(key: .verticalText) {
                    HelpLabel("Text runs in vertical columns",
                              help: "Choose this when you read down each column before moving to the next.")
                }
                scriptsRow
                if answers.writingProfile.includesHebrew(strata: answers.mixAndStrata().strata) {
                    Toggle(isOn: Binding(
                        get: { answers.hasHistoricalHebrewHandwriting },
                        set: { value in
                            scope.updateMaterialProfile { a in
                                a.hasHistoricalHebrewHandwriting = value
                                a.touch(.historicalHebrewHandwriting)
                                a.touch(.mix)
                            }
                        }
                    )) {
                        HelpLabel(SettingsKey.historicalHebrewHandwriting.label,
                                  help: "Select this if you recognize difficult historical Hebrew handwriting on your pages, such as early modern Hebrew cursive. Setup can then offer Gemini Medium for you to try.")
                    }
                    .accessibilityIdentifier("ap.settings.historicalHebrewHandwriting")
                }
                documentKindsRow
                LayeredSourceLine(key: .mix)
            }
        }
        .onChange(of: scope.effectiveScope) { _, _ in
            fromDraft = nil
            toDraft = nil
        }
        .onChange(of: answers.periodText) { _, _ in
            if !fromFocused { fromDraft = nil }
            if !toFocused { toDraft = nil }
        }
    }

    @ViewBuilder private var periodRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Approximate years")
                TextField("from", text: Binding(
                    get: { fromDraft ?? answers.periodFrom.map(String.init) ?? "" },
                    set: { fromDraft = $0 }
                ))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 70)
                .focused($fromFocused)
                .onSubmit(commitPeriod)
                .onChange(of: fromFocused) { _, focused in if !focused { commitPeriod() } }
                .accessibilityLabel("Start year")
                .accessibilityIdentifier("ap.settings.periodFrom")
                Text("to")
                TextField("to", text: Binding(
                    get: { toDraft ?? answers.periodTo.map(String.init) ?? "" },
                    set: { toDraft = $0 }
                ))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 70)
                .focused($toFocused)
                .onSubmit(commitPeriod)
                .onChange(of: toFocused) { _, focused in if !focused { commitPeriod() } }
                .accessibilityLabel("End year")
                .accessibilityIdentifier("ap.settings.periodTo")
            }
            if let periodError {
                Text(periodError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func commitPeriod() {
        let editedFrom = fromDraft
        let editedTo = toDraft
        guard editedFrom != nil || editedTo != nil else { return }
        let trimmedFrom = editedFrom?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTo = editedTo?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedFrom, !SettingsAdvisor.Draft.validYear(trimmedFrom) { return }
        if let trimmedTo, !SettingsAdvisor.Draft.validYear(trimmedTo) { return }
        let newFrom = trimmedFrom.map { Int($0) }
        let newTo = trimmedTo.map { Int($0) }
        let fromChanged = newFrom.map { $0 != answers.periodFrom } ?? false
        let toChanged = newTo.map { $0 != answers.periodTo } ?? false
        guard fromChanged || toChanged else {
            fromDraft = nil
            toDraft = nil
            return
        }
        scope.updateMaterialProfile { a in
            if let newFrom { a.periodFrom = newFrom }
            if let newTo { a.periodTo = newTo }
            a.touch(.period)
            a.touch(.mix)
        }
        if scope.problem == nil {
            fromDraft = nil
            toDraft = nil
        }
    }

    @ViewBuilder private var languagesRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            WritingPicker(catalog: .language, answers: readOnlyAnswersBinding, prefix: "ap.settings.material") { code in
                var finalLanguages: [String] = []
                scope.updateMaterialProfile { current in
                    current.toggleLanguage(code)
                    finalLanguages = current.languages
                }
                if scope.problem == nil, scope.effectiveScope == .general {
                    SettingsAdvisor.applyReaderLanguages(finalLanguages, answered: true)
                }
            }
                .frame(maxWidth: 420)
            if let note = WritingCatalog.languageGuidanceSummary(for: answers.languages)?.caveat {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var scriptsRow: some View {
        AdvisorScriptChoices(
            answers: readOnlyAnswersBinding,
            prefix: "ap.settings.material",
            onToggleScript: { script in
                scope.updateMaterialProfile { current in
                    current.toggleScript(script)
                }
            },
            onSetShare: { script, clamped in
                scope.updateMaterialProfile { current in
                    current.scriptShares[script] = clamped
                    current.touch(.scripts)
                    current.touch(.mix)
                }
            }
        )
    }

    @ViewBuilder private var documentKindsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Document types")
                .font(.callout.weight(.medium))
            Text(SettingsAdvisor.mixSummary(answers))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ap.settings.material.mix")
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                GridRow { kindChoice(.handwritten, "Handwritten letters and notes"); kindChoice(.typewritten, "Typewritten pages") }
                GridRow { kindChoice(.printed, "Printed pages"); kindChoice(.mixed, "Typing with handwritten notes") }
                GridRow { kindChoice(.forms, "Forms and tables"); kindChoice(.registers, "Registers and ledgers") }
                GridRow { kindChoice(.newspapers, "Newspaper pages"); kindChoice(.clippings, "Clippings") }
            }
            Text("Choosing several kinds gives each an equal share. Fine-tune percentages in Settings › Advanced › Batch settings…")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func kindChoice(_ kind: PageKindName, _ title: String) -> some View {
        let selected = answers.documentKindShares[kind.rawValue] != nil
        return Button {
            scope.updateMaterialProfile { a in
                a.toggleMaterialKind(kind.rawValue)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.callout)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(selected ? Color.accentColor.opacity(0.09) : Color.secondary.opacity(0.055),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("ap.settings.material.kind.\(kind.rawValue)")
    }
}

/// Collapsed-by-default recommendation limits (time limit & priority) in Settings › Processing
/// (W52.proc-wizard-settings-parity): mirrors Setup Wizard Step 3 (`hours` and `preference`).
struct SettingsRecommendationLimitsSection: View {
    @EnvironmentObject private var scope: SettingsScopeModel
    @State private var expanded = false
    @State private var hoursDraft: String?
    @FocusState private var hoursFocused: Bool

    private var savedHours: Double {
        scope.resolve(.hours).value.double ?? SettingsAnswers.skippedInterview.hours
    }

    private var savedPreference: SettingsPreference {
        scope.resolve(.preference).value.string.flatMap(SettingsPreference.init(rawValue:))
            ?? SettingsAnswers.skippedInterview.preference
    }

    private var hoursError: String? {
        guard let hoursDraft, !hoursDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return AdvisorWizard.hours(hoursDraft) == nil
            ? "Enter a positive time in hours, up to 8760. For half an hour enter 0.5."
            : nil
    }

    var body: some View {
        Section {
            FormDisclosure(
                title: "Recommendation limits",
                identifier: "ap.settings.recommendationLimits.disclosure",
                help: "Time limit and priority used by the Setup Wizard and Advisor when comparing readers.",
                scrollID: SettingsSearchDestination.recommendationLimits,
                isExpanded: $expanded
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Time limit") {
                        HStack(spacing: 8) {
                            Slider(value: Binding(
                                get: { min(72.0, max(1.0, hoursDraft.flatMap { AdvisorWizard.hours($0) } ?? savedHours)) },
                                set: { value in
                                    hoursDraft = nil
                                    scope.set(.hours, .double(value))
                                }
                            ), in: 1.0...72.0, step: 1)
                            .labelsHidden()
                            .frame(minWidth: 140, maxWidth: 220)
                            .accessibilityLabel("Time limit in hours")
                            .accessibilityIdentifier("ap.settings.hoursSlider")
                            TextField("Hours", text: Binding(
                                get: { hoursDraft ?? savedHours.formatted(.number.grouping(.never)) },
                                set: { hoursDraft = $0 }
                            ))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                            .multilineTextAlignment(.trailing)
                            .focused($hoursFocused)
                            .onSubmit(commitHours)
                            .onChange(of: hoursFocused) { _, focused in if !focused { commitHours() } }
                            .accessibilityIdentifier("ap.settings.hours")
                            Text("hours")
                        }
                    }
                    if let hoursError {
                        Text(hoursError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    LayeredSourceLine(key: .hours)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Picker("What to favor", selection: Binding(
                        get: { savedPreference },
                        set: { scope.set(.preference, .string($0.rawValue)) }
                    )) {
                        Text("Best accuracy").tag(SettingsPreference.bestMeasured)
                        Text("Lower cost").tag(SettingsPreference.lowerCost)
                        Text("Less time").tag(SettingsPreference.lessTime)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("ap.settings.preference")
                    LayeredSourceLine(key: .preference)
                }
            }
        }
        .onChange(of: scope.effectiveScope) { _, _ in hoursDraft = nil }
    }

    private func commitHours() {
        guard let hoursDraft else { return }
        let trimmed = hoursDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            scope.reset(.hours)
            if scope.problem == nil { self.hoursDraft = nil }
            return
        }
        guard let parsed = AdvisorWizard.hours(trimmed) else { return }
        scope.set(.hours, .double(parsed))
        if scope.problem == nil { self.hoursDraft = nil }
    }
}
