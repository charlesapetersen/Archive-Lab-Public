import ProcessorCore
import SwiftUI

struct IndividualModelDownloads: View {
    @ObservedObject private var storage = LocalAIStorageStatus.shared
    @ObservedObject private var gemma = ManagedGemma.shared
    @ObservedObject private var managedOCR = ManagedLocalOCR.shared
    @AppStorage(DefaultsKeys.useGateway) private var useGateway = false
    @AppStorage(DefaultsKeys.gatewayManagedModel) private var gatewayManagedModel = ""
    @State private var expandedReaderFamilies: Set<LocalModelRuntimeKind> = []
    @State private var confirmOCRDownload: ManagedOCRModel?
    @State private var confirmNCDownload: ManagedOCRModel?
    @State private var confirmOCRRemove: ManagedOCRModel?
    @State private var confirmGemmaDownload = false
    @State private var confirmGemmaRemove = false

    var body: some View {
        Form {
            if let issue = storage.issue {
                Text(issue).fixedSize(horizontal: false, vertical: true)
            } else {
                localModelsSection
            }
        }
        .formStyle(.grouped)
        .disabled(storage.switching)
        .confirmationDialog(gemma.installed ? "Retry Gemma setup?" : "Download Gemma 3 12B?",
                            isPresented: $confirmGemmaDownload, titleVisibility: .visible) {
            Button(gemma.installed ? "Retry Setup" : "Download") { gemma.download() }
        } message: {
            Text(ManagedGemma.sizeNote)
        }
        .confirmationDialog("Remove Gemma 3 12B?", isPresented: $confirmGemmaRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await gemma.remove() } }
        } message: {
            Text("Removes the downloaded box and folder label model and frees up to 8 GB.")
        }
        .confirmationDialog("Download \(confirmOCRDownload?.model.name ?? "the model")?",
                            isPresented: Binding(get: { confirmOCRDownload != nil }, set: { if !$0 { confirmOCRDownload = nil } }),
                            titleVisibility: .visible, presenting: confirmOCRDownload) { m in
            Button("Download") { managedOCR.download(m) }
        } message: { m in
            Text(m.downloadNote)
        }
        .sheet(item: $confirmNCDownload) { m in
            NonCommercialLicenseSheet(models: [m], summary: m.downloadNote) {
                confirmNCDownload = nil
                managedOCR.download(m)
            } onCancel: {
                confirmNCDownload = nil
            }
        }
        .confirmationDialog("Remove \(confirmOCRRemove?.model.name ?? "the model")?",
                            isPresented: Binding(get: { confirmOCRRemove != nil }, set: { if !$0 { confirmOCRRemove = nil } }),
                            titleVisibility: .visible, presenting: confirmOCRRemove) { m in
            Button("Remove", role: .destructive) { Task { await managedOCR.remove(m) } }
        } message: { m in
            let freed = m.model.installedGB < 1.0
                ? "\(max(1, Int((m.model.installedGB * 1000).rounded()))) MB"
                : "\(Int(m.model.installedGB.rounded())) GB"
            Text("Frees up to \(freed). If this is your Reader, processing switches to Apple Vision.")
        }
    }

    // MARK: Managed page readers (W49.proc-managed-local-ocr)

    @ViewBuilder private func managedOCRRow(_ m: ManagedOCRModel, recommended: Bool) -> some View {
        let state = managedOCR.state(m)
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(recommended ? "\(m.pick.name) (recommended)" : m.pick.name) {
                HStack(spacing: 8) {
                    switch state {
                    case .notInstalled, .failed:
                        Button(state == .notInstalled ? "Download…" : "Try Again…") {
                            if m.license.requiresClickThrough { confirmNCDownload = m }
                            else { confirmOCRDownload = m }
                        }
                            .accessibilityIdentifier("ap.managedOCR.download.\(m.shortID)")
                        if managedOCR.partial.contains(m) {
                            Button("Remove…") { confirmOCRRemove = m }
                                .accessibilityIdentifier("ap.managedOCR.remove.\(m.shortID)")
                        }
                    case .removing:
                        ProgressView().controlSize(.small)
                    case .installing(_, let share):
                        if let share {
                            ProgressView(value: share).frame(width: 120)
                            Text("\(Int(share * 100))%").font(.caption).monospacedDigit()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Button("Cancel") { managedOCR.cancel(m) }
                            .accessibilityIdentifier("ap.managedOCR.cancel.\(m.shortID)")
                    case .installed:
                        if useGateway && gatewayManagedModel == m.rawValue {
                            Text("Current Reader").foregroundStyle(.primary)
                        } else if m.canBeSelectedReader {
                            Button("Use as Reader") { managedOCR.use(m) }
                                .accessibilityIdentifier("ap.managedOCR.use.\(m.shortID)")
                        }
                        Button("Remove…") { confirmOCRRemove = m }
                            .accessibilityIdentifier("ap.managedOCR.remove.\(m.shortID)")
                    }
                }
            }
            readerMetrics(m)
            if let caption = m.summaryCaption {
                Text(caption)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(m == .ovisOCR3 ? "ap.managedOCR.ovisocr3.pageUsage" : "ap.managedOCR.\(m.shortID).summary")
            }
            if let caveat = m.license.caveat, m != .miniCPMOCR {
                Text(caveat)
                    .font(.caption)
                    .foregroundStyle(m == .churro3B ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ap.managedOCR.\(m.shortID).caveat")
            }
            if m.isOptInOnly && m != .ovisOCR3 {
                let linkTitle: String = switch m {
                case .miniCPMOCR: "MiniCPM-OCR license"
                case .ememIndic: "emem Indic model license and notice"
                default: "\(m.pick.name) license (\(m.license.category.rawValue))"
                }
                Link(linkTitle, destination: m.license.termsURL).font(.caption)
            }
            Group {
                switch state {
                case .installing(let status, _): Text(status)
                case .failed(let why): Text(why)
                case .removing: Text("Removing…")
                case .notInstalled where managedOCR.partial.contains(m): Text("Download resumes where it left off.")
                case .notInstalled, .installed: EmptyView()
                }
            }
            .font(.caption).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ap.managedOCR.\(m.shortID)")
    }

    private func readerMetrics(_ model: ManagedOCRModel) -> some View {
        let score = Self.measuredScore(for: model)
        let quality = Self.qualityMetric(for: model, score: score)
        let downloadLabel = model.model.downloadGB < 0.1
            ? "\(max(1, Int((model.model.downloadGB * 1000).rounded()))) MB"
            : "\(model.model.downloadGB.formatted(.number.precision(.fractionLength(0...1)))) GB"
        return HStack(spacing: 16) {
            readerMetric("Download", systemImage: "arrow.down.circle",
                         value: downloadLabel)
                .accessibilityIdentifier("ap.managedOCR.metric.download")
            if model.model.installedGB != model.model.downloadGB {
                readerMetric("Disk", systemImage: "internaldrive",
                             value: "\(model.model.installedGB.formatted(.number.precision(.fractionLength(0...1)))) GB")
                    .accessibilityIdentifier("ap.managedOCR.metric.disk")
            }
            readerMetric("Speed", systemImage: "speedometer", value: "\(Int(model.pick.secondsPerPage.rounded())) s/page")
                .accessibilityIdentifier("ap.managedOCR.metric.speed")
            readerMetric("Quality", systemImage: "text.badge.checkmark", value: quality.value)
                .help(quality.help)
                .accessibilityIdentifier("ap.managedOCR.metric.quality")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ap.managedOCR.metrics.\(model.shortID)")
    }

    static func measuredScore(for model: ManagedOCRModel, catalog: AtlasCatalog = .current) -> Double? {
        if let tableScore = SettingsRouteTable.readingSnapshot(catalog: catalog)?
            .table.stage("reading")?.route(model.benchmarkRouteID)?.strict("overall"),
           tableScore.isFinite, tableScore >= 0, tableScore <= 100 {
            return tableScore
        }
        if let entry = catalog.localModel(id: model.rawValue),
           entry.overallNES.isFinite, entry.overallNES > 0, entry.overallNES <= 100 {
            return entry.overallNES
        }
        return nil
    }

    static func qualityMetric(for model: ManagedOCRModel, score: Double?) -> (value: String, help: String) {
        if let score {
            return ("\(Int(score.rounded()))/100", "Overall text match on test pages. Failed pages score zero.")
        }
        if model == .churro3B {
            return ("Specialist", "For historical print and manuscripts. See the benchmark notes for test coverage and overlap with training material.")
        }
        return ("Not measured", "Not measured on the general test set.")
    }

    private func readerMetric(_ name: String, systemImage: String, value: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(.secondary)
                Text(value).fontWeight(.medium).monospacedDigit()
            }
        } icon: {
            Image(systemName: systemImage).foregroundStyle(.secondary)
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(value)")
    }

    // MARK: Local models

    @ViewBuilder private var localModelsSection: some View {
        Section {
            if ManagedGemma.supportedArchitecture {
                let offered = ManagedOCRModel.offered()
                let core = offered.filter { $0.canBeDefaultReader || $0 == .ovisOCR3 }
                let specialists = offered.filter { !core.contains($0) }
                let unstarted = specialists.filter {
                    managedOCR.state($0) == .notInstalled && !managedOCR.partial.contains($0)
                }
                let families = Dictionary(grouping: unstarted, by: \.runtimeKind)
                ForEach(core) { m in managedOCRRow(m, recommended: m == core.first && m.canBeDefaultReader) }
                ForEach(specialists.filter { !unstarted.contains($0) }) { m in
                    managedOCRRow(m, recommended: false)
                }
                ForEach(LocalModelRuntimeKind.allCases, id: \.self) { family in
                    if let readers = families[family] {
                        let expanded = Binding(
                            get: { expandedReaderFamilies.contains(family) },
                            set: { open in
                                if open { expandedReaderFamilies.insert(family) }
                                else { expandedReaderFamilies.remove(family) }
                            }
                        )
                        FormDisclosure(title: readerFamilyTitle(family),
                                       identifier: "ap.models.readers.specialists.\(family.rawValue)",
                                       isExpanded: expanded) {
                            ForEach(readers) { m in managedOCRRow(m, recommended: false) }
                        }
                    }
                }
                if offered.isEmpty {
                    Text("Downloadable readers need at least 8 GB of memory (16 GB for VLM readers).")
                        .font(.caption).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Link("Local model benchmarks", destination: Handbook.Section.localModels.url)
                        .accessibilityIdentifier("ap.settings.localModelBenchmarks")
                }
            } else {
                Text("Downloadable readers and specialized models require Apple silicon.")
                    .font(.caption)
            }
        } header: {
            Text("Page readers")
                .accessibilityIdentifier("ap.settings.individualModels")
        }
        .id(SettingsSearchDestination.readers)
        if ManagedGemma.supportedArchitecture {
            specializedModelsSection
        }
    }

    private func readerFamilyTitle(_ family: LocalModelRuntimeKind) -> String {
        switch family {
        case .mlxStandard: "Readers for particular scripts, layouts, and historical pages"
        case .mlxCompact: "Compact readers for print and tables"
        case .krakenCPU: "Kraken readers for historical print and manuscripts"
        case .llamaGGUF: "Reader for Urdu Nastaliq"
        case .onnx: "Readers for Japanese and Ethiopic"
        case .tesseract: "Tesseract readers for print in particular scripts"
        case .indraCPU: "Indra reader for multilingual pages"
        }
    }

    private var specializedModelsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Gemma 3 12B (box and folder labels)") {
                    HStack(spacing: 8) {
                        if gemma.removing {
                            ProgressView().controlSize(.small).accessibilityLabel("Removing Gemma")
                        } else if gemma.installing {
                            Button("Pause Download") { gemma.pauseDownload() }
                        } else {
                            if gemma.installed, gemma.runtimeStatus == nil {
                                Text("Installed").foregroundStyle(.primary)
                            } else if ManagedGemma.supported {
                                Button(gemma.installed ? "Retry Setup…" : "Download…") { confirmGemmaDownload = true }
                                    .accessibilityIdentifier("ap.gemma.settingsDownload")
                            } else {
                                Text("Not available on this Mac").foregroundStyle(.primary)
                            }
                            if gemma.installed {
                                Button("Remove…") { confirmGemmaRemove = true }
                                    .accessibilityIdentifier("ap.gemma.settingsRemove")
                            }
                        }
                    }
                }
                Group {
                    if let status = gemma.runtimeStatus { Text(status) }
                    else if !gemma.installed && ManagedGemma.supported { Text("8 GB download") }
                    else if !ManagedGemma.supported { Text(ManagedGemma.requirements) }
                    if let status = gemma.installStatus { Text(status) }
                    Link("Gemma terms", destination: ManagedGemmaBanner.termsURL)
                }
                .font(.caption).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .id(SettingsSearchDestination.gemma)
            SpecialistDownloadRow(helper: .publication, title: "Qwen3.5 4B (item publication dates)",
                                  identifier: "ap.managedItemFieldsText", requirements: "Needs 16 GB Apple silicon",
                                  detail: "Up to 4.4 GB disk space · 4.8 GB memory in use.")
            .id(SettingsSearchDestination.itemModel)
            if LocalSegmenter.defaultWeightsPublished {
                SpecialistDownloadRow(helper: .segmenter, title: "Qwen3.5 2B (document breaks)",
                                      identifier: "ap.managedSegmenter", requirements: "Needs 16 GB Apple silicon",
                                      detail: "About 6 GB peak memory on measured batches. Choose local document grouping separately.")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Newspaper layout helper")
                NewspaperLayoutDownloadRow()
            }
            .id(SettingsSearchDestination.newspaperHelper)
        } header: {
            Text("Specialized models")
        }
    }
}

