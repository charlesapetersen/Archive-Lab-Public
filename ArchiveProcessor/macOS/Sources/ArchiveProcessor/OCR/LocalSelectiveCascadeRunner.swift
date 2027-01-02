import Foundation
import os
import ProcessorCore
import VisionOCRKit

/// App-side runner for the local selective-reread cascade
/// (`W52.proc-local-selective-cascade-and-dewarp`, `LOCAL_MODEL_INTEGRATION.md` §6).
///
/// Runs in **shadow mode by default** (`localSelectiveCascadeActiveEnabled == false`), logging
/// privacy-safe structured telemetry against `always-primary`, `failure-only`, and `always-specialist`
/// baselines without modifying OCR output. When active mode is explicitly enabled, executes at most
/// one installed local specialist (offline only) on the exact same agreed orientation/pixels and
/// preserves usable first output on any failure, repetition loop, or evidence loss.
enum LocalSelectiveCascadeRunner {
    private static let log = Logger(subsystem: "com.archivesuite.ArchiveProcessor", category: "LocalCascade")

    /// Active execution stays OFF by default (shadow-first rollout).
    static var activeModeEnabled: Bool {
        UserDefaults.standard.bool(forKey: "localSelectiveCascadeActiveEnabled")
    }

    static var currentMode: LocalSelectiveCascade.Mode {
        activeModeEnabled ? .active : .shadow
    }

