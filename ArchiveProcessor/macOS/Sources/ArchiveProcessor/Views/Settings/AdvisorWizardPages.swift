import ProcessorCore
import SwiftUI

extension AdvisorWizard.Step {
    var question: String {
        switch self {
        case .output: "Where Will You Read These Files?"
        case .writing: "Dates, Languages & Scripts"
        case .material: "Your Materials"
        case .limits: "Budget, Time & Priority"
        case .review: "Recommended Setup"
        case .connection: "Storage & Connections"
        case .features: "Features"
        }
    }
}

struct AdvisorProgress: View {
    let step: AdvisorWizard.Step

    var body: some View {
        HStack(spacing: 10) {
            ForEach(AdvisorWizard.Step.allCases.filter { $0 != .material }, id: \.self) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Capsule()
                        .fill(item.number <= step.number ? Color.accentColor : Color.secondary.opacity(0.22))
                        .frame(height: 4)
                    Text(label(item))
                        .font(.callout.weight(item.number == step.number ? .semibold : .regular))
                        .foregroundStyle(item.number == step.number ? .primary : .secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("Step \(step.number) of \(AdvisorWizard.Step.features.number), \(step.question)")
        .accessibilityIdentifier("ap.advisor.progress")
    }

    private func label(_ item: AdvisorWizard.Step) -> String {
        switch item {
        case .output: "1  Output"
        case .writing, .material: "2  Collection"
        case .limits: "3  Limits"
        case .review: "4  Recommendation"
        case .connection: "5  Model setup"
        case .features: "6  Features"
        }
    }
}

/// Upfront Setup Wizard page (W50.beta2-proc-r8-wizard-reader-output, F23-F24): asks whether the
/// user will read processed PDFs in Archive Reader or another app, picks the default Output Folder
/// (auto-detecting Archive Reader's library root when available), and configures PDF format and
/// Preservation originals layout.
struct AdvisorOutputStep: View {
    @Binding var destination: OutputDestination
    let detectedReaderRoot: URL?
    let outputFolder: URL?
    @Binding var standaloneSinglePagePDF: Bool
    @Binding var keepPreservationCopies: Bool
    let onSelectDestination: (OutputDestination) -> Void
    let onChooseFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose how Archive Processor should organize your PDFs and optional untouched originals. You can change this later in Settings › Output.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                destinationCard(.archiveReader)
                destinationCard(.anotherApp)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(destination == .archiveReader ? "Archive Reader library folder" : "Output folder")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(outputFolderDisplayTitle)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityIdentifier("ap.advisor.outputFolder.label")
                        if let path = outputFolderDisplayPath {
                            Text(path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 8)
                    Button("Choose…", action: onChooseFolder)
                        .accessibilityIdentifier("ap.advisor.outputFolder.choose")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }

            if destination == .archiveReader {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Archive Reader defaults")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text("Writes two-page PDFs (page 1 image, page 2 full text) alongside Archive Reader catalogue records.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Keep untouched originals in Preservation/", isOn: $keepPreservationCopies)
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("ap.advisor.keepPreservation")
                    Text("Preservation/ stays visible at the top level of your archive folder with a brief README.txt explaining its internal folders so Archive Reader can show and re-read originals.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("PDF format")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    VStack(alignment: .leading, spacing: 6) {
                        pdfFormatCard(
                            singlePage: true,
                            title: "Single-page searchable PDF",
                            detail: "Embeds searchable text directly on the page image. Automatically falls back to a two-page PDF for handwritten or unaligned pages.",
                            identifier: "ap.advisor.pdfFormat.searchable"
                        )
                        pdfFormatCard(
                            singlePage: false,
                            title: "Two-page PDF",
                            detail: "Page 1 is the scan image; page 2 holds the full reading text.",
                            identifier: "ap.advisor.pdfFormat.twoPage"
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Keep untouched originals in Preservation/", isOn: $keepPreservationCopies)
                            .toggleStyle(.checkbox)
                            .accessibilityIdentifier("ap.advisor.keepPreservation")
                        Text("Mirrors the exact folders and filenames of your PDFs inside Preservation/. Archive Reader .archivesuite catalogue files are not written.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ap.advisor.outputStep")
    }

    private var outputFolderDisplayTitle: String {
        if let folder = outputFolder {
            if destination == .archiveReader,
               let detected = detectedReaderRoot,
               folder.standardizedFileURL.path == detected.standardizedFileURL.path {
                return "\(folder.lastPathComponent) (Archive Reader library)"
            }
            return folder.lastPathComponent
        }
        return destination == .archiveReader ? "Downloads (choose your Archive Reader library)" : "Downloads"
    }

    private var outputFolderDisplayPath: String? {
        outputFolder.map { ($0.path as NSString).abbreviatingWithTildeInPath }
    }

    private func destinationCard(_ item: OutputDestination) -> some View {
        let selected = destination == item
        return Button {
            onSelectDestination(item)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayName)
                        .font(.headline)
                    Text(item.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(selected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.displayName). \(item.summary)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("ap.advisor.destination.\(item.rawValue)")
    }

    private func pdfFormatCard(singlePage: Bool, title: String, detail: String, identifier: String) -> some View {
        let selected = standaloneSinglePagePDF == singlePage
        return Button {
            standaloneSinglePagePDF = singlePage
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.semibold)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(selected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

struct AdvisorScriptChoices: View {
    @Binding var answers: CollectionInterviewAnswers
    var prefix: String = "ap.advisor"
    var onToggleScript: ((CollectionScript) -> Void)? = nil
    var onSetShare: ((CollectionScript, Double?) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WritingPicker(catalog: .script, answers: $answers, prefix: prefix, onToggle: onToggleScript.map { toggle in
                { code in
                    if let script = CollectionScript(rawValue: code) { toggle(script) }
                }
            })
                .frame(maxWidth: 420)
            let scripts = answers.selectedScripts.filter { !$0.isLatinForm }
            if !scripts.isEmpty {
                Text("Approximate share of pages in each script").font(.callout)
                ForEach(scripts, id: \.rawValue) { script in
                    HStack {
                        Text(script.label)
                        Spacer()
                        TextField(script.label, value: Binding(
                            get: { answers.scriptShares[script] ?? 0 },
                            set: { value in
                                let clamped = value > 0 ? min(100, value) : nil
                                if let onSetShare {
                                    onSetShare(script, clamped)
                                } else {
                                    answers.scriptShares[script] = clamped
                                    answers.touch(.scripts)
                                    answers.touch(.mix)
                                }
                            }), format: .number.precision(.fractionLength(0...1)))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing).frame(width: 60)
                            .accessibilityIdentifier("\(prefix).share.script.\(script.rawValue)")
                        Text("%")
                    }
                    .frame(maxWidth: 420)
                }
            }
        }
    }
}

struct AdvisorMaterialChoices: View {
    @Binding var draft: SettingsAdvisor.Draft

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose one or more kinds for a rough estimate, or let this Mac check a sample.")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow { choice(.handwritten, "Handwritten letters and notes"); choice(.typewritten, "Typewritten pages") }
                GridRow { choice(.printed, "Printed pages"); choice(.mixed, "Typing with handwritten notes") }
                GridRow { choice(.forms, "Forms and tables"); choice(.registers, "Registers and ledgers") }
                GridRow { choice(.newspapers, "Newspaper pages"); choice(.clippings, "Clippings") }
            }
            Text("Choosing several kinds gives each an equal share. You can adjust the percentages in Advanced.")
                .font(.callout).foregroundStyle(.primary.opacity(0.78))
        }
    }

    private func choice(_ kind: PageKindName, _ title: String) -> some View {
        let selected = draft.answers.documentKindShares[kind.rawValue] != nil
        return Button {
            draft.toggleKind(kind.rawValue)
        } label: {
            HStack {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(title)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(selected ? Color.accentColor.opacity(0.09) : Color.secondary.opacity(0.055),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("ap.advisor.kind.\(kind.rawValue)")
    }
}

struct AdvisorPrivacyBanner: View {
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: $isOn) {
                Label("Keep pages on this Mac", systemImage: "lock.shield")
                    .font(.headline)
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier("ap.advisor.staysOnMac")
            Text("Turn on to use readers that keep page images on this Mac. Turn off to allow readers that send page images to an AI subscription or cloud service.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct AdvisorReadingPlans: View {
    let options: [SetupReader.Suggestion]
    let recommended: String?
    let selected: String?
    var missingRouteTable: Bool = false
    let select: (SetupReader.Suggestion) -> Void

    var body: some View {
        let verified = options.filter(\.withinLimits).sorted {
            ($0.candidate.hours, -($0.accuracy ?? -.infinity), $0.candidate.usd, $0.planID)
                < ($1.candidate.hours, -($1.accuracy ?? -.infinity), $1.candidate.usd, $1.planID)
        }
        let ordered = verified + options.filter { !$0.withinLimits }
        let best: String? = {
            let measured = verified.filter { $0.accuracy != nil }
            guard let top = measured.compactMap(\.accuracy).max() else { return nil }
            let tied = measured.filter { ($0.accuracy ?? -.infinity) >= top - SettingsSolver.readingFloor - 1e-9 }
            return tied.min {
                ($0.candidate.usd, $0.candidate.hours, -($0.accuracy ?? -.infinity), $0.kindSummary == nil ? 0 : 1, $0.planID)
                    < ($1.candidate.usd, $1.candidate.hours, -($1.accuracy ?? -.infinity), $1.kindSummary == nil ? 0 : 1, $1.planID)
            }?.planID
        }()
        let lowest: String? = verified.min { $0.candidate.usd < $1.candidate.usd }
            .flatMap { cheapest in
                verified.contains { $0.candidate.usd > cheapest.candidate.usd } ? cheapest.planID : nil
            }
        VStack(alignment: .leading, spacing: 6) {
            Text("Reading plans").font(.headline).accessibilityAddTraits(.isHeader)
            if missingRouteTable {
                Text("The measured figures are missing from this build. Choose a reader below, or go back to adjust your settings.")
                    .font(.callout)
                    .accessibilityIdentifier("ap.advisor.missingRouteTable")
            } else if verified.isEmpty {
                Text("No measured reading plan fits your limits. Go back to change them, or choose a reader below.")
                    .font(.callout)
            }
            // Per-kind figures add each reader's score for its kind; a misjudged page's loss is not counted.
            if ordered.contains(where: { $0.kindSummary != nil }) {
                Text("These estimates assume each page goes to the reader chosen for its kind. "
                     + "Some pages are misjudged, so the actual accuracy can be a little lower.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ap.advisor.readingPlanRoutingNote")
            }
            let pairs: [[SetupReader.Suggestion]] = ordered.count > 1
                ? stride(from: 0, to: ordered.count, by: 2).map { Array(ordered[$0..<min($0 + 2, ordered.count)]) }
                : ordered.map { [$0] }
            Grid(alignment: .topLeading, horizontalSpacing: 8, verticalSpacing: 6) {
                ForEach(Array(pairs.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(row, id: \.planID) { option in
                            let chosen = option.planID == selected
                            let title = label(for: option, fastest: verified.count > 1 ? verified.first?.planID : nil,
                                              best: verified.count > 1 ? best : nil, lowest: lowest)
                            Button {
                                select(option)
                            } label: {
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                                        .foregroundStyle(Color.accentColor)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(title).font(.callout.weight(.semibold))
                                            .fixedSize(horizontal: false, vertical: true)
                                        let accuracy = option.accuracy.map { "~\(Int($0.rounded()))% estimated accuracy" }
                                        Text((accuracy ?? "Accuracy unmeasured for this material") + " · " + option.figures)
                                            .font(.caption).monospacedDigit()
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(option.kindSummary ?? "All pages — " + option.name)
                                            .font(.caption).foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .background(chosen ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06),
                                            in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(chosen ? .isSelected : [])
                            .accessibilityIdentifier("ap.advisor.readingPlan." + option.planID)
                        }
                        if ordered.count > 1 && row.count == 1 {
                            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ap.advisor.readingFrontier")
    }

    private func label(for option: SetupReader.Suggestion, fastest: String?, best: String?, lowest: String?) -> String {
        if !option.withinLimits { return "Limits unverified" }
        let id = option.planID
        var labels: [String] = []
        if id == recommended { labels.append("Recommended") }
        if id == fastest { labels.append("Fastest") }
        if id == best { labels.append("Highest measured accuracy") }
        if id == lowest { labels.append("Lowest cost") }
        if labels.isEmpty {
            return option.accuracy == nil ? "Time and cost estimate" : "Speed and accuracy trade-off"
        }
        return labels.joined(separator: " · ")
    }
}

/// The recommendation follows the draft across steps and the estimate covers reading the batch.
struct AdvisorRecommendation: View {
    let suggestion: SetupReader.Suggestion?
    let name: String
    let mode: QuickStartChoice?
    let limit: Double?
    let storage: LocalAIPlan?
    var storageLimit: Double? = nil
    var plainLocalNames = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let kindSummary = suggestion?.kindSummary(plainLocalNames: plainLocalNames)
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(kindSummary == nil ? "Reader" : "Default reader").font(.caption).foregroundStyle(.secondary)
                Text(plainLocalNames ? suggestion?.local?.pick.name ?? name : name)
                    .font(.callout.weight(.semibold))
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: suggestion?.candidate.id)
                if let storage {
                    let additional = storage.selected.filter { $0.reader != nil && $0.reader != suggestion?.local }.count
                    let figures = [storageLimit.map { "\($0.formatted()) GB limit" },
                                   "\(LocalAIDownload.size(storage.downloadMB)) to add",
                                   additional > 0 ? "\(additional) other \(additional == 1 ? "reader" : "readers")" : nil]
                    Text(figures.compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let kindSummary {
                    Text(kindSummary).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let score = suggestion?.accuracy {
                let accuracy = min(100, max(0, score))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Estimated reading accuracy").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.2))
                            Capsule().fill(Color.accentColor)
                                .frame(width: 72 * accuracy / 100)
                        }
                        .frame(width: 72, height: 5)
                        .accessibilityHidden(true)
                        Text((accuracy / 100).formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                    }
                }
            } else if suggestion != nil {
                Text("Accuracy unmeasured for this material").font(.caption)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Estimated processing time & cost").font(.caption).foregroundStyle(.secondary)
                Text(suggestion?.figures ?? mode.map(SetupReader.unknownFigures(for:)) ?? "No estimate within your limits")
                    .monospacedDigit()
                if suggestion?.withinLimits == false || limit != nil {
                    let limitWarning = suggestion?.thinkingLevel == .medium ? "Limits unverified" : "Outside your limits"
                    let limitText = limit.map { "Weekly limit \($0.formatted())%" }
                    Text([suggestion?.withinLimits == false ? limitWarning : nil, limitText]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: 132, alignment: .leading)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ap.advisor.liveRecommendation")
    }

}