private struct SpecialistDownloadRow: View {
    @ObservedObject var helper: ManagedSpecialist
    let title: String
    let identifier: String
    let requirements: String
    let detail: String
    @State private var confirmDownload = false
    @State private var confirmRemove = false

    private var size: String { "\(helper.model.downloadGB.formatted()) GB" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title) {
                HStack(spacing: 8) {
                    switch helper.state {
                    case .notInstalled, .failed:
                        if helper.supported {
                            Button(helper.state == .notInstalled ? "Download…" : "Try Again…") {
                                confirmDownload = true
                            }
                            .accessibilityIdentifier("\(identifier).download")
                        } else {
                            Text(requirements).foregroundStyle(.primary)
                        }
                        if helper.partial {
                            Button("Remove…") { confirmRemove = true }
                                .accessibilityIdentifier("\(identifier).remove")
                        }
                    case .removing:
                        ProgressView().controlSize(.small)
                    case .installing(_, let share):
                        if let share {
                            ProgressView(value: share).frame(width: 120)
                            Text("\(Int(share * 100))%").font(.caption).monospacedDigit()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Button("Cancel") { helper.cancel() }
                            .accessibilityIdentifier("\(identifier).cancel")
                    case .installed:
                        Text("Installed").foregroundStyle(.primary)
                        Button("Remove…") { confirmRemove = true }
                            .accessibilityIdentifier("\(identifier).remove")
                    }
                }
            }
            Group {
                switch helper.state {
                case .installing(let status, _): Text(status)
                case .failed(let why): Text(why)
                case .removing: Text("Removing…")
                case .notInstalled where helper.supported:
                    Text(helper.partial ? "Download resumes where it left off." : "\(size) download")
                case .notInstalled, .installed: EmptyView()
                }
            }
            .font(.caption).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .confirmationDialog("Download \(helper.model.name)?", isPresented: $confirmDownload, titleVisibility: .visible) {
            Button("Download") { helper.download() }
        } message: {
            Text("\(size) download from Hugging Face (Apache 2.0). \(detail)")
        }
        .confirmationDialog("Remove \(helper.model.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await helper.remove() } }
        } message: {
            Text("Removes \(title) from this folder and frees up to \(size).")
        }
    }
}