    /// Maps an `OCRResult` into a categorized `PrimaryOutcome`, distinguishing deliberate
    /// sparse-page abstention from failure/empty/timeout/cut-off.
    static func classifyOutcome(_ result: OCRResult) -> LocalSelectiveCascade.PrimaryOutcome {
        if let text = result.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .usable
        }
        if let code = result.errorCode?.lowercased(), !code.isEmpty {
            if code.contains("timeout") { return .timeout }
            if code == OCRFailureCode.cutOff.lowercased() || code.contains("length") { return .cappedOrCutOff }
            if code.contains("loop") { return .loopDetected }
            if code.contains("runtime") || code.contains("missing") { return .runtimeOrModelMissing }
            return .error
        }
        if let msg = result.errorMessage, !msg.isEmpty {
            return .error
        }
        // Blank/empty text with no error code or error message indicates a deliberate sparse/blank page abstention.
        return .deliberateSparseAbstention
    }

    /// Resolves installed local specialist IDs (offline only, no network calls or downloads).
    static func installedSpecialistIDs() -> Set<String> {
        Set(
            ManagedOCRModel.allCases
                .filter { LocalModelSupervisor.isInstalled($0.model) }
                .map(\.rawValue)
        )
    }

    /// Ordered general local specialist fallback chain (stronger specialists first).
    static let defaultCandidateOrder: [String] = [
        ManagedOCRModel.ovisOCR3.rawValue,
        ManagedOCRModel.lightOnOCR3_4B.rawValue,
        ManagedOCRModel.qwen35_9B.rawValue,
        ManagedOCRModel.qwen3VL8B.rawValue,
        ManagedOCRModel.paddleOCR_VL18.rawValue,
        ManagedOCRModel.indraFull12.rawValue,
    ]

    /// Looks up a managed local `GatewayConfig` for an installed specialist model ID.
    static func installedGateway(for modelID: String) -> GatewayConfig? {
        guard let managed = ManagedOCRModel(rawValue: modelID),
              let gateway = PageKindRouting.managedGateway(managed),
              gateway.isLocalModel,
              gateway.baseURL == ManagedOCRModel.baseURL else {
            return nil
        }
        return gateway
    }

    /// Executes a single offline local specialist reread using `PageReaders.reader` on the exact
    /// same agreed orientation (`rotationDegrees`) as the primary reader, writing a temporary
    /// rotated scratch JPEG when `rotationDegrees % 360 != 0` so the source file is never touched.
    static func readWithSpecialist(
        _ imageURL: URL,
        rotationDegrees: Int = 0,
        gateway: GatewayConfig
    ) async throws -> OCRResult {
        try Task.checkCancellation()
        var readURL = imageURL
        var tempURL: URL?
        let normRotation = ((rotationDegrees % 360) + 360) % 360
        if normRotation != 0 {
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("ap-cascade-\(UUID().uuidString).jpg")
            guard ImageEncoding.writeSizedJPEG(from: imageURL, to: scratch, targetMB: 0, rotationDegrees: normRotation) else {
                try? FileManager.default.removeItem(at: scratch)
                throw CocoaError(.fileWriteUnknown)
            }
            readURL = scratch
            tempURL = scratch
        }
        defer {
            if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
        }
        try Task.checkCancellation()
        let reader = try PageReaders.reader(
            provider: .appleVision,
            model: gateway.asLLMModel(),
            apiKey: LocalModelRoute.placeholderKey,
            thinkingLevel: nil,
            gateway: gateway,
            newspaperLayout: false
        )
        return try await reader.read(PageReaderInput(imageURL: readURL)).detail
    }

    /// The run elects offline-only rereads. An Apple Vision run with cloud judgement is a hybrid run.
    static func offlineModelID(
        provider: LLMProvider, model: LLMModel, gateway: GatewayConfig?, localAgent: LocalAgentConfig?,
        visionTextLLM: LLMTextConfiguration?, postCorrectionEnabled: Bool = false
    ) -> String? {
        guard localAgent == nil, visionTextLLM?.isUsable != true,
              !postCorrectionEnabled else { return nil }
        if let gateway {
            return gateway.isLocalModel && gateway.localEscalates != true
                && (gateway.baseURL == ManagedOCRModel.baseURL || LocalModelRoute.isLoopback(gateway.baseURL))
                ? gateway.modelID : nil
        }
        return provider == .appleVision ? model.id : nil
    }

    struct DeferredCandidate: Sendable {
        let index: Int
        let jobID: OCRJob.ID
        let imageURL: URL
        let first: OCRResult
        let decision: LocalSelectiveCascade.Decision
        let specialistID: String
        let rotationDegrees: Int
        let pageKind: PageKind?
    }

    /// Evaluates optional work without consuming an active admission for something that might never run.
    @MainActor
    static func evaluate(
        _ first: OCRResult, index: Int, jobID: OCRJob.ID, imageURL: URL, runModelID: String,
        preparedRotation: Int?, pageKind: PageKind?, userOverrideModelID: String?,
        outputDirectory: URL? = nil,
        breaker: LocalSelectiveCascade.CircuitBreaker
    ) -> DeferredCandidate? {
        guard !Task.isCancelled, first.imported == nil, first.imageCorrectionApplied != true else { return nil }
        breaker.notePage(imageURL.standardizedFileURL.path)
        // Whole-page and tiled newspaper readers already made a layout choice for this page.
        guard first.newspaperReadWhole != true, first.newspaperLayout == nil,
              first.pageReader?.reason != .lowVisionConfidence else { return nil }

        let firstModelID = first.pageReader?.model ?? runModelID
        let availableIDs = installedSpecialistIDs()
        let evidence = ScriptPrePassCache.shared.evidence(for: imageURL)
        let scriptDecision = evidence.map {
            ScriptPrePassRouter.decide(from: $0, installedIDs: availableIDs, runDefaultModelID: firstModelID,
                                      userOverrideModelID: userOverrideModelID, pageKind: pageKind,
                                      outputDirectory: outputDirectory)
        }
        // A number of detected lines gives no word-count baseline for unspaced text
        // or narrow columns. Vertical evidence goes to the script router.
        let decision = LocalSelectiveCascade.evaluate(
            signals: .init(
                firstModelID: firstModelID, firstOutcome: classifyOutcome(first),
                firstText: first.text, firstErrorCode: first.errorCode,
                visionLineConfidence: first.visionPhotoRetryFailed == true ? nil : first.visionLineConfidence,
                isPrintedTypedPhoto: pageKind.map { VisionPhotoRetry.eligible($0) } ?? false,
                scriptDecision: scriptDecision,
                userOverrideModelID: userOverrideModelID, installedLocalModelIDs: availableIDs,
                candidateOrder: defaultCandidateOrder, offlineOnly: true
            ),
            mode: currentMode, optionalBudgetAvailable: breaker.canAdmitOptional()
        )
        log.debug("local-cascade[\(decision.mode.rawValue, privacy: .public)] trigger=\(decision.trigger.rawValue, privacy: .public) candidate=\(decision.candidateSpecialistID ?? "none", privacy: .public) willExec=\(decision.willExecute)")

        guard !Task.isCancelled else { return nil }
        guard let specialist = decision.candidateSpecialistID, installedGateway(for: specialist) != nil else {
            LocalCascadeShadowLedger.shared.record(decision: decision)
            return nil
        }
        guard decision.willExecute else {
            if decision.trigger != .failure { breaker.admitOptional() }
            LocalCascadeShadowLedger.shared.record(decision: decision)
            return nil
        }
        return DeferredCandidate(
            index: index, jobID: jobID, imageURL: imageURL, first: first,
            decision: decision, specialistID: specialist, rotationDegrees: first.rotationDegrees != 0
                ? first.rotationDegrees : (preparedRotation ?? 0), pageKind: pageKind
        )
    }

    /// Runs both the sequential and deferred reread through the same acceptance and provenance rules.
    @MainActor
    static func execute(
        _ candidate: DeferredCandidate,
        admitOptional: () -> Bool,
        reread: (URL, Int, GatewayConfig) async throws -> OCRResult = readWithSpecialist
    ) async -> OCRResult? {
        let decision = candidate.decision
        guard !Task.isCancelled else { return nil }
        guard let gateway = installedGateway(for: candidate.specialistID) else {
            LocalCascadeShadowLedger.shared.record(decision: decision)
            return nil
        }
        guard decision.trigger == .failure || admitOptional() else {
            LocalCascadeShadowLedger.shared.recordBudgetBlocked()
            return nil
        }
        do {
            let reply = try await reread(candidate.imageURL, candidate.rotationDegrees, gateway)
            guard !Task.isCancelled else { return nil }
            let acceptance = LocalSelectiveCascade.evaluateAcceptance(
                trigger: decision.trigger, firstText: candidate.first.text, firstOutcome: classifyOutcome(candidate.first),
                candidateText: reply.text, candidateOutcome: classifyOutcome(reply)
            )
            LocalCascadeShadowLedger.shared.record(decision: decision, executed: true, acceptance: acceptance)
            guard acceptance.accepted, let text = reply.text else { return nil }
            var reader = PageReaderRecord(
                kind: candidate.pageKind?.kind.rawValue ?? candidate.first.pageReader?.kind,
                confidence: candidate.pageKind?.confidence ?? candidate.first.pageReader?.confidence,
                reason: .localCascade, provider: gateway.displayName, model: gateway.modelID
            )
            reader.readingKind = candidate.first.pageReader?.readingKind
            return candidate.first.adoptingLocalCascade(text: text, rotationDegrees: candidate.rotationDegrees, reader: reader)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  (error as? LocalModelSupervisor.Failure) != .stopped else { return nil }
            let acceptance = LocalSelectiveCascade.Acceptance.keepFirst(reason: "Local specialist reread failed.")
            LocalCascadeShadowLedger.shared.record(decision: decision, executed: true, acceptance: acceptance)
            return nil
        }
    }
}

