#if DEBUG // W40.a5: a test driver/contract, compiled out of Release
import AppKit
import ArchiveCore
import Foundation
import PDFKit
import ProcessorCore

/// Key-free, no-network contract for W41.app-ocr-cascade. Drives the REAL `OCRProcessor.performOCRCall` through the
/// injected HTTP transport: the cheap first reader answers each page with a canned failure or success, the
/// escalation route answers its own, keys come from `OCRCascade.keyOverride` and Apple Vision's word count from
/// `OCRCascade.visionWordsOverride` instead of the Keychain and a real image. Checks which failures escalate and
/// which never spend a second call, the per-page record, the fall-through to the refusal readers, the opt-in
/// disagreement check, every client's cut-off and unparsable codes, and the run snapshot.
///
/// Run via `scripts/test-ocr-cascade.sh`.
@MainActor
enum OCRCascadeTestDriver {
    nonisolated static let envKey = "OCRCASCADE_TEST"
    nonisolated static var isWindowlessLaunch: Bool {
        ProcessInfo.processInfo.environment["ARCHIVEPROC_HEADLESS"] == "1"
            && ProcessInfo.processInfo.environment[envKey] == "1"
    }

    private static var didRun = false

    static func runIfRequested() {
        guard !didRun, isWindowlessLaunch else { return }
        didRun = true
        Task { finish(await run()) }
    }

    /// What each fake endpoint answers, by host, and every host called.
    private actor Script {
        var answers: [String: (Int, String)] = [:]
        var hosts: [String] = []
        var transportError: NSError?
        /// A host whose answer waits until the request is cancelled (a Stop mid-read).
        var hanging: String?
        func set(_ answers: [String: (Int, String)], hanging: String? = nil, transportError: NSError? = nil) {
            self.answers = answers; hosts = []; self.hanging = hanging
            self.transportError = transportError
        }
        func hangs(_ request: URLRequest) -> Bool { hanging.map { (request.url?.host ?? "").contains($0) } ?? false }
        func answer(_ request: URLRequest) throws -> (Int, String) {
            let host = request.url?.host ?? ""
            hosts.append(host)
            if let transportError { throw transportError }
            for (key, value) in answers where host.contains(key) { return value }
            return (404, "{}")
        }
        func calls() -> [String] { hosts }
    }