/// Reusable in-app click-through confirmation for opt-in non-commercial / research-use-only model downloads
/// (`qwen-research`, `CC BY-NC`, `CC BY-NC-SA`, `Modified OpenRAIL-M`; owner, 2026-12-22).
struct NonCommercialLicenseSheet: View {
    let models: [ManagedOCRModel]
    let summary: String
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @State private var accepted = false

    private var title: String {
        models.count == 1 ? "Non-Commercial License — \(models[0].model.name)" : "Non-Commercial Model Licenses"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.title3.weight(.semibold))
                .accessibilityIdentifier("ap.models.ncTermsTitle")
            Text(summary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            ForEach(models) { model in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(model.model.name) · \(model.license.category.rawValue)")
                        .font(.headline)
                    Text(model.license.notice)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    if let caveat = model.license.caveat {
                        Label(caveat, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Link("View \(model.model.name) license terms", destination: model.license.termsURL)
                        .font(.caption)
                }
            }
            Divider()
            Toggle("I confirm this download is for non-commercial or research use under these license terms.", isOn: $accepted)
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("ap.models.ncTermsAccept")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ap.models.ncTermsCancel")
                Button("Download", action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .disabled(!accepted)
                    .accessibilityIdentifier("ap.models.ncTermsDownload")
            }
        }
        .padding(20)
        .frame(width: 520)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ap.models.ncTermsSheet")
    }
}