extension OCRProcessor {
    func makeLocalCascadeBreaker() -> LocalSelectiveCascade.CircuitBreaker {
        guard let run = activePendingRun else { return .init() }
        let reserved = run.localCascadeOptionalIndices ?? []
        let indices = Set(reserved + run.completedResults.keys.compactMap { Int($0) })
        let seen = indices.compactMap { index in
            run.fileURLs.indices.contains(index) ? run.fileURLs[index].standardizedFileURL.path : nil
        }
        return .init(seenPages: Set(seen), optionalEscalations: reserved.count)
    }

    private func ownsCascadeJob(_ candidate: LocalSelectiveCascadeRunner.DeferredCandidate) -> Bool {
        !Task.isCancelled && !drainingPages
            && jobs.indices.contains(candidate.index) && jobs[candidate.index].id == candidate.jobID
    }

    private func admitLocalCascade(
        _ candidate: LocalSelectiveCascadeRunner.DeferredCandidate,
        breaker: LocalSelectiveCascade.CircuitBreaker
    ) -> Bool {
        guard ownsCascadeJob(candidate), breaker.canAdmitOptional() else { return false }
        if var run = activePendingRun {
            let index = candidate.index
            var reserved = run.localCascadeOptionalIndices ?? []
            guard run.fileURLs.indices.contains(index), !reserved.contains(index),
                  run.fileURLs[index].standardizedFileURL == candidate.imageURL.standardizedFileURL else {
                return false
            }
            reserved.append(index)
            run.localCascadeOptionalIndices = reserved
            run.runFingerprint = Self.pendingRunFingerprintV2(run)
            guard run.runFingerprint != nil, Self.savePendingRun(run) else { return false }
            activePendingRun = run
        }
        return breaker.admitOptional().allowed
    }

