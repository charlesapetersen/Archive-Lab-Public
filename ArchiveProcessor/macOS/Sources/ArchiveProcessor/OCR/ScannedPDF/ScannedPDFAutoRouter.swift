import Foundation
import ProcessorCore

/// App-side wrapper over `AtlasLocalModelRouter.scannedPDFKindReaderTags` for Scanned PDFs mode
/// (W50.beta2-proc-r8-flexible-local-atlas, F29).
enum ScannedPDFAutoRouter {
    /// Live Mac convenience wrapper reading installed local models, privacy setting, and general
    /// language/script hints from the app's stores.
    @MainActor
    static func effectiveKindReaderTags(
        for settings: ScannedPDFSettings,
        defaults d: UserDefaults = .standard,
        store: SettingsLayerStore = .shared
    ) -> [PageKindName: String] {
        guard settings.autoRouteByItemKind else {
            return settings.activePageKindReaderTags
        }
        let installedIDs = Set(ManagedOCRModel.allCases.compactMap { model -> String? in
            (model.canBeSelectedReader && ManagedLocalOCR.shared.state(model) == .installed) ? model.rawValue : nil
        })
        let gatewayLocal = GatewayConfig.customReadsOnThisMac(
            localModel: d.bool(forKey: DefaultsKeys.gatewayLocalModel),
            baseURL: d.string(forKey: DefaultsKeys.gatewayBaseURL) ?? ""
        )
        let defaultReadsOnThisMac = ReaderChoice(tag: settings.readerTag)?
            .readsOnThisMac(gatewayLocal: gatewayLocal) ?? true
        let resolver = store.resolver(for: nil)
        let pagesStayOnMac = ReaderChoice.grayOffMac(
            staysOnMac: resolver.resolve(.staysOnMac).value.bool == true
        )
        let material = CollectionInterviewAnswers(resolver: resolver)
        return AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: true,
            defaultReaderTag: settings.readerTag,
            defaultReadsOnThisMac: defaultReadsOnThisMac,
            explicitOverrides: settings.activePageKindReaderTags,
            installedModelIDs: installedIDs,
            memoryGB: LocalModelRoute.thisMacMemoryGB,
            pagesStayOnMac: pagesStayOnMac,
            languages: material.languages,
            scripts: material.selectedScripts.map(\.rawValue),
            era: material.atlasEra,
            appleVisionTag: material.verticalText ? settings.readerTag : ScannedPDFSettings.builtInReaderTag
        )
    }
}
