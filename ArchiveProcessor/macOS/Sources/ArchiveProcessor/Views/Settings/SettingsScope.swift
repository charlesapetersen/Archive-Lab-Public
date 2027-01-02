import SwiftUI
import Combine
import Vision
import ProcessorCore

/// Which layer the Settings window edits (W49.proc-settings-redesign-core, `processor-settings-redesign.md` §5.1): the
/// general defaults, or the collection Process Files writes into (its output folder). The layered settings (`SettingsKey`)
/// follow it, read live through the collection's project and the general layer; the rest are this Mac's and apply to
/// every run. Shared by every tab, so a change in one shows in the others.
@MainActor
final class SettingsScopeModel: ObservableObject {
    enum Scope: Hashable { case general, collection }

    @Published var scope: Scope = .collection
    @Published private(set) var outputDestination: OutputDestination
    @Published private(set) var doc: CollectionSettingsDocument?
    @Published private(set) var problem: String?
    @Published private(set) var runCount = 0

    let store: SettingsLayerStore
    private let fixedFolder: URL?
    private let defaults: UserDefaults
    private var watching: AnyCancellable?
    private var destinationWatching: AnyCancellable?

    /// `folder` fixes the collection in place of Process Files' own (the headless test's scratch folder).
    init(store: SettingsLayerStore = .shared, folder: URL? = nil, defaults: UserDefaults = .standard) {
        self.store = store
        fixedFolder = folder
        self.defaults = defaults
        outputDestination = OutputDestination.current(in: defaults)
        // A write by another view (Process Files, the settings sheet) redraws the window and rereads the collection.
        watching = store.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.objectWillChange.send() }
        }
        // S-483: standalone ("Another app") mode ignores collection settings; watch outputDestination changes directly.
        destinationWatching = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.refreshOutputDestination() }
                } else {
                    Task { @MainActor [weak self] in self?.refreshOutputDestination() }
                }
            }
        reload()
    }

    /// The folder Process Files writes into, resolved exactly as it resolves it (the saved folder, else Downloads; the
    /// UI suite's own folder under test).
    var folder: URL? {
        if let fixedFolder { return fixedFolder }
        #if DEBUG
        if let folder = ProcessorUITestConfiguration.outputDirectory { return folder }
        #endif
        return ModelSelectionStore.savedOutputDirectory()
    }

    /// Whether standalone ("Another app") output mode is active, in which per-collection settings files are unused.
    var isStandalone: Bool { outputDestination.isStandalone }

    /// The scope actually edited: the general layer when there is no collection to edit or in standalone mode (F23/F24).
    var effectiveScope: Scope { (folder == nil || isStandalone) ? .general : scope }

    /// The layers as a batch in this scope sees them.
    var resolver: SettingsResolver {
        effectiveScope == .general ? store.resolver(for: nil) : store.resolver(for: doc)
    }

    /// The layers a Process Files run will read: the output folder's collection in Archive Reader mode, or general
    /// defaults alone in standalone ("Another app") mode (S-483).
    var runResolver: SettingsResolver {
        isStandalone ? store.resolver(for: nil) : store.resolver(for: doc)
    }

    /// Re-reads `DefaultsKeys.outputDestination` and reloads/clears the collection document if standalone mode changed.
    func refreshOutputDestination() {
        let current = OutputDestination.current(in: defaults)
        guard current != outputDestination else { return }
        outputDestination = current
        reload()
    }

    func resolve(_ key: SettingsKey) -> ResolvedSetting { resolver.resolve(key) }

    /// A grouped row describes the layer that supplied any of its saved answers.
    func settingsSourceLabel(for key: SettingsKey) -> String {
        let current = resolver
        let source = key.resolvedTogether.lazy.map { current.resolve($0) }.first { $0.layer != nil }
        return source?.settingsSourceLabel ?? "App default"
    }

    private func editsGeneral(_ key: SettingsKey) -> Bool {
        effectiveScope == .general || !key.allowed(in: .collection)
    }

    /// Whether the edited layer holds its own value for `key`, or for a key that resolves with it (so its row can
    /// restore the inherited value).
    func holdsOwn(_ key: SettingsKey) -> Bool { !held(with: key).isEmpty }

    /// The values the edited layer holds that `reset(key)` removes.
    func held(with key: SettingsKey) -> [SettingsKey] {
        let layer = editsGeneral(key) ? store.general : doc?.collection
        return key.resolvedTogether.filter { layer?.entry($0) != nil }
    }

    /// The value the edited layer would inherit after `reset(key)`.
    func inherited(_ key: SettingsKey) -> ResolvedSetting {
        var r = resolver
        r.collection = nil
        if editsGeneral(key) {
            r.project = nil
            for k in key.resolvedTogether { r.general.reset(k) }
        }
        return r.resolve(key)
    }

    /// The layer `reset(key)` falls back to; nil is the app's defaults. A grouped answer that layer left out resolves to
    /// the app default, but the layer still answers for the group.
    func inheritedLayer(_ key: SettingsKey) -> SettingsLayerKind? {
        key.resolvedTogether.lazy.compactMap { self.inherited($0).layer }.first
    }

    /// The reset button's tooltip: what goes, and what applies instead.
    func resetHelp(_ key: SettingsKey) -> String {
        guard key.resolvedTogether.count > 1 else {
            return "Remove this saved choice for \(key.label). The inherited value is \(key.describe(inherited(key).value))."
        }
        let going = held(with: key)
        let after = key.resolvedTogether.filter { going.contains($0) || inherited($0).layer != nil }
            .map { "\($0.label): \($0.describe(inherited($0).value))" }
        return "Remove the saved choices for \(going.map(\.label).joined(separator: ", ")). They are inherited together. The inherited values are \(after.joined(separator: "; "))."
    }

    /// Store `value` in the edited layer. A key only the general layer may hold always goes there.
    func set(_ key: SettingsKey, _ value: SettingsValue) {
        let source = SettingsSource.setByUser(Date())
        if editsGeneral(key) {
            problem = store.setGeneral(key, value, source: source) ? nil : (store.lastProblem ?? "The change could not be saved.")
            return
        }
        guard let folder else { return }
        if let written = store.updateCollection(in: folder, { _ = $0.collection.set(key, value, source: source) }) {
            doc = written
            problem = nil
        } else {
            problem = store.lastProblem ?? "The change could not be saved."
        }
    }

    /// Remove the edited layer's own value, with any that resolve with it, so the inherited one applies again.
    func reset(_ key: SettingsKey) {
        if editsGeneral(key) {
            var general = store.general
            let previousLanguages = general.entry(.languages)?.value.strings ?? []
            for k in key.resolvedTogether { general.reset(k) }
            let ok = store.replaceGeneral(general)
            problem = ok ? nil : store.lastProblem
            if ok && !previousLanguages.isEmpty && key.resolvedTogether.contains(.languages) {
                if UserDefaults.standard.stringArray(forKey: DefaultsKeys.readerLanguages) == previousLanguages {
                    UserDefaults.standard.removeObject(forKey: DefaultsKeys.readerLanguages)
                    let supported = (try? VNRecognizeTextRequest().supportedRecognitionLanguages()) ?? []
                    let derivedVision = ReaderLanguageSettings.visionDefaultsValue(for: previousLanguages, supported: supported)
                    if UserDefaults.standard.string(forKey: DefaultsKeys.visionLanguages) == derivedVision {
                        UserDefaults.standard.set(
                            ReaderLanguageSettings.visionDefaultsValue(for: [], supported: supported),
                            forKey: DefaultsKeys.visionLanguages
                        )
                    }
                }
            }
            return
        }
        updateCollection { doc in
            for k in key.resolvedTogether { doc.collection.reset(k) }
        }
    }

    /// Current material-profile answers for the edited scope.
    var materialAnswers: CollectionInterviewAnswers {
        let own: SettingsLayer? = effectiveScope == .general ? store.general : doc?.collection
        return CollectionInterviewAnswers(resolver: resolver, own: own)
    }

    /// Edit the material-profile group (`mix`, `strata`, `scripts`, `period`, `languages`, `historicalHebrewHandwriting`)
    /// in the currently selected scope without disturbing unrelated keys. Re-resolves from the latest stored
    /// layer inside the write closure so concurrent edits to other fields are never overwritten by a stale cache.
    func updateMaterialProfile(_ change: (inout CollectionInterviewAnswers) -> Void) {
        let now = Date()
        if effectiveScope == .general {
            var general = store.general
            var answers = CollectionInterviewAnswers(resolver: SettingsResolver(general: general), own: general)
            change(&answers)
            answers.applyMaterialProfile(to: &general, now: now)
            problem = store.replaceGeneral(general) ? nil : (store.lastProblem ?? "The change could not be saved.")
            return
        }
        updateCollection { [store] doc in
            var answers = CollectionInterviewAnswers(resolver: store.resolver(for: doc), own: doc.collection)
            change(&answers)
            answers.applyMaterialProfile(to: &doc.collection, now: now)
        }
    }

    func updateCollection(_ change: (inout CollectionSettingsDocument) -> Void) {
        guard let folder else { return }
        if let written = store.updateCollection(in: folder, change) {
            doc = written
            problem = nil
        } else {
            problem = store.lastProblem
        }
    }

    /// Reread the collection's document (on a change of folder, destination, or after another view wrote it).
    func reload() {
        let current = OutputDestination.current(in: defaults)
        if current != outputDestination { outputDestination = current }
        guard !isStandalone, let folder else { doc = nil; problem = nil; runCount = 0; return }
        runCount = CollectionSettingsFile.runCount(in: folder)
        switch CollectionSettingsFile.read(in: folder) {
        case .document(let d): doc = d; problem = nil
        case .missing: doc = nil; problem = nil
        case .unreadable:
            doc = nil
            problem = "This collection's settings file could not be read. It will be set aside, not deleted, when the collection's settings are next saved."
        case .refused(let e): doc = nil; problem = "This collection's settings were left alone: \(e.description)."
        }
    }

    /// The settings the collection holds for the scope bar's list. The first held key represents each group.
    var heldKeys: [SettingsKey] {
        guard let doc else { return [] }
        return doc.collection.entries.keys.map(SettingsKey.init(rawValue:))
            .filter { key in
                doc.collection.entry(key) != nil
                    && key.resolvedTogether.first { doc.collection.entry($0) != nil } == key
            }
            .sorted { $0.heldLabel < $1.heldLabel }
    }

    /// What the collection holds in a `heldKeys` row, one line per value.
    func heldLines(_ key: SettingsKey) -> [String] {
        let keys = key.resolvedTogether
        guard keys.count > 1 else { return [key.describe(resolve(key).value)] }
        return keys.compactMap { k in doc?.collection.entry(k).map { "\(k.label): \(k.describe($0.value))" } }
    }
}

