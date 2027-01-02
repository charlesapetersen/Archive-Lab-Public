import ArchiveCore
import Foundation

/// Tools select a reader first, so the selected image's collection must also be checked at dispatch.
@MainActor
struct ToolsOCRPrivacy {
    static let errorCode = "tools-image-privacy"
    private let staysOnMac: Bool
    private let settingsUnavailable: Bool
    private let trainingRules: [SettingsResolver]
    let resolvedImage: URL?
    var noTraining: Bool { !trainingRules.isEmpty }

    init(store: SettingsLayerStore, imageURL: URL? = nil) {
        let general = store.resolver(for: nil)
        let resolvedImage = imageURL?.resolvingSymlinksInPath().standardizedFileURL
        self.resolvedImage = resolvedImage
        var scopes = [general]
        var unavailable = store.readOnly
        if let imageURL, let resolvedImage {
            // An image reached through a link can have privacy settings at either location.
            var visited = Set<String>()
            for url in [imageURL.standardizedFileURL, resolvedImage] where visited.insert(url.path).inserted {
                do {
                    if let doc = try Self.collection(containing: url) { scopes.append(store.resolver(for: doc)) }
                } catch {
                    unavailable = true
                }
            }
        }
        settingsUnavailable = unavailable
        staysOnMac = scopes.contains { $0.resolve(.staysOnMac).value.bool == true }
        trainingRules = scopes.filter { $0.resolve(.noTraining).value.bool == true }
    }

    private static func collection(containing imageURL: URL) throws -> CollectionSettingsDocument? {
        var folder = imageURL.deletingLastPathComponent()
        while folder.pathComponents.count > 1 {
            switch CollectionSettingsFile.read(in: folder) {
            case .document(let doc): return doc
            case .unreadable, .refused: throw CocoaError(.fileReadUnknown)
            case .missing: break
            }
            if (try? RootMarker.read(at: folder)) != nil { break }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    func block(provider: LLMProvider, modelID: String, gateway: GatewayConfig? = nil,
               localAgent: LocalAgentConfig? = nil, usesSavedKey: Bool = true) -> String? {
        let localGateway = gateway.map {
            $0.managedWorkerModel != nil
                || GatewayConfig.customReadsOnThisMac(localModel: $0.isLocalModel, baseURL: $0.baseURL)
        }
        let local = localAgent == nil && (localGateway ?? (provider == .appleVision))
        if local { return nil }
        if settingsUnavailable {
            return "Couldn’t read the image’s privacy settings. Choose a reader that keeps pages on this Mac."
        }
        if staysOnMac && resolvedImage != nil {
            return "This image’s privacy settings keep pages on this Mac. Choose an on-device reader and use Test Resolution."
        }
        let way = SettingsTraining.readingWay(provider: provider, modelID: modelID, gateway: gateway != nil,
            gatewayKnown: SettingsTraining.gatewayHasKnownTerms(gateway), localAgent: localAgent?.tool)
        for rule in trainingRules {
            var resources = SettingsResources(macMemoryGB: 0)
            if usesSavedKey { resources.trainingOff = Set(rule.resolve(.trainingOff).value.strings ?? []) }
            if SettingsTraining.runWarning([(way, "reads the image")], resources: resources) != nil {
                return "This image’s privacy settings exclude routes that may train on it. Choose a different reader."
            }
        }
        return nil
    }
}
