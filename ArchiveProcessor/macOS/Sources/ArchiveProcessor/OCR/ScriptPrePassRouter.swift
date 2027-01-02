import CoreGraphics
import Foundation
import ImageIO
import os
import ProcessorCore
import UniformTypeIdentifiers

/// App-side shadow script/language/vertical/RTL pre-pass router (W52.proc-local-full-indra-and-script-router).
///
/// Queries Full Indra 1.2's `script.onnx` / `orient.onnx` / `hw.onnx` via `LocalModelSupervisor.serving.probeScript`
/// when Full Indra 1.2 is installed, or falls back to the zero-weight geometry/text control (`VerticalScript` +
/// Unicode-block summary). Runs in **shadow mode by default**, logging privacy-safe structured telemetry alongside
/// `PageKindClassifier` and `VerticalScript` without ever overriding explicit user choices.
enum ScriptPrePassRouter {
    private static let log = Logger(subsystem: "com.archivesuite.ArchiveProcessor", category: "ScriptRouter")
    /// Cap downscaled JPEG bytes sent to `/v1/script-probe` well below the worker's 40 MB JSON limit.
    private static let maxProbeImageBytes = 12_000_000
    private static let maxProbeLongEdge = 2048

    /// Automatic script routing stays OFF by default until enabled for demonstrated strata.
    static var automaticRoutingEnabled: Bool {
        UserDefaults.standard.bool(forKey: "scriptRouterAutomaticEnabled")
    }