extension SettingsKey {
    /// The name of this key's row in the list of settings a collection holds.
    var heldLabel: String {
        switch resolvedTogether.first {
        case .mix: return "Documents and writing"
        case .priorities: return "Priorities and weights"
        default: return label
        }
    }
}

extension ResolvedSetting {
    /// Keep provenance in the saved record, and show only where the Settings row gets its value.
    var settingsSourceLabel: String {
        switch layer {
        case nil: return "App default"
        case .general?: return "From general settings"
        case .project?: return "From project “\(layerName ?? "")”"
        case .collection?: return "Set for this collection"
        }
    }
}

struct LayeredSourceLine: View {
    @EnvironmentObject private var scope: SettingsScopeModel
    let key: SettingsKey

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(scope.settingsSourceLabel(for: key))
                .font(.caption2).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ap.settings.source.\(key.rawValue)")
            if scope.holdsOwn(key) {
                Spacer()
                UseInheritedSettingButton(key: key)
                    .accessibilityIdentifier("ap.settings.reset.\(key.rawValue)")
            }
        }
    }
}

struct UseInheritedSettingButton: View {
    @EnvironmentObject private var scope: SettingsScopeModel
    let key: SettingsKey

    var body: some View {
        let title = switch scope.inheritedLayer(key) {
        case .project?: "Use Project Setting"
        case .general?: "Use General Setting"
        default: "Use App Default"
        }
        Button(title) { scope.reset(key) }
            .controlSize(.small)
            .help(scope.resetHelp(key))
    }
}

/// A switch kept in the settings layers: it reads the edited scope's value and writes the edited layer.
struct LayeredToggle<Label: View>: View {
    @EnvironmentObject private var scope: SettingsScopeModel
    let key: SettingsKey
    var identifier: String? = nil
    @ViewBuilder var label: () -> Label

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: Binding(get: { scope.resolve(key).value.bool ?? false },
                                 set: { scope.set(key, .bool($0)) })) { label() }
                .accessibilityIdentifier(identifier ?? "ap.settings.\(key.rawValue)")
            LayeredSourceLine(key: key)
        }
    }
}

extension LayeredToggle where Label == Text {
    init(_ title: String, key: SettingsKey, identifier: String? = nil) {
        self.init(key: key, identifier: identifier) { Text(title) }
    }
}

/// A title with its "?" popover, for a row's label.
struct HelpLabel: View {
    let title: String
    let help: String
    let handbook: Handbook.Section?

    init(_ title: String, help: String, handbook: Handbook.Section? = nil) {
        self.title = title
        self.help = help
        self.handbook = handbook
    }

    var body: some View {
        HStack {
            Text(title)
            HelpButton(text: help, handbook: handbook)
        }
    }
}