    private static func run() async -> [String] {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("APOCRCascade-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        var results: [String] = []
        func check(_ name: String, _ condition: Bool) {
            results.append("\(condition ? "PASS" : "FAIL"): \(name)")
        }
        guard let image = makeJPEG(at: root.appendingPathComponent("page.jpg")) else {
            return ["FAIL: fixture JPEG could not be created"]
        }

        var primaryFailure = OCRResult(
            text: nil, classification: nil, errorMessage: "Timed out", errorCode: "timeout",
            secondReader: SecondReader(provider: "Earlier", model: "Reader", firstCode: "timeout"),
            readingCodes: ["timeout"]
        )
        primaryFailure.rotationUnsure = true
        let recovered = primaryFailure.adoptingLocalCascade(
            text: "Recovered text", rotationDegrees: 90,
            reader: PageReaderRecord(kind: nil, confidence: nil, reason: .localCascade, provider: "Local", model: "Specialist")
        )
        check("S-507 local recovery clears failure and keeps agreed and disputed rotation",
              recovered.text == "Recovered text" && recovered.rotationDegrees == 90 && recovered.rotationUnsure == true
              && recovered.errorCode == nil && recovered.errorMessage == nil
              && recovered.readingCodes == nil && recovered.secondReader == nil)
        check("S-507 local recovery leaves page kind unknown", recovered.pageReader?.kind == nil)

        let visionSnapshot = await VisionClient.pageKindSnapshot(imageURL: image)
        check("S-508 latest snapshot returns the production Vision cache value",
              visionSnapshot != nil && PageVisionCache.shared.latestSnapshot(for: image) == visionSnapshot)

        let cache = ScriptPrePassCache()
        let evidence = ScriptPrePassEvidence.fromGeometryControl(
            text: "An archive photograph", verticalGeometryWarning: false
        )
        let cacheRoot = root.appendingPathComponent("script-cache")
        do {
            try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
            let files = (0...512).map { cacheRoot.appendingPathComponent("fixture-\($0)") }
            for file in files {
                try Data([1]).write(to: file)
                if let identity = PageVisionCache.FileIdentity(file) { cache.record(evidence, for: identity) }
            }
            check("S-508 script evidence evicts one oldest page at capacity",
                  cache.evidence(for: files[0]) == nil && cache.evidence(for: files[1]) == evidence
                  && cache.evidence(for: files[512]) == evidence)
            try Data([1, 2]).write(to: files[1])
            check("S-508 rewritten file does not reuse old script evidence", cache.evidence(for: files[1]) == nil)
        } catch {
            check("S-508 script evidence cache fixture writes", false)
        }
        let vision = LLMModel.appleVisionModels[0]
        let cloud = GatewayConfig(baseURL: "https://example.invalid/v1", modelID: "remote", displayName: "Test",
                                  inputCostPer1M: nil, outputCostPer1M: nil)
        check("S-507 cascade allows offline Vision and excludes a remote gateway",
              LocalSelectiveCascadeRunner.offlineModelID(provider: .appleVision, model: vision, gateway: nil,
                                                         localAgent: nil, visionTextLLM: nil) == vision.id
              && LocalSelectiveCascadeRunner.offlineModelID(provider: .appleVision, model: vision, gateway: cloud,
                                                            localAgent: nil, visionTextLLM: nil) == nil)

        check("S-507 cloud image correction excludes the hybrid run from local cascade",
              LocalSelectiveCascadeRunner.offlineModelID(provider: .appleVision, model: vision, gateway: nil,
                                                         localAgent: nil, visionTextLLM: nil, postCorrectionEnabled: true) == nil)

        let recoveredPDF = root.appendingPathComponent("local-cascade.pdf")
        let wroteRecovered = await PDFGenerator.runWorker {
            (try? PDFGenerator().generateOutput(
                imageURL: image, result: recovered, model: vision, outputURL: recoveredPDF,
                originalFileName: "scratch.jpg", linkPrintedNotes: false
            )) != nil
        }
        let recoveredHeader = PDFHeaderParser.extract(recoveredPDF)?.textPages.first?.header
        check("S-507 the scratch PDF credits the local specialist and leaves unknown kind unset",
              wroteRecovered && recoveredHeader?.provenance?.model == "Specialist" && recoveredHeader?.kind == nil)
        let processor = OCRProcessor()
        let photo = OCRJob(sourceURL: image)
        var measured = OCRResult(text: "Vision reading", classification: nil, errorMessage: nil, errorCode: nil)
        measured.visionLineConfidence = 0.95
        let retained = await processor.rereadVisionPhoto(measured, imageURL: image, index: 0, jobID: photo.id)
        check("S-507 passing through photo retry retains confidence for cascade selection", retained.visionLineConfidence == 0.95)

        let script = Script()
        check("the HTTP seam is dormant before the contract installs it", !NetworkSession.testTransportIsActive)
        NetworkSession.testTransport = { request in
            let (status, body) = try await script.answer(request)
            if await script.hangs(request) { try await Task.sleep(for: .seconds(30)) }
            let response = HTTPURLResponse(url: request.url ?? URL(string: "https://x.invalid")!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(body.utf8), response)
        }
        // Keys for every provider but Mistral, so "no key" can be checked against it.
        OCRCascade.keyOverride = { $0 == .mistral ? nil : "test-\($0.rawValue)" }
        OCRRefusalFallback.routesOverride = { [] }
        defer {
            NetworkSession.testTransport = nil; OCRCascade.keyOverride = nil
            OCRCascade.visionWordsOverride = nil; OCRRefusalFallback.routesOverride = nil
            OCRCascade.escalationReadOverride = nil
        }

        // The cheap first reader: Qwen3.6 27B on OpenRouter. The escalation route: Claude.
        guard let qwen = OpenRouterRoute.forModel("qwen/qwen3.6-27b")?.model,
              let gpt = LLMModel.openaiModels.first(where: { $0.id == "gpt-5.4-mini" }) else {
            return ["FAIL: catalog models missing"]
        }
        let claude = LLMModel.anthropicModels[0]
        let flash = LLMModel.geminiModels[0]
        let toClaude = OCRCascade(routeID: OCRCascade.routeID(for: claude))
        func ocr(_ provider: LLMProvider = .openrouter, _ model: LLMModel? = nil, cascade: OCRCascade,
                 gateway: GatewayConfig? = nil) async -> OCRResult {
            await OCRProcessor.performOCRCall(
                imageURL: image, provider: provider, model: model ?? qwen, thinkingLevel: nil, apiKey: "test-first",
                previousText: nil, previousImageURL: nil, gatewayConfig: gateway, rotationMode: .off,
                standardImageMB: 4, cascade: cascade)
        }

        let qwenText = #"{"choices":[{"finish_reason":"stop","message":{"content":"[document_start]\nQWEN-TEXT one two three"}}]}"#
        let qwenCut = #"{"choices":[{"finish_reason":"length","message":{"content":"[document_start]\nloop loop loop"}}]}"#
        let claudeText = #"{"content":[{"type":"text","text":"[document_start]\nCLAUDE-TEXT"}],"stop_reason":"end_turn"}"#
        let gptText = #"{"choices":[{"finish_reason":"stop","message":{"content":"[document_start]\nGPT-TEXT"}}]}"#
        let geminiText = #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"[document_start]\nGEMINI-TEXT"}]}}]}"#
        let recitation = #"{"candidates":[{"finishReason":"RECITATION"}]}"#
        let badKey = #"{"error":{"message":"bad key"}}"#
        // W46.newspaper-27b-loop-reread: the pinned Qwen3.6 27B route re-reads its own cut-off reply once, with
        // repetition penalties, inside the first reader, before any cascade sees the page. So a cut-off Qwen page is
        // two Qwen requests and nothing else (W52.proc-cascade-contract-cutoff-calls).
        func onlyQwenReread(_ calls: [String], _ r: OCRResult) -> Bool {
            calls.count == 2 && calls.allSatisfy { $0.contains("openrouter") } && r.providerRequestCount == 2
        }

        // 1. Off by default: a cut-off reply fails the page and spends nothing more.
        check("the cascade is off by default, and a routeID naming no built-in model is off too",
              !OCRCascade.off.isOn && !OCRCascade(routeID: "Anthropic|no-such-model").isOn && toClaude.isOn)
        await script.set(["openrouter": (200, qwenCut), "anthropic": (200, claudeText)])
        var r = await ocr(cascade: .off)
        var calls = await script.calls()
        check("cascade off: a reply cut off at the token limit fails as `length`, after only Qwen's own re-read",
              r.text == nil && r.errorCode == OCRFailureCode.cutOff && onlyQwenReread(calls, r))

        // 2. On: the cut-off page goes to Claude, and the page records it.
        r = await ocr(cascade: toClaude)
        calls = await script.calls()
        check("a cut-off reply is escalated: Claude's text is kept", r.text?.contains("CLAUDE-TEXT") == true
              && calls.first?.contains("openrouter") == true && calls.contains { $0.contains("anthropic") })
        check("the page records the reader, why, and the first reader",
              r.secondReader?.provider == "Anthropic" && r.secondReader?.model == claude.displayName
              && r.secondReader?.trigger == .failure && r.secondReader?.firstCode == "length"
              && r.secondReader?.firstReader == "OpenRouter · \(qwen.displayName)")
        let claudePage = CostEstimator.secondReaderPageCost(model: claude, imageScale: 1)
        check("the escalated page carries the route's estimated cost, which the pre-run line shows",
              claudePage > 0 && r.secondReader?.estimatedCost.map { abs($0 - claudePage) < 1e-12 } == true
              && toClaude.pageCost(imageScale: 1).map { abs($0 - claudePage) < 1e-12 } == true)
        check("an escalated page is a success, no error left on it", r.errorMessage == nil && r.errorCode == nil)
        check("the summary names the escalation", r.secondReader?.summary.contains("failed (length)") == true)
        if let data = try? JSONEncoder().encode(r), let back = try? JSONDecoder().decode(OCRResult.self, from: data) {
            check("the record round-trips through the run record's Codable", back.secondReader == r.secondReader)
        } else {
            check("the record round-trips through the run record's Codable", false)
        }
        let pdfURL = root.appendingPathComponent("page.pdf")
        _ = try? PDFGenerator().generate(imageURL: image, result: r, model: qwen, outputURL: pdfURL)
        let header = PDFHeaderParser.extract(pdfURL)?.processingHeader ?? ""
        check("the PDF header credits the escalation route, not the first reader",
              header.contains("Anthropic \u{00B7} \(claude.displayName)") && !header.contains(qwen.displayName))

        // 3. Which failures escalate.
        await script.set(["openrouter": (200, "not json"), "anthropic": (200, claudeText)])
        r = await ocr(cascade: toClaude)
        check("an unparsable reply is escalated", r.text?.contains("CLAUDE-TEXT") == true
              && r.secondReader?.firstCode == OCRFailureCode.unparsable)
        await script.set(["openrouter": (500, #"{"error":{"message":"internal"}}"#), "anthropic": (200, claudeText)])
        r = await ocr(cascade: toClaude)
        check("a server error (500) is escalated", r.text?.contains("CLAUDE-TEXT") == true)
        for (status, label) in [(401, "a key error (401)"), (403, "a forbidden key (403)"), (429, "a rate limit (429)"),
                                (503, "an overload (503)"), (504, "a gateway timeout (504)")] {
            await script.set(["openrouter": (status, badKey), "anthropic": (200, claudeText)])
            r = await ocr(cascade: toClaude)
            calls = await script.calls()
            check("\(label) is never escalated", r.text == nil && r.errorCode == "\(status)"
                  && !calls.contains { $0.contains("anthropic") })
        }
        check("a transport failure (no code) is never escalated", !OCRCascade.isEscalatable(
            OCRResult(text: nil, classification: nil, errorMessage: "offline", errorCode: nil), provider: .openrouter))
        check("a non-Gemini provider's other text codes are not escalated (Anthropic's key error)",
              !OCRCascade.isEscalatable(OCRResult(text: nil, classification: nil, errorMessage: "x",
                                                  errorCode: "authentication_error"), provider: .anthropic)
              && OCRCascade.isEscalatable(OCRResult(text: nil, classification: nil, errorMessage: "x",
                                                    errorCode: "api_error"), provider: .anthropic))
        await script.set(["openrouter": (200, qwenText), "anthropic": (200, claudeText)])
        r = await ocr(cascade: toClaude)
        calls = await script.calls()
        check("a success is kept and the escalation route is never called",
              r.text?.contains("QWEN-TEXT") == true && r.secondReader == nil && calls.count == 1)

        // W40.fix-processor-non-reading-reply — chatter with no classification line (Qwen3.8 Flash on 3 of 113 photos,
        // W40.d1) is not a reading: the page fails, and with a cascade it goes to the second reader. A fresh cascade, so
        // `toClaude`'s breaker count is untouched.
        let chatter = #"{"choices":[{"finish_reason":"stop","message":{"content":"The user wants me to identify the object in the image."}}]}"#
        await script.set(["openrouter": (200, chatter), "anthropic": (200, claudeText)])
        r = await ocr(cascade: .off)
        calls = await script.calls()
        check("cascade off: a reply with no classification line fails as unparsable, not page text",
              r.text == nil && r.errorCode == OCRFailureCode.unparsable && r.errorMessage != nil && calls.count == 1)
        r = await ocr(cascade: OCRCascade(routeID: OCRCascade.routeID(for: claude)))
        check("a reply with no classification line reaches the second reader: Claude's text is kept",
              r.text?.contains("CLAUDE-TEXT") == true && r.secondReader?.firstCode == OCRFailureCode.unparsable)
        await script.set(["openai": (200, chatter)])
        r = await ocr(.openai, gpt, cascade: .off)
        check("OpenAI's own route fails a reply with no classification line too",
              r.text == nil && r.errorCode == OCRFailureCode.unparsable)
        let tagless = GatewayConfig(baseURL: "https://tagless-gateway.invalid/v1", modelID: "gw", displayName: "GW",
                                    inputCostPer1M: 1, outputCostPer1M: 1)
        await script.set(["tagless-gateway": (200, #"{"choices":[{"finish_reason":"stop","message":{"content":"PLAIN-TEXT"}}]}"#)])
        r = await ocr(.openai, gpt, cascade: .off, gateway: tagless)
        check("a user's gateway keeps a reply with no classification line as the page's text (an OCR-only model)",
              r.text == "PLAIN-TEXT" && r.errorCode == nil)

        let timeoutMessage = "Zeitüberschreitung bei der Anforderung."
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                              userInfo: [NSLocalizedDescriptionKey: timeoutMessage])
        await script.set([:], transportError: timeout)
        for (name, gateway) in [("direct", nil), ("gateway", tagless)] {
            r = await ocr(.openai, gpt, cascade: .off, gateway: gateway)
            check("a localized \(name) timeout keeps the system message", r.errorMessage == timeoutMessage)
            check("a localized \(name) timeout has code timeout and is retryable",
                  r.text == nil && r.errorCode == "timeout" && OCRProcessor.isTimeoutError(r)
                  && OCRRetryBackend.isTransient(r))
            check("Live Capture still handles a localized \(name) timeout as a failed request",
                  LiveCaptureProcessor.ocrFailed(r))
        }
        await script.set([:], transportError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        r = await ocr(.openai, gpt, cascade: .off, gateway: tagless)
        check("transport cancellation does not become a timeout", r.errorCode == nil && !OCRProcessor.isTimeoutError(r))

        // W40.fix-processor-failed-ocr-wrapped — an exhausted cascade carries both readings' codes, so Live Capture
        // fails a page neither read (a 500, then a 402 or no key) and files one the first reader judged (`length`).
        // Fresh cascades, so `toClaude`'s breaker count is untouched for the checks below.
        let wrapCascade = OCRCascade(routeID: OCRCascade.routeID(for: claude))
        await script.set(["openrouter": (500, #"{"error":{"message":"internal"}}"#), "anthropic": (402, badKey)])
        r = await ocr(cascade: wrapCascade)
        check("a 500 whose escalation answers 402 is CascadeExhausted with both codes, and Live Capture fails it",
              r.errorCode == OCRCascade.exhaustedCode && r.readingCodes?.first == "500"
              && r.readingCodes?.count == 2 && LiveCaptureProcessor.ocrFailed(r))
        await script.set(["openrouter": (500, #"{"error":{"message":"internal"}}"#)])
        r = await ocr(cascade: OCRCascade(routeID: OCRCascade.routeID(for: LLMModel.mistralModels[0])))
        check("a 500 whose escalation route has no key carries [500, \"\"], and Live Capture fails it",
              r.errorCode == OCRCascade.exhaustedCode && r.readingCodes == ["500", ""] && LiveCaptureProcessor.ocrFailed(r))
        await script.set(["openrouter": (200, qwenCut), "anthropic": (402, badKey)])
        r = await ocr(cascade: wrapCascade)
        check("a cut-off reply whose escalation answers 402 still files image-only (the first reader's verdict)",
              r.errorCode == OCRCascade.exhaustedCode && r.readingCodes?.first == OCRFailureCode.cutOff
              && !LiveCaptureProcessor.ocrFailed(r))

        // 4. Never a silent failure.
        await script.set(["openrouter": (200, qwenCut), "anthropic": (401, badKey)])
        r = await ocr(cascade: toClaude)
        check("the escalation route failing too fails the page, naming both reasons",
              r.text == nil && r.errorCode == OCRCascade.exhaustedCode
              && r.errorMessage?.contains("cut off") == true && r.errorMessage?.contains("bad key") == true)
        check("an exhausted cascade is never auto-retried, even when its reason says \"timed out\"",
              !OCRProcessor.isTimeoutError(OCRResult(text: nil, classification: nil, errorMessage: "x: timed out",
                                                     errorCode: OCRCascade.exhaustedCode))
              && !OCRCascade.isEscalatable(OCRResult(text: nil, classification: nil, errorMessage: "x",
                                                     errorCode: OCRCascade.exhaustedCode), provider: .gemini))
        let toMistral = OCRCascade(routeID: OCRCascade.routeID(for: LLMModel.mistralModels[0]))
        await script.set(["openrouter": (200, qwenCut)])
        r = await ocr(cascade: toMistral)
        calls = await script.calls()
        check("an escalation route with no key fails the page and says so, calling nothing past Qwen's re-read",
              r.errorCode == OCRCascade.exhaustedCode && r.errorMessage?.contains("no API key") == true
              && calls.count == 2 && calls.allSatisfy { $0.contains("openrouter") })

        // 5. Where it never applies.
        let toQwen = OCRCascade(routeID: OCRCascade.routeID(for: qwen))
        await script.set(["openrouter": (200, qwenCut)])
        r = await ocr(cascade: toQwen)
        calls = await script.calls()
        check("escalating to the run's own model does nothing past Qwen's re-read",
              r.errorCode == OCRFailureCode.cutOff && onlyQwenReread(calls, r) && !toQwen.applies(to: .openrouter, model: qwen))
        let gateway = GatewayConfig(baseURL: "https://cascade-gateway.invalid/v1", modelID: "gw", displayName: "GW",
                                    inputCostPer1M: 1, outputCostPer1M: 1)
        await script.set(["cascade-gateway": (200, qwenCut), "anthropic": (200, claudeText)])
        r = await ocr(.openai, gpt, cascade: toClaude, gateway: gateway)
        calls = await script.calls()
        check("the gateway is the user's single route: its cut-off page fails as `length` and is not escalated",
              r.errorCode == OCRFailureCode.cutOff && !calls.contains { $0.contains("anthropic") })
        check("Apple Vision is never a first reader the cascade escalates",
              !toClaude.applies(to: .appleVision, model: LLMModel.appleVisionModels[0]))
        await script.set(["openrouter": (200, qwenCut), "anthropic": (200, claudeText)])
        let diagnosticSettings = SettingsLayerStore(directory: root.appendingPathComponent("cascade-diagnostic"))
        check("diagnostic fixture permits cloud OCR", diagnosticSettings.setGeneral(
            .staysOnMac, .bool(false), source: .setByUser(Date())))
        r = await OCRProcessor.performResolutionTestCall(
            imageURL: image, provider: .openrouter, model: qwen, thinkingLevel: nil, apiKey: "k", imageScale: 1,
            rotationMode: .off, standardImageMB: 4, settingsLayers: diagnosticSettings)
        calls = await script.calls()
        check("the Tools resolution test measures the chosen model: no escalation",
              r.errorCode == OCRFailureCode.cutOff && !calls.contains { $0.contains("anthropic") })

        // 6. Gemini first: the cascade's route comes first, then the refusal readers, never the same one twice.
        let toGPT = OCRCascade(routeID: OCRCascade.routeID(for: gpt))
        await script.set(["generativelanguage": (200, recitation), "openai": (200, gptText), "anthropic": (200, claudeText)])
        ReadQualityDisagreement.visionOverride = { _, _ in .nothing }
        r = await ocr(.gemini, flash, cascade: toGPT)
        ReadQualityDisagreement.visionOverride = nil
        check("the cascade's measured reader owns the read-poorly flag", r.readPoorly?.reader == "GPT-5.4 mini")
        check("a Gemini refusal goes to the cascade's route first, recorded as a refusal",
              r.text?.contains("GPT-TEXT") == true && r.secondReader?.trigger == .refusal
              && r.secondReader?.firstCode == "Recitation")
        let claudeRoute = OCRRefusalFallback.Route(provider: .anthropic, model: claude, apiKey: "a", localAgent: nil)
        let gptRoute = OCRRefusalFallback.Route(provider: .openai, model: gpt, apiKey: "o", localAgent: nil)
        OCRRefusalFallback.routesOverride = { [gptRoute, claudeRoute] }
        await script.set(["generativelanguage": (200, recitation), "openai": (401, badKey), "anthropic": (200, claudeText)])
        r = await ocr(.gemini, flash, cascade: toGPT)
        calls = await script.calls()
        check("when the cascade's route fails a refused page, the refusal readers read it, skipping that route",
              r.text?.contains("CLAUDE-TEXT") == true && calls.filter { $0.contains("openai") }.count == 1)
        OCRRefusalFallback.routesOverride = { [] }
        // A cheap reader escalating to Gemini (the bench's Qwen3.8 Flash → Gemini 3.8 Flash shape).
        let toFlash = OCRCascade(routeID: OCRCascade.routeID(for: flash))
        await script.set(["openrouter": (200, qwenCut), "generativelanguage": (200, geminiText)])
        r = await ocr(cascade: toFlash)
        check("Gemini can be the escalation route", r.text?.contains("GEMINI-TEXT") == true
              && r.secondReader?.provider == "Gemini")

        // 7. The opt-in disagreement check, against Apple Vision's word count.
        check("word counts: one more than half again the other disagrees",
              OCRCascade.disagrees(words: 10, visionWords: 100) && OCRCascade.disagrees(words: 100, visionWords: 10)
              && !OCRCascade.disagrees(words: 100, visionWords: 120) && !OCRCascade.disagrees(words: 0, visionWords: 0)
              && OCRCascade.wordCount("a  b\nc\td") == 4)
        let withCheck = OCRCascade(routeID: OCRCascade.routeID(for: claude), onDisagreement: true)
        OCRCascade.visionWordsOverride = { _ in 100 }
        await script.set(["openrouter": (200, qwenText), "anthropic": (200, claudeText)])
        r = await ocr(cascade: toClaude)
        calls = await script.calls()
        check("the disagreement check is off unless chosen", r.text?.contains("QWEN-TEXT") == true && calls.count == 1)
        r = await ocr(cascade: withCheck)
        check("on: a reading with far fewer words than Vision's is escalated, recorded as a disagreement",
              r.text?.contains("CLAUDE-TEXT") == true && r.secondReader?.trigger == .disagreement
              && r.secondReader?.firstCode == "4 words, Vision 100")
        OCRCascade.visionWordsOverride = { _ in 6 }
        await script.set(["openrouter": (200, qwenText), "anthropic": (200, claudeText)])
        r = await ocr(cascade: withCheck)
        calls = await script.calls()
        check("on: an agreeing reading is kept, with no second call", r.text?.contains("QWEN-TEXT") == true
              && calls.count == 1)
        OCRCascade.visionWordsOverride = { _ in 100 }
        await script.set(["openrouter": (200, qwenText), "anthropic": (401, badKey)])
        r = await ocr(cascade: withCheck)
        check("a disagreement whose escalation fails keeps the first reading", r.text?.contains("QWEN-TEXT") == true
              && r.errorCode == nil && r.secondReader == nil)
        // S-247 (W49.proc-s247-verify): a newspaper page read in regions keeps its own layout record, Vision check
        // and all, when the escalation's regions fail and it falls back to a whole-page reply with no text. Only the
        // escalation's requests, cost and spend IDs are added to it.
        let regionText = "REGION ONE\n\nREGION TWO"
        let firstSpend = UUID(), escalationSpend = UUID()
        let regionRecord = NewspaperLayoutRecord(
            regions: 3, requests: 4, coverage: 0.9, filled: true, fallback: nil, estimatedExtraCost: 0.01,
            spendIDs: [firstSpend], visionCheck: .init(visionText: "REGION ONE REGION TWO", readerText: regionText))
        let regionFirst = OCRResult(text: regionText, classification: nil, errorMessage: nil, errorCode: nil,
                                    newspaperLayout: regionRecord)
        OCRCascade.escalationReadOverride = { _ in
            OCRResult(text: nil, classification: nil, errorMessage: "no text", errorCode: nil, newspaperLayout:
                NewspaperLayoutRecord(regions: 0, requests: 3, coverage: nil, filled: false,
                                      fallback: "a region could not be read", estimatedExtraCost: 0.02,
                                      spendIDs: [escalationSpend]))
        }
        r = await OCRCascade.resolve(regionFirst, cascade: withCheck, provider: .openrouter, model: qwen,
                                     refusalFallback: true, imageURL: image, previousText: nil, previousImageURL: nil,
                                     customPrompt: nil, imageScale: 1, visionSettings: .default)
        OCRCascade.escalationReadOverride = nil
        let kept = r.newspaperLayout
        check("a disagreement whose escalation read whole with no text keeps the first reader's region record",
              r.text == regionText && r.secondReader == nil && kept?.regions == 3 && kept?.fallback == nil
              && kept?.coverage == 0.9 && kept?.filled == true && kept?.visionCheck == regionRecord.visionCheck
              && kept?.visionCheck?.compared(regionText) == true)
        check("it adds the escalation's requests, cost and spend IDs to that record",
              kept?.requests == 7 && abs((kept?.estimatedExtraCost ?? 0) - 0.03) < 1e-9
              && Set(kept?.spendIDs ?? []) == [firstSpend, escalationSpend])
        OCRCascade.visionWordsOverride = nil

        // 8. A Stop: nothing more is bought.
        await script.set(["openrouter": (200, qwenCut), "anthropic": (200, claudeText)])
        let stopped = Task {
            await OCRCascade.resolve(OCRResult.cutOff, cascade: toClaude, provider: .openrouter, model: qwen,
                                     refusalFallback: true, imageURL: image, previousText: nil, previousImageURL: nil,
                                     customPrompt: nil, imageScale: 1, visionSettings: .default)
        }
        stopped.cancel()
        r = await stopped.value
        calls = await script.calls()
        check("a Stop before the escalation spends nothing and hands back the first reading's failure",
              r.text == nil && r.errorCode == OCRFailureCode.cutOff && calls.isEmpty)
        // W40.fix-processor-cascade-edges — a Stop DURING the escalation read: the page goes back to its first
        // failure (here a 500, which Live Capture fails for Retry), never `CascadeExhausted`.
        let firstFailure = OCRResult(text: nil, classification: nil, errorMessage: "internal", errorCode: "500")
        await script.set(["anthropic": (200, claudeText)], hanging: "anthropic")
        let midRead = Task {
            await OCRCascade.resolve(firstFailure, cascade: OCRCascade(routeID: OCRCascade.routeID(for: claude)),
                                     provider: .openrouter, model: qwen, refusalFallback: true, imageURL: image,
                                     previousText: nil, previousImageURL: nil, customPrompt: nil, imageScale: 1,
                                     visionSettings: .default)
        }
        for _ in 0..<200 where await script.calls().isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        let reached = await !script.calls().isEmpty
        midRead.cancel()
        r = await midRead.value
        check("a Stop during the escalation read returns the page to its first failure, not CascadeExhausted",
              reached && r.text == nil && r.errorCode == "500" && r.errorMessage == "internal"
              && r.secondReader == nil && LiveCaptureProcessor.ocrFailed(r))
        // A Gemini refusal stopped mid-escalation keeps its refusal and does not go on to the refusal readers.
        OCRRefusalFallback.routesOverride = { [claudeRoute] }
        await script.set(["openai": (200, gptText), "anthropic": (200, claudeText)], hanging: "openai")
        let refusedMidRead = Task {
            await OCRCascade.resolve(
                OCRResult(text: nil, classification: nil, errorMessage: "recited", errorCode: "Recitation"),
                cascade: OCRCascade(routeID: OCRCascade.routeID(for: gpt)), provider: .gemini, model: flash,
                refusalFallback: true, imageURL: image, previousText: nil, previousImageURL: nil, customPrompt: nil,
                imageScale: 1, visionSettings: .default)
        }
        for _ in 0..<200 where await script.calls().isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        refusedMidRead.cancel()
        r = await refusedMidRead.value
        calls = await script.calls()
        check("a refused page stopped mid-escalation keeps its refusal and buys no refusal reader",
              r.errorCode == "Recitation" && calls.count == 1 && !calls.contains { $0.contains("anthropic") })
        OCRRefusalFallback.routesOverride = { [] }

        // W40.fix-processor-cascade-edges — one cost scale: the recorded cost is priced at the size-target slider
        // fraction (the pre-run line's), not the per-file dimension scale the image is sent at.
        await script.set(["anthropic": (200, claudeText)])
        let priced = await OCRCascade.resolve(
            OCRResult.cutOff, cascade: OCRCascade(routeID: OCRCascade.routeID(for: claude)), provider: .openrouter,
            model: qwen, refusalFallback: true, imageURL: image, previousText: nil, previousImageURL: nil,
            customPrompt: nil, imageScale: 0.7, costScale: 0.5, visionSettings: .default)
        let halfPage = CostEstimator.secondReaderPageCost(model: claude, imageScale: 0.5)
        check("the escalated page's recorded cost uses the slider fraction, as the pre-run line does",
              priced.secondReader?.estimatedCost.map { abs($0 - halfPage) < 1e-12 } == true
              && toClaude.pageCost(imageScale: 0.5).map { abs($0 - halfPage) < 1e-12 } == true
              && abs(halfPage - CostEstimator.secondReaderPageCost(model: claude, imageScale: 0.7)) > 1e-12)
        OCRRefusalFallback.routesOverride = { [claudeRoute] }
        let pricedRefusal = await OCRRefusalFallback.readRefusedPage(
            OCRResult(text: nil, classification: nil, errorMessage: "recited", errorCode: "Recitation"),
            imageURL: image, previousText: nil, previousImageURL: nil, customPrompt: nil, imageScale: 0.7,
            costScale: 0.5)
        check("a refusal reader's recorded cost uses the same scale",
              pricedRefusal.secondReader?.estimatedCost.map { abs($0 - halfPage) < 1e-12 } == true)
        OCRRefusalFallback.routesOverride = { [] }
        // Through the real synchronous call: the slider fraction it was given is what the page is priced at.
        await script.set(["openrouter": (200, qwenCut), "anthropic": (200, claudeText)])
        let syncPriced = await OCRProcessor.performOCRCall(
            imageURL: image, provider: .openrouter, model: qwen, thinkingLevel: nil, apiKey: "test-first",
            previousText: nil, previousImageURL: nil, imageScale: 0.5, rotationMode: .off, standardImageMB: 4,
            cascade: OCRCascade(routeID: OCRCascade.routeID(for: claude)))
        check("the synchronous path records the escalation at the slider fraction it was given",
              syncPriced.secondReader?.estimatedCost.map { abs($0 - halfPage) < 1e-12 } == true
              && abs(halfPage - CostEstimator.secondReaderPageCost(model: claude, imageScale: 1)) > 1e-12)

        // 9. Every client names a cut-off and an unparsable reply the same way.
        await script.set(["generativelanguage": (200, #"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"[document_start]\nloop loop"}]}}]}"#)])
        r = await ocr(.gemini, flash, cascade: .off)
        // Gemini's cut-off is one of its no-text answers, so with no cascade it goes on to the refusal readers (none
        // here), as an empty MAX_TOKENS finish already did.
        check("Gemini: MAX_TOKENS with text is a cut-off, not a transcription (on to the refusal readers)",
              r.text == nil && r.errorCode == OCRRefusalFallback.exhaustedCode
              && r.errorMessage?.contains("cut off at the token limit") == true)
        await script.set(["anthropic": (200, #"{"content":[{"type":"text","text":"[document_start]\nloop"}],"stop_reason":"max_tokens"}"#)])
        r = await ocr(.anthropic, claude, cascade: .off)
        check("Anthropic: stop_reason max_tokens is a cut-off", r.text == nil && r.errorCode == "length")
        await script.set(["openai": (200, #"{"choices":[{"finish_reason":"length","message":{"content":"loop"}}]}"#)])
        r = await ocr(.openai, gpt, cascade: .off)
        check("OpenAI: finish_reason length is a cut-off", r.text == nil && r.errorCode == "length")
        await script.set(["openai": (200, #"{"choices":[{"finish_reason":"length","message":{"content":null}}]}"#)])
        r = await ocr(.openai, gpt, cascade: .off)
        check("OpenAI: a reply cut off before any content is a cut-off, not unparsable", r.text == nil && r.errorCode == "length")
        await script.set(["anthropic": (200, "{}"), "openai": (200, "{}")])
        let anthropicMalformed = await ocr(.anthropic, claude, cascade: .off)
        let openAIMalformed = await ocr(.openai, gpt, cascade: .off)
        check("Anthropic and OpenAI: a reply with no answer is unparsable",
              anthropicMalformed.errorCode == OCRFailureCode.unparsable && openAIMalformed.errorCode == OCRFailureCode.unparsable)
        let batchCut = GeminiBatchClient.parseSingleResponse(
            ["candidates": [["finishReason": "MAX_TOKENS", "content": ["parts": [["text": "loop"]]]]]])
        let batchNone = GeminiBatchClient.parseSingleResponse(["candidates": [[String: Any]]()])
        check("Gemini batch: MAX_TOKENS with text is a cut-off; no candidates is unparsable",
              batchCut.errorCode == "length" && batchCut.text == nil && batchNone.errorCode == OCRFailureCode.unparsable)
        let anthropicBatch = AnthropicBatchClient.parseResultsJSONL(#"""
        {"custom_id":"file-0","result":{"type":"succeeded","message":{"content":[{"type":"text","text":"loop"}],"stop_reason":"max_tokens"}}}
        {"custom_id":"file-1","result":{"type":"succeeded","message":{"content":[{"type":"text","text":"[document_start]\nOK"}],"stop_reason":"end_turn"}}}
        """#)
        check("Anthropic batch: a max_tokens page is a cut-off, its neighbour is kept",
              anthropicBatch["file-0"]?.errorCode == "length" && anthropicBatch["file-1"]?.text == "OK")
        // W40.fix-processor-cascade-edges — an errored Anthropic batch item carries its error type as its code, so
        // the cascade escalates a batch `api_error` (as a Gemini batch 500) and never a key or request error.
        let anthropicErrors = AnthropicBatchClient.parseResultsJSONL(#"""
        {"custom_id":"file-0","result":{"type":"errored","error":{"type":"error","error":{"type":"api_error","message":"Internal server error"}}}}
        {"custom_id":"file-1","result":{"type":"errored","error":{"type":"api_error","message":"flat"}}}
        {"custom_id":"file-2","result":{"type":"errored","error":{"type":"error","error":{"type":"invalid_request_error","message":"image exceeds 5 MB"}}}}
        {"custom_id":"file-3","result":{"type":"errored","error":{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}}}
        {"custom_id":"file-4","result":{"type":"errored","error":{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low"}}}}
        {"custom_id":"file-5","result":{"type":"expired"}}
        {"custom_id":"file-6","result":{"type":"errored","error":{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}}}
        {"custom_id":"file-7","result":{"type":"errored","error":{"type":"error","error":{"type":"billing_error","message":"billing"}}}}
        """#)
        let code = { (key: String) in anthropicErrors[key]?.errorCode }
        check("Anthropic batch: an errored item's code is its error type, nested or flat, with its message",
              code("file-0") == "api_error" && anthropicErrors["file-0"]?.errorMessage == "Internal server error"
              && code("file-1") == "api_error" && code("file-2") == "invalid_request_error"
              && anthropicErrors["file-2"]?.errorMessage == "image exceeds 5 MB" && code("file-3") == "authentication_error")
        check("Anthropic batch: a low credit balance is a 402, an expired item has no code",
              code("file-4") == "402" && code("file-7") == "402" && code("file-5") == nil && anthropicErrors["file-5"]?.text == nil)
        check("Anthropic batch: api_error escalates; request, key, billing, overload and expiry do not",
              anthropicErrors["file-0"].map { OCRCascade.isEscalatable($0, provider: .anthropic) } == true
              && ["file-2", "file-3", "file-4", "file-5", "file-6"].allSatisfy { key in
                  anthropicErrors[key].map { !OCRCascade.isEscalatable($0, provider: .anthropic) } == true })
        await script.set(["openrouter": (200, qwenText)])
        if let errored = anthropicErrors["file-0"] {
            r = await OCRCascade.resolve(
                errored, cascade: OCRCascade(routeID: OCRCascade.routeID(for: qwen)), provider: .anthropic,
                model: claude, refusalFallback: false, imageURL: image, previousText: nil, previousImageURL: nil,
                customPrompt: nil, imageScale: 1, visionSettings: .default)
            check("an Anthropic batch api_error is read again by the escalation route",
                  r.text?.contains("QWEN-TEXT") == true && r.secondReader?.firstCode == "api_error")
        } else {
            check("an Anthropic batch api_error is read again by the escalation route", false)
        }

        // 9b. W41.app-ocr-cascade review M2: with the cascade off, Gemini's reply that held no answer (now coded
        // `unparsable`) still buys no second read, as before it had a code.
        OCRRefusalFallback.routesOverride = { [claudeRoute] }
        await script.set(["generativelanguage": (200, #"{"candidates":[]}"#), "anthropic": (200, claudeText)])
        r = await ocr(.gemini, flash, cascade: .off)
        calls = await script.calls()
        check("cascade off: Gemini's unparsable reply fails plainly, no second reader called",
              r.errorCode == OCRFailureCode.unparsable && !calls.contains { $0.contains("anthropic") })
        // L1: the cascade's route was the only reader and it failed: the message says so.
        OCRRefusalFallback.routesOverride = { [gptRoute] }
        await script.set(["generativelanguage": (200, recitation), "openai": (401, badKey)])
        r = await ocr(.gemini, flash, cascade: toGPT)
        check("a refused page whose only reader was the cascade's route names that failure, not \"no second reader\"",
              r.errorCode == OCRRefusalFallback.exhaustedCode && r.errorMessage?.contains("bad key") == true
              && r.errorMessage?.contains("No second reader") == false)
        OCRRefusalFallback.routesOverride = { [] }
        // L2: Gemini's cut-off is a failure in the record, not a refusal.
        await script.set(["generativelanguage": (200, #"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"loop"}]}}]}"#),
                          "anthropic": (200, claudeText)])
        r = await ocr(.gemini, flash, cascade: toClaude)
        check("a Gemini cut-off escalated by the cascade is recorded as a failure", r.secondReader?.trigger == .failure
              && r.secondReader?.firstCode == "length")

        // 9c. Review M3: the breaker. A fresh run's cascade; every page fails the same way.
        let runCascade = OCRCascade(routeID: OCRCascade.routeID(for: claude))
        await script.set(["anthropic": (200, claudeText)])
        var escalatedPages = 0
        var last = OCRResult.cutOff
        for _ in 0..<(OCRCascade.Breaker.freeEscalations + 1) {
            last = await OCRCascade.resolve(OCRResult.cutOff, cascade: runCascade, provider: .openrouter, model: qwen,
                                            refusalFallback: true, imageURL: image, previousText: nil,
                                            previousImageURL: nil, customPrompt: nil, imageScale: 1,
                                            visionSettings: .default)
            if last.secondReader != nil { escalatedPages += 1 }
        }
        calls = await script.calls()
        check("the breaker lets the first 20 escalations go, then stops a run where every page fails",
              escalatedPages == OCRCascade.Breaker.freeEscalations && calls.count == OCRCascade.Breaker.freeEscalations
              && last.errorCode == OCRFailureCode.cutOff && last.errorMessage?.contains("Not escalated: 20") == true)
        let blockedRefusal = await OCRCascade.resolve(
            firstFailure, cascade: runCascade, provider: .gemini, model: flash, refusalFallback: true,
            imageURL: image, previousText: nil, previousImageURL: nil,
            customPrompt: nil, imageScale: 1, visionSettings: .default, refusalRoutes: [])
        check("a Gemini 500 blocked by the cascade breaker still holds even without a refusal fallback",
              blockedRefusal.readingCodes == ["500"] && blockedRefusal.noSecondReaderAvailable != true
              && LiveCaptureProcessor.ocrFailed(blockedRefusal))
        let copy = runCascade
        let more = await OCRCascade.resolve(OCRResult.cutOff, cascade: copy, provider: .openrouter, model: qwen,
                                            refusalFallback: true, imageURL: image, previousText: nil,
                                            previousImageURL: nil, customPrompt: nil, imageScale: 1,
                                            visionSettings: .default)
        check("a copy of the run's config shares its count, and the breaker is not part of equality or Codable",
              more.secondReader == nil && copy == OCRCascade(routeID: OCRCascade.routeID(for: claude))
              && (try? JSONEncoder().encode(copy)).flatMap { String(data: $0, encoding: .utf8) }?.contains("breaker") == false)
        let healthy = OCRCascade(routeID: OCRCascade.routeID(for: claude))
        for i in 0..<100 { healthy.breaker.notePage(URL(fileURLWithPath: "/scratch/page-\(i).jpg")) }
        let admits = (0..<26).map { _ in healthy.breaker.admit().allowed }
        check("a run whose pages mostly read fine keeps escalating up to a quarter of them",
              admits.prefix(25).allSatisfy { $0 } && admits[25] == false)

        // 10. The run snapshot.
        let suite = ThrowawayDefaults.name("APOCRCascade")
        if let d = UserDefaults(suiteName: suite) {
            check("Settings off reads as off", OCRCascade.fromDefaults(d) == .off)
            d.set(OCRCascade.routeID(for: claude), forKey: DefaultsKeys.ocrCascadeRoute)
            d.set(true, forKey: DefaultsKeys.ocrCascadeOnDisagreement)
            check("Settings read into the run's cascade", OCRCascade.fromDefaults(d) == withCheck)
            ThrowawayDefaults.discard(suite)
        }
        // Review M1: a resumed paid batch escalates to the route it was submitted with, never to today's Settings.
        let batchSuite = ThrowawayDefaults.name("APOCRCascade-batch")
        if let d = UserDefaults(suiteName: batchSuite) {
            d.set(OCRCascade.routeID(for: gpt), forKey: DefaultsKeys.ocrCascadeRoute)
            var pending = OCRProcessor.PendingBatch(
                batchId: "b", provider: .gemini, model: flash, thinkingLevel: nil, fileURLs: [],
                outputDirectory: URL(fileURLWithPath: "/tmp"), enableTagging: false, sendPreviousImage: false,
                submittedAt: Date())
            let legacy = OCRProcessor().makePendingBatchResumeConfig(pending, apiKey: "k", defaults: d)
            pending.cascade = withCheck
            let resumed = OCRProcessor().makePendingBatchResumeConfig(pending, apiKey: "k", defaults: d)
            let back = (try? JSONEncoder().encode(pending)).flatMap {
                try? JSONDecoder().decode(OCRProcessor.PendingBatch.self, from: $0) }
            check("a resumed batch keeps its submitted cascade; a journal without one escalates nothing",
                  resumed.cascade == withCheck && legacy.cascade == .off && back?.cascade == withCheck)
            ThrowawayDefaults.discard(batchSuite)
        }
        var runtime = OCRProcessor().makePendingRunSnapshot(imageScale: 1, gatewayConfig: nil)
        runtime.cascade = withCheck
        if let data = try? JSONEncoder().encode(runtime),
           let back = try? JSONDecoder().decode(OCRProcessor.PendingRunSnapshot.self, from: data) {
            check("a resumed run keeps the cascade it began with", back.cascade == withCheck)
        } else {
            check("a resumed run keeps the cascade it began with", false)
        }
        let partial = try? JSONDecoder().decode(OCRCascade.self, from: Data(#"{"routeID":"x|y"}"#.utf8))
        let empty = try? JSONDecoder().decode(OCRCascade.self, from: Data("{}".utf8))
        check("a cascade record missing a key decodes, with the missing parts off",
              partial == OCRCascade(routeID: "x|y") && empty == .off)
        let retried = OCRCascade(routeID: OCRCascade.routeID(for: claude))
        for _ in 0..<100 { retried.breaker.notePage(URL(fileURLWithPath: "/scratch/same-page.jpg")) }
        let retriedAdmits = (0..<21).map { _ in retried.breaker.admit().allowed }
        check("the breaker counts a page read again as one page, not one per attempt",
              retriedAdmits.prefix(20).allSatisfy { $0 } && retriedAdmits[20] == false)
        let readers = [SecondReader(provider: "Anthropic", model: "m", firstCode: "length", estimatedCost: 0.02,
                                    trigger: .failure, firstReader: "OpenRouter · q")]
        let snapshot = RunHistorySnapshot(
            startedAt: Date(), provider: .openrouter, gatewayConfig: nil, localAgent: nil, imageTokenProvider: nil,
            model: qwen, visionTextProvider: nil, visionTextModel: nil, batchMode: false, enableTagging: false,
            enableCollectionSegmentation: false, preOCRedInput: false, reOCRMultiPagePDF: false, mixedReOCR: false,
            sendPreviousImage: false, contextCharCount: 0, imageScale: 1, rotationMode: .off, fileCount: 2)
        let recorded = snapshot.makeRun(succeeded: 2, secondReaders: readers)
        check("the run's history counts escalated pages and adds their cost",
              recorded.secondReaderPages == 1 && abs(recorded.cost - (snapshot.estimatedCost + 0.02)) < 1e-12)

        results += await GeminiRequestContract.run(image: image, model: flash)
        results += await ToolsPrivacyContract.run(scratch: root, image: image)
        return results
    }

    private static func makeJPEG(at url: URL) -> URL? {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
                                      bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let data = bitmap?.representation(using: .jpeg, properties: [:]) else { return nil }
        try? data.write(to: url)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static func finish(_ results: [String]) {
        let passed = !results.contains { $0.hasPrefix("FAIL") }
        let report = (passed ? "ALL PASS\n" : "SOME FAILED\n") + results.joined(separator: "\n") + "\n"
        let output = ProcessInfo.processInfo.environment["OCRCASCADE_TEST_OUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("archiveprocessor-ocr-cascade.txt")
        try? Data(report.utf8).write(to: output, options: .atomic)
        NSLog("%@", report)
        exit(passed ? 0 : 1)
    }

    /// Exercises production Gemini requests with a synthetic page and a transport that never uses the network.
    /// Run with scripts/test-ocr-cascade.sh.
    @MainActor
    private enum GeminiRequestContract {
        nonisolated private static let key = "synthetic-gemini-credential"
        private static let batchName = "batches/synthetic"
        private static let resultName = "files/synthetic-result"
        nonisolated private static let resumeURL = "https://generativelanguage.googleapis.com/upload/session-fixture"

        private actor Transport {
            var requests: [URLRequest] = []
            var createStatus = 200
            var uploadStatus = 200
            var validation: (URLSession, URLRequest)?

            func validate(_ session: URLSession, _ request: URLRequest) -> (Data, URLResponse) {
                validation = (session, request)
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }

            func batchStatus(_ status: Int) { createStatus = status }
            func fileStatus(_ status: Int) { uploadStatus = status }

            func drain() -> [URLRequest] {
                defer { requests.removeAll() }
                return requests
            }

            func send(_ request: URLRequest) throws -> (Data, URLResponse) {
                requests.append(request)
                guard let url = request.url else { throw URLError(.badURL) }
                var status = 200
                var headers: [String: String] = [:]
                let body: String
                switch url.path {
                case let path where path.hasSuffix(":generateContent"):
                    body = #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"[document_start]\nSynthetic text"}]}}]}"#
                case let path where path.hasSuffix(":batchGenerateContent"):
                    status = createStatus
                    body = status == 200 ? #"{"name":"batches/synthetic"}"#
                        : #"{"error":{"message":"Provider error with \#(key)"}}"#
                case "/upload/v1beta/files":
                    headers["X-Goog-Upload-URL"] = resumeURL
                    body = "{}"
                case "/upload/session-fixture":
                    status = uploadStatus
                    body = #"{"file":{"name":"files/synthetic-input"}}"#
                case "/v1beta/batches/synthetic":
                    body = #"{"state":"BATCH_STATE_SUCCEEDED","dest":{"fileName":"files/synthetic-result"}}"#
                case "/download/v1beta/files/synthetic-result:download", "/v1beta/batches/synthetic:cancel":
                    body = ""
                default:
                    throw URLError(.unsupportedURL)
                }
                let reply = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                return (Data(body.utf8), reply)
            }
        }

        static func run(image: URL, model: LLMModel) async -> [String] {
            var results: [String] = []
            func check(_ name: String, _ passes: Bool) {
                results.append("\(passes ? "PASS" : "FAIL"): Gemini \(name)")
            }

            let previous = NetworkSession.testTransport
            let transport = Transport()
            NetworkSession.testTransport = { try await transport.send($0) }
            defer { NetworkSession.testTransport = previous }
            guard NetworkSession.testTransportIsActive else { return ["FAIL: Gemini transport is inactive"] }

            func authenticated(_ request: URLRequest) -> Bool {
                guard let url = request.url,
                      let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
                return components.host == "generativelanguage.googleapis.com"
                    && !url.absoluteString.contains(key)
                    && components.queryItems?.contains { $0.name == "key" } != true
                    && request.value(forHTTPHeaderField: "x-goog-api-key") == key
            }
            func checkRequest(_ name: String, pathSuffix: String, method: String, query: String? = nil) async {
                let calls = await transport.drain()
                check(name, calls.count == 1 && calls.allSatisfy {
                    authenticated($0) && $0.url?.path.hasSuffix(pathSuffix) == true
                        && $0.httpMethod == method && $0.url?.query == query
                })
            }

            let validation = await KeyValidator.validateGemini(key: " \(key)\n") { session, request in
                await transport.validate(session, request)
            }
            if let (session, request) = await transport.validation {
                check("key validation uses a header", authenticated(request) && request.url?.path == "/v1beta/models"
                      && request.httpMethod == "GET" && request.url?.query == nil)
                check("key validation has no cache or cookie storage", session.configuration.urlCache == nil
                      && session.configuration.httpCookieStorage == nil && !session.configuration.httpShouldSetCookies
                      && session.configuration.urlCredentialStorage == nil
                      && request.cachePolicy == .reloadIgnoringLocalCacheData)
                check("key validation declines redirects", session.delegate is NetworkSession.NoRedirects)
            } else {
                check("key validation dispatched the probe", false)
            }
            check("validation still maps HTTP 200 to works", validation == .works)

            do {
                _ = try await GeminiClient(apiKey: key, model: model, thinkingLevel: nil).ocr(imageURL: image)
                await checkRequest("image OCR", pathSuffix: ":generateContent", method: "POST")

                _ = try await LLMTextClient.complete(prompt: "Synthetic text", provider: .gemini, model: model,
                    thinkingLevel: nil, apiKey: key, gatewayConfig: nil, maxTokens: 32, timeout: 30)
                await checkRequest("text completion", pathSuffix: ":generateContent", method: "POST")

                _ = try await OCRProcessor.classifyCallGemini(
                    prompt: "Synthetic text", model: model, thinkingLevel: nil, apiKey: key)
                await checkRequest("classification", pathSuffix: ":generateContent", method: "POST")

                _ = await LLMRotationDetector.detectCorrection(imageURL: image, provider: .gemini, apiKey: key,
                    orderings: 1, gatewayConfig: nil, ocrModel: model)
                await checkRequest("rotation comparison", pathSuffix: ":generateContent", method: "POST")

                let batch = GeminiBatchClient(apiKey: key, model: model, thinkingLevel: nil)
                _ = try await batch.submitBatch(fileURLs: [image], sendPreviousImage: false, standardImageMB: 4)
                await checkRequest("batch creation", pathSuffix: ":batchGenerateContent", method: "POST")

                _ = try await batch.submitFileBatch(jsonlLines: ["{}"], imageScale: 1, sendPreviousImage: false)
                let upload = await transport.drain()
                check("batch file upload initialization", upload.count == 3 && authenticated(upload[0])
                      && upload[0].url?.path == "/upload/v1beta/files" && upload[0].httpMethod == "POST"
                      && upload[0].value(forHTTPHeaderField: "X-Goog-Upload-Command") == "start")
                check("resumable upload uses its session URL without the API key", upload.count == 3
                      && upload[1].url?.absoluteString == resumeURL
                      && upload[1].value(forHTTPHeaderField: "x-goog-api-key") == nil
                      && upload[1].value(forHTTPHeaderField: "X-Goog-Upload-Command") == "upload, finalize")

                await transport.fileStatus(500)
                do {
                    _ = try await batch.submitFileBatch(jsonlLines: ["{}"], imageScale: 1, sendPreviousImage: false)
                    check("a failed file upload cannot produce a batch", false)
                } catch {
                    let requests = await transport.drain()
                    check("a failed upload stops before batch creation even if its body names a file",
                          requests.count == 2 && error.localizedDescription.contains("HTTP 500"))
                }

                _ = try await batch.checkStatus(batchName: batchName)
                await checkRequest("batch status", pathSuffix: "/\(batchName)", method: "GET")

                _ = try await batch.retrieveResults(resultFileName: resultName)
                await checkRequest("batch download", pathSuffix: "/\(resultName):download", method: "GET", query: "alt=media")

                let cancelled = await batch.cancelBatch(batchName: batchName)
                check("batch cancel accepts a success response", cancelled)
                await checkRequest("batch cancellation", pathSuffix: "/\(batchName):cancel", method: "POST")

                for code in [400, 500] {
                    await transport.batchStatus(code)
                    do {
                        _ = try await batch.submitBatch(fileURLs: [image], sendPreviousImage: false, standardImageMB: 4)
                        check("batch HTTP \(code) returns an error", false)
                    } catch {
                        let reason = error.localizedDescription
                        check("batch HTTP \(code) redacts the key", (error is BatchCreateRefusal) == (code == 400)
                              && reason.contains("[redacted]") && !reason.contains(key))
                    }
                }
            } catch {
                check("production request sequence completed", false)
            }
            return results
        }
    }

    /// Both Tools workflows use the diagnostic OCR entry point. Use scratch settings and an injected transport.
    @MainActor
    private enum ToolsPrivacyContract {
        private actor Calls {
            var requests: [URLRequest] = []

            func send(_ request: URLRequest) throws -> (Data, URLResponse) {
                requests.append(request)
                guard let url = request.url, url.host == "openrouter.ai" else { throw URLError(.unsupportedURL) }
                let body = #"{"choices":[{"finish_reason":"stop","message":{"content":"[document_start]\nSynthetic text"}}]}"#
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200,
                    httpVersion: "HTTP/1.1", headerFields: nil)!)
            }

            func drain() -> [URLRequest] {
                defer { requests.removeAll() }
                return requests
            }
        }

        static func run(scratch: URL, image: URL) async -> [String] {
            let store = SettingsLayerStore(directory: scratch.appendingPathComponent("tools-general"))
            let source = SettingsSource.setByUser(Date())
            guard store.setGeneral(.staysOnMac, .bool(false), source: source),
                  store.setGeneral(.noTraining, .bool(true), source: source),
                  let safe = OpenRouterRoute.forModel("qwen/qwen3.5-9b")?.model,
                  let mayTrain = OpenRouterRoute.forModel("qwen/qwen3.6-27b")?.model else {
                return ["FAIL: Tools privacy fixture setup"]
            }
            let collection = scratch.appendingPathComponent("tools-collection")
            let folder = collection.appendingPathComponent("child")
            let page = folder.appendingPathComponent("page.jpg")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: image, to: page)
                var doc = CollectionSettingsDocument(name: "Tools fixture")
                _ = doc.collection.set(.staysOnMac, .bool(true), source: source)
                try CollectionSettingsFile.write(doc, in: collection)
            } catch {
                return ["FAIL: Tools privacy could not write scratch collection"]
            }

            let previous = NetworkSession.testTransport
            let calls = Calls()
            NetworkSession.testTransport = { try await calls.send($0) }
            defer { NetworkSession.testTransport = previous }
            guard NetworkSession.testTransportIsActive else { return ["FAIL: Tools privacy transport is inactive"] }

            func read(_ url: URL, _ model: LLMModel, scale: Double) async -> OCRResult {
                await OCRProcessor.performResolutionTestCall(imageURL: url, provider: .openrouter, model: model,
                    thinkingLevel: nil, apiKey: "synthetic-tools-credential", imageScale: scale,
                    rotationMode: .off, standardImageMB: 4, settingsLayers: store)
            }

            var results: [String] = []
            func check(_ name: String, _ passes: Bool) {
                results.append("\(passes ? "PASS" : "FAIL"): Tools \(name)")
            }

            check("the loopback session used for local diagnostics declines redirects",
                  NetworkSession.loopback.delegate is NetworkSession.NoRedirects)

            let resolution = await read(page, safe, scale: 0.8)
            let comparison = await read(page, safe, scale: 1)
            let blockedCalls = await calls.drain()
            check("both diagnostics block cloud reads under a parent collection's Mac-only setting",
                  blockedCalls.isEmpty && resolution.text == nil && comparison.text == nil)

            let readResult = await read(image, safe, scale: 1)
            let allowedCalls = await calls.drain()
            let body = allowedCalls.first?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let provider = body?["provider"] as? [String: Any]
            check("allowed pinned reads send OpenRouter the no-training rule", allowedCalls.count == 1
                  && readResult.text?.contains("Synthetic text") == true && provider?["data_collection"] as? String == "deny")

            let linkedPage = scratch.appendingPathComponent("linked-page.jpg")
            do {
                try FileManager.default.createSymbolicLink(at: linkedPage, withDestinationURL: page)
            } catch {
                return results + ["FAIL: Tools privacy could not link the scratch page"]
            }
            let linked = await read(linkedPage, safe, scale: 1)
            let linkedCalls = await calls.drain()
            check("a linked image inherits its target collection's Mac-only setting",
                  linkedCalls.isEmpty && linked.errorCode == ToolsOCRPrivacy.errorCode)

            let local = await OCRProcessor.performResolutionTestCall(imageURL: page, provider: .appleVision,
                model: LLMModel.appleVisionModels[0], thinkingLevel: nil, apiKey: "", imageScale: 1,
                rotationMode: .off, standardImageMB: 4, settingsLayers: store)
            let localCalls = await calls.drain()
            check("a Mac-only collection still permits local resolution testing",
                  localCalls.isEmpty && local.errorCode != ToolsOCRPrivacy.errorCode)

            let trainResult = await read(image, mayTrain, scale: 1)
            let trainCalls = await calls.drain()
            check("a pinned route that may train is refused before dispatch", trainCalls.isEmpty && trainResult.text == nil)
            do {
                var trainingOnly = CollectionSettingsDocument(name: "Tools fixture")
                _ = trainingOnly.collection.set(.noTraining, .bool(true), source: source)
                try CollectionSettingsFile.write(trainingOnly, in: collection)
            } catch {
                return results + ["FAIL: Tools privacy could not set a collection-only training restriction"]
            }
            guard store.setGeneral(.noTraining, .bool(false), source: source) else {
                return results + ["FAIL: Tools privacy could not clear general training restriction"]
            }
            let collectionTraining = await read(page, mayTrain, scale: 1)
            let collectionCalls = await calls.drain()
            check("a collection-only training rule also refuses a training route",
                  collectionCalls.isEmpty && collectionTraining.errorCode == ToolsOCRPrivacy.errorCode)
            let ordinaryPage = await read(image, safe, scale: 1)
            let ordinaryCalls = await calls.drain()
            let ordinaryBody = ordinaryCalls.first?.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            check("the training rule does not leak into a later unprotected diagnostic",
                  ordinaryPage.text != nil && ordinaryCalls.count == 1
                  && (ordinaryBody?["provider"] as? [String: Any])?["data_collection"] == nil)
            return results
        }
    }
}

#endif