    /// Reads the saved collection/project/general languages and scripts from `SettingsLayerStore`,
    /// falling back to `DefaultsKeys.readerLanguages` (`[String]`) when no settings layer answers `.languages`.
    @MainActor
    static func savedCollectionHints(
        outputDirectory: URL? = nil,
        defaults d: UserDefaults = .standard,
        store: SettingsLayerStore = .shared
    ) -> (languages: [String], scripts: [String]) {
        let dir: URL? = outputDirectory ?? {
            guard let path = d.string(forKey: DefaultsKeys.outputDirectory), !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path)
        }()
        let resolver = store.resolver(at: dir)
        let languages = ReaderLanguageSettings.runLanguages(resolver.resolve(.languages), defaults: d)
        let scripts = CollectionInterviewAnswers(resolver: resolver).selectedScripts.map(\.rawValue)
        return (languages, scripts)
    }

    /// Downscales and JPEG-encodes `imageURL` off the main actor so large archival scans never block UI
    /// or exceed the worker's JSON body limit.
    private nonisolated static func prepareProbeImageData(_ imageURL: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxProbeLongEdge,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(dest, thumb, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), mutable.length > 0, mutable.length <= maxProbeImageBytes else {
            return nil
        }
        return mutable as Data
    }

    /// Runs a shadow pre-pass for `imageURL` using Full Indra 1.2's `script.onnx` when installed,
    /// combined with existing `PageKind` and `VerticalScript` evidence. Never downloads models or
    /// makes network calls; returns nil if neither Indra nor control signals are available.
    @MainActor
    static func evaluateShadow(
        imageURL: URL,
        pageKind: PageKind?,
        verticalGeometryWarning: Bool = false,
        controlText: String? = nil,
        runDefaultModelID: String,
        userOverrideModelID: String? = nil,
        collectionLanguages: [String]? = nil,
        collectionScripts: [String]? = nil
    ) async -> ScriptRouter.Decision? {
        guard !Task.isCancelled, let file = PageVisionCache.FileIdentity(imageURL) else { return nil }
        let installedIDs = LocalSelectiveCascadeRunner.installedSpecialistIDs()
        var evidence: ScriptPrePassEvidence?
        if installedIDs.contains(ManagedOCRModel.indraFull12.rawValue),
           LocalModelSupervisor.serving.canUseWithoutEviction(ManagedOCRModel.indraFull12.model) {
            let imageData = await Task.detached(priority: .utility) {
                Self.prepareProbeImageData(imageURL)
            }.value
            guard !Task.isCancelled else { return nil }
            if let imageData {
                do {
                    let probeData = try await LocalModelSupervisor.serving.probeScript(
                        ManagedOCRModel.indraFull12.model,
                        image: imageData,
                        timeout: 20,
                        allowEviction: false,
                        proceed: { !Task.isCancelled }
                    )
                    if let parsed = ScriptPrePassEvidence.fromIndraProbeJSON(
                        probeData,
                        verticalGeometryWarning: verticalGeometryWarning,
                        pageKindHint: pageKind?.kind,
                        pageKindConfidence: pageKind?.confidence
                    ) {
                        evidence = parsed
                    } else {
                        log.notice("script-router[shadow] probe-decode-failed fallback=control")
                    }
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError),
                          (error as? LocalModelSupervisor.Failure) != .stopped else { return nil }
                    log.notice("script-router[shadow] probe-failed reason=\(String(describing: type(of: error)), privacy: .public) fallback=control")
                }
            } else {
                log.notice("script-router[shadow] image-prep-skipped fallback=control")
            }
        }

        if evidence == nil {
            if let text = controlText, !text.isEmpty || verticalGeometryWarning {
                evidence = ScriptPrePassEvidence.fromGeometryControl(
                    text: text,
                    verticalGeometryWarning: verticalGeometryWarning,
                    pageKindHint: pageKind?.kind,
                    pageKindConfidence: pageKind?.confidence
                )
            } else if verticalGeometryWarning {
                evidence = ScriptPrePassEvidence.fromGeometryControl(
                    text: "",
                    verticalGeometryWarning: true,
                    pageKindHint: pageKind?.kind,
                    pageKindConfidence: pageKind?.confidence
                )
            }
        }

        guard !Task.isCancelled, let evidence, PageVisionCache.FileIdentity(imageURL) == file else { return nil }
        ScriptPrePassCache.shared.record(evidence, for: file)
        let decision = decide(
            from: evidence, installedIDs: installedIDs, runDefaultModelID: runDefaultModelID,
            userOverrideModelID: userOverrideModelID, pageKind: pageKind,
            collectionLanguages: collectionLanguages, collectionScripts: collectionScripts
        )
        log.info("\(decision.logSummary, privacy: .public)")
        return decision
    }

    /// Routing choices are evaluated with the current run's model and preferences at the point of use.
    @MainActor
    static func decide(
        from raw: ScriptPrePassEvidence, installedIDs: Set<String>, runDefaultModelID: String,
        userOverrideModelID: String?, pageKind: PageKind?,
        collectionLanguages: [String]? = nil, collectionScripts: [String]? = nil,
        outputDirectory: URL? = nil, defaults: UserDefaults = .standard,
        settingsStore: SettingsLayerStore = .shared
    ) -> ScriptRouter.Decision {
        let hints: (languages: [String], scripts: [String]) = (collectionLanguages == nil || collectionScripts == nil)
            ? savedCollectionHints(outputDirectory: outputDirectory, defaults: defaults, store: settingsStore)
            : ([], [])
        let evidence = ScriptPrePassEvidence(
            source: raw.source, lineCount: raw.lineCount, scriptProbabilities: raw.scriptProbabilities,
            regionCoverage: raw.regionCoverage, verticalProbability: raw.verticalProbability,
            verticalGeometryWarning: raw.verticalGeometryWarning, rtlProbability: raw.rtlProbability,
            rtlCoverage: raw.rtlCoverage, handwritingLineFraction: raw.handwritingLineFraction,
            pageKindHint: pageKind?.kind ?? raw.pageKindHint, pageKindConfidence: pageKind?.confidence ?? raw.pageKindConfidence,
            collectionLanguages: collectionLanguages ?? hints.languages, collectionScripts: collectionScripts ?? hints.scripts
        )
        return ScriptRouter.evaluate(
            evidence: evidence, installedModelIDs: installedIDs, runDefaultModelID: runDefaultModelID,
            userOverrideModelID: userOverrideModelID, memoryGB: LocalModelSupervisor.currentProfile.memoryGB,
            automaticRoutingEnabled: automaticRoutingEnabled
        )
    }
}

/// Keeps probe evidence for an unchanged file. Replacing one entry leaves the rest available.
final class ScriptPrePassCache: @unchecked Sendable {
    static let shared = ScriptPrePassCache()
    private struct Cache {
        var order: [PageVisionCache.FileIdentity] = []
        var evidence: [PageVisionCache.FileIdentity: ScriptPrePassEvidence] = [:]
    }
    private let lock = OSAllocatedUnfairLock(initialState: Cache())
    private let maxEntries = 512

    func record(_ evidence: ScriptPrePassEvidence, for file: PageVisionCache.FileIdentity) {
        lock.withLock {
            if $0.evidence[file] == nil {
                if $0.order.count >= maxEntries {
                    let oldest = $0.order.removeFirst()
                    $0.evidence.removeValue(forKey: oldest)
                }
                $0.order.append(file)
            }
            $0.evidence[file] = evidence
        }
    }

    func evidence(for url: URL) -> ScriptPrePassEvidence? {
        guard let file = PageVisionCache.FileIdentity(url) else { return nil }
        return lock.withLock { $0.evidence[file] }
    }
}