    /// Prepare the same candidate for fresh and resumed runs, with the selected page's frozen override.
    func evaluateLocalSelectiveCascadeForBatch(
        _ reading: OCRResult, index: Int, jobID: OCRJob.ID, imageURL: URL, runModelID: String?,
        preparedRotation: Int? = nil, breaker: LocalSelectiveCascade.CircuitBreaker
    ) -> LocalSelectiveCascadeRunner.DeferredCandidate? {
        guard let runModelID, !Task.isCancelled, !drainingPages,
              jobs.indices.contains(index), jobs[index].id == jobID else { return nil }
        let entry = activePendingRun?.runtimeConfig?.pageReaders?.entry(for: imageURL)
        return LocalSelectiveCascadeRunner.evaluate(
            reading, index: index, jobID: jobID, imageURL: imageURL, runModelID: runModelID,
            preparedRotation: preparedRotation, pageKind: entry?.kind,
            userOverrideModelID: entry?.choice.reason == .override ? entry?.choice.modelID : nil,
            outputDirectory: activeRunConfig?.outputDirectory, breaker: breaker
        )
    }

    private func executeLocalCascade(
        _ candidate: LocalSelectiveCascadeRunner.DeferredCandidate, breaker: LocalSelectiveCascade.CircuitBreaker
    ) async -> OCRResult? {
        guard ownsCascadeJob(candidate) else { return nil }
        let reading = await LocalSelectiveCascadeRunner.execute(candidate, admitOptional: {
            self.admitLocalCascade(candidate, breaker: breaker)
        })
        return ownsCascadeJob(candidate) ? reading : nil
    }

    /// Run staged candidates grouped by specialist after the primary model releases the supervisor.
    func runDeferredLocalSelectiveCascade(
        _ candidates: [LocalSelectiveCascadeRunner.DeferredCandidate], breaker: LocalSelectiveCascade.CircuitBreaker,
        model: LLMModel, outputDirectory: URL, runConfig: SessionProcessingConfig?
    ) async {
        var order: [String] = []
        var groups: [String: [LocalSelectiveCascadeRunner.DeferredCandidate]] = [:]
        for candidate in candidates {
            if groups[candidate.specialistID] == nil { order.append(candidate.specialistID) }
            groups[candidate.specialistID, default: []].append(candidate)
        }
        for specialist in order {
            guard !Task.isCancelled, !drainingPages else { return }
            guard let group = groups[specialist], LocalSelectiveCascadeRunner.installedGateway(for: specialist) != nil else { continue }
            guard breaker.canAdmitOptional() || group.contains(where: { $0.decision.trigger == .failure }) else {
                for _ in group { LocalCascadeShadowLedger.shared.recordBudgetBlocked() }
                continue
            }
            let stageModel = ManagedOCRModel(rawValue: specialist)?.model
            await LocalModelSupervisor.serving.withInstalledStage(stageModel) {
                for candidate in group {
                    guard !Task.isCancelled, !self.drainingPages else { break }
                    guard let reading = await self.executeLocalCascade(candidate, breaker: breaker) else { continue }
                    _ = await self.handleOCRResult(
                        reading, index: candidate.index, jobID: candidate.jobID, url: candidate.imageURL,
                        model: model, outputDirectory: outputDirectory, runConfig: runConfig
                    )
                }
            }
        }
    }

    func applyLocalSelectiveCascade(
        _ reading: OCRResult, index: Int, jobID: OCRJob.ID, imageURL: URL, runModelID: String?,
        preparedRotation: Int? = nil, breaker: LocalSelectiveCascade.CircuitBreaker
    ) async -> OCRResult {
        guard let candidate = evaluateLocalSelectiveCascadeForBatch(
            reading, index: index, jobID: jobID, imageURL: imageURL, runModelID: runModelID,
            preparedRotation: preparedRotation, breaker: breaker
        ) else { return reading }
        return await executeLocalCascade(candidate, breaker: breaker) ?? reading
    }
}

/// Thread-safe in-memory ledger of shadow/active local cascade decisions for telemetry and tests.
final class LocalCascadeShadowLedger: @unchecked Sendable {
    static let shared = LocalCascadeShadowLedger()

    private let lock = OSAllocatedUnfairLock<LocalSelectiveCascade.BaselineCounters>(
        initialState: LocalSelectiveCascade.BaselineCounters()
    )

    func record(decision: LocalSelectiveCascade.Decision, executed: Bool = false,
                acceptance: LocalSelectiveCascade.Acceptance? = nil) {
        lock.withLock { $0.record(decision: decision, executed: executed, acceptance: acceptance) }
    }

    func recordBudgetBlocked() {
        lock.withLock { $0.totalPages += 1 }
    }

    func snapshot() -> LocalSelectiveCascade.BaselineCounters {
        lock.withLock { $0 }
    }

    func reset() {
        lock.withLock { $0 = LocalSelectiveCascade.BaselineCounters() }
    }
}
