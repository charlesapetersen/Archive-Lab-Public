import Foundation
import VisionOCRKit

/// The one way the app reads a page (W42.int-s2): every client is a VisionOCRKit `PageReader` whose detail is the
/// app's `OCRResult`, and `PageReaders.reader` is the only place that chooses one. Process Files, Live Capture, the
/// retries, the refusal second readers, the cascade's escalation and Vision word count, and the key wizard's
/// sample read all go through it; `scripts/check-page-reader-seam.sh` fails when a client's `ocr` is called
/// anywhere else, and the switch below is exhaustive, so a new provider cannot be added without a reader.
///
/// Batch submission, the text-only completions (tagging, classification, segmentation windows) and the rotation
/// vote are not page readings and keep their own request builders.
enum PageReaders {
    /// The reader for one route. Backend precedence as before: the Local Agent CLI, then the gateway, then the direct
    /// provider (Settings makes the first two exclusive; the order is defensive). Throws for an OpenRouter model the app does
    /// not offer, as `pinnedOpenRouter` always has.
    static func reader(
        provider: LLMProvider, model: LLMModel, apiKey: String, thinkingLevel: ThinkingLevel?,
        gateway: GatewayConfig? = nil, localAgent: LocalAgentConfig? = nil,
        visionSettings: VisionOCRSettings = .default,
        newspaperLayout: Bool = true
    ) throws -> any PageReader<OCRResult> {
        let client = try rawReader(provider: provider, model: model, apiKey: apiKey, thinkingLevel: thinkingLevel,
                                   gateway: gateway, localAgent: localAgent, visionSettings: visionSettings)
        // A reader measured to tie the detector on newspapers reads them whole (W47.wh-whole-page-large).
        let whole = localAgent == nil && NewspaperPageReader.readsWhole(modelID: gateway?.modelID ?? model.id)
        guard newspaperLayout else { return client }
        // Its page-kind classification only marks the page for the read-poorly flag, so a route that never shows
        // the flag (Live Capture, Improve OCR) skips it (W49.proc-s252-verify).
        if whole { return ReadQualityDisagreement.enabled ? NewspaperWholeReader(client: client) : client }
        let admission: PaidRequests.Price?
        if localAgent != nil || gateway?.isLocalModel == true {
            admission = nil
        } else if let gateway {
            if ProcessFilesMonthlySpend.hasPrice(model: model, gateway: gateway, localAgent: nil) {
                let upstream = OCRProcessor.gatewayUpstreamProviderFromDefaults()
                let gatewayModel = gateway.asLLMModel()
                admission = PaidRequests.Price(input: gatewayModel.inputCostPer1M, output: gatewayModel.outputCostPer1M,
                                               imageProvider: upstream)
            } else {
                admission = nil
            }
        } else if provider == .appleVision || OpenRouterRoute.isUnpriced(model) {
            admission = nil
        } else {
            admission = PaidRequests.Price(model: model)
        }
        let price: (@Sendable (PageReaderInput) -> Double)? = admission.map { admission in
            { @Sendable page in
                let hasPreviousImage = page.previousImageURL != nil
                let prompt = OCRPrompt.build(previousText: page.previousText, previousImageIncluded: hasPreviousImage,
                                             customPrompt: page.customPrompt)
                return admission.estimate(textBytes: prompt.utf8.count, imageCount: hasPreviousImage ? 2 : 1) ?? .infinity
            }
        }
        return NewspaperPageReader(client: client, estimatedPrice: price,
                                   checksReading: ReadQualityDisagreement.enabled
                                       && (provider != .appleVision || gateway != nil || localAgent != nil),
                                   allowVisionOutsideText: allowsVisionOutsideText(provider: provider, gateway: gateway,
                                                                                   localAgent: localAgent))
    }

    /// True only for local Mac models and Apple Vision, where default `en-US` Vision outside-line substitution
    /// was measured on English newspapers (`W52.newspaper-outside-near`, `W46.p30-newspaper-outside-and-gemma-ct`).
    static func allowsVisionOutsideText(provider: LLMProvider, gateway: GatewayConfig?,
                                        localAgent: LocalAgentConfig?) -> Bool {
        (localAgent == nil && gateway == nil && provider == .appleVision)
            || (localAgent == nil && gateway?.isLocalModel == true)
    }

    private static func rawReader(
        provider: LLMProvider, model: LLMModel, apiKey: String, thinkingLevel: ThinkingLevel?,
        gateway: GatewayConfig?, localAgent: LocalAgentConfig?, visionSettings: VisionOCRSettings
    ) throws -> any PageReader<OCRResult> {
        if let localAgent { return Measured(LocalAgentClient(config: localAgent), dollars: nil) }
        if let gateway {
            let priced: LLMModel? = if let input = gateway.inputCostPer1M, let output = gateway.outputCostPer1M {
                LLMModel(id: gateway.modelID, displayName: gateway.displayName, provider: provider,
                         supportsThinking: false, returnsMd: false, inputCostPer1M: input,
                         outputCostPer1M: output, batchDiscount: 0)
            } else { nil }
            return Measured(OpenAICompatibleClient.gateway(gateway), route: "Gateway|\(gateway.modelID)",
                            dollars: priced.map(pagePrice), pricedModel: priced)
        }
        let price = pagePrice(model)
        switch provider {
        case .anthropic:
            return Measured(AnthropicClient(apiKey: apiKey, model: model, thinkingLevel: thinkingLevel), dollars: price, pricedModel: model)
        case .gemini:
            return Measured(GeminiClient(apiKey: apiKey, model: model, thinkingLevel: thinkingLevel), dollars: price, pricedModel: model)
        case .mistral:
            return Measured(MistralClient(apiKey: apiKey, model: model), dollars: price, pricedModel: model)
        case .openai:
            return Measured(OpenAICompatibleClient.openAI(model: model, apiKey: apiKey, thinkingLevel: thinkingLevel),
                            route: OCRCascade.routeID(for: model), dollars: price, pricedModel: model)
        case .openrouter:
            return Measured(try OpenAICompatibleClient.pinnedOpenRouter(model: model, apiKey: apiKey,
                                                                        thinkingLevel: thinkingLevel),
                            // An unpinned model the listing does not price costs an unknown amount, not nothing.
                            route: OCRCascade.routeID(for: model), dollars: OpenRouterRoute.isUnpriced(model) ? nil : price,
                            pricedModel: OpenRouterRoute.isUnpriced(model) ? nil : model)
        case .appleVision:
            if model.id == OnDeviceModelClient.modelID { return Measured(OnDeviceModelClient(), dollars: nil) }
            if model.id == IndraTinyClient.modelID { return Measured(IndraTinyClient(), dollars: nil) }
            return visionReader(settings: visionSettings)
        }
    }

    /// The local Vision reader, with a known clockwise correction for a box or folder label photo.
    static func visionReader(settings: VisionOCRSettings = .default, rotationDegrees: Int = 0) -> some PageReader<OCRResult> {
        Measured(VisionClient(settings: settings, rotationDegrees: rotationDegrees), dollars: nil)
    }

    /// A pre-oriented page through the managed image transport, with the table model's literal prompt and markup.
    static func readManagedStructure(_ image: Data, model: ManagedOCRModel, prompt: String, timeout: TimeInterval,
                                     supervisor: LocalModelSupervisor,
                                     proceed: @escaping @Sendable () -> Bool) async throws -> String {
        let client = OpenAICompatibleClient(baseURL: ManagedOCRModel.baseURL, apiKey: LocalModelRoute.placeholderKey,
                                            modelID: model.rawValue, localModel: true, managed: model.model,
                                            preservesStructuredOutput: true)
        return try await client.structuredPage(image, prompt: prompt, timeout: timeout,
                                               supervisor: supervisor, proceed: proceed)
    }

    /// The correction stage reuses the pinned image transport. Its reply is plain text, without OCR classification.
    static func correctPage(_ imageURL: URL, prompt: String, scale: Double, apiKey: String,
                            model: LLMModel) async throws -> OCRPostCorrection.Reply? {
        let client = try OpenAICompatibleClient.pinnedOpenRouter(model: model, apiKey: apiKey)
        return try await client.correctPage(imageURL: imageURL, prompt: prompt, imageScale: scale)
    }

    /// One page at the model's standard rate, as the refusal second readers are priced (image, prompt and output).
    static func pagePrice(_ model: LLMModel) -> Double {
        CostEstimator.secondReaderPageCost(model: model, imageScale: 1)
    }

    /// Times a client's reading and adds the route's page price. The text is the client's, unchanged.
    struct Measured<Client: PageReader>: PageReader where Client.Detail == OCRResult {
        let client: Client
        let route: String
        let dollars: Double?
        let pricedModel: LLMModel?

        init(_ client: Client, route: String? = nil, dollars: Double?, pricedModel: LLMModel? = nil) {
            self.client = client
            self.route = route ?? client.route
            self.dollars = dollars
            self.pricedModel = pricedModel
        }

        func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
            let start = ContinuousClock.now
            var reading = try await client.read(page)
            let elapsed = ContinuousClock.now - start
            reading.seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            // A failed page is not billed as a read; a provider's own 4xx/5xx costs nothing.
            let price = pricedModel.map {
                PageKindRouting.pagePrice($0, imageScale: page.costScale ?? page.imageScale * page.imageScale,
                    sendPreviousImage: page.previousImageURL != nil, contextCharCount: page.previousText?.count ?? 0)
            } ?? dollars
            // A recovered OpenRouter reading has already made both HTTP requests. The first was a failed
            // generation, but it was still billable; expose both estimated requests on the successful page.
            reading.dollars = reading.detail.text == nil ? nil : price.map {
                $0 * Double(max(1, reading.detail.providerRequestCount ?? 1))
            }
            return reading
        }
    }

    /// The reading every client returns: its OCRResult's text, no positions (none of these clients returns words
    /// with boxes yet; Stage 5 aligns them onto Vision's lines).
    static func reading(_ result: OCRResult) -> PageReading<OCRResult> {
        PageReading(text: result.text, seconds: 0, detail: result)
    }
}

extension AnthropicClient: PageReader {
    var route: String { OCRCascade.routeID(for: model) }
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        PageReaders.reading(try await ocr(imageURL: page.imageURL, previousText: page.previousText,
                                          previousImageURL: page.previousImageURL, customPrompt: page.customPrompt,
                                          imageScale: page.imageScale))
    }
}

extension GeminiClient: PageReader {
    var route: String { OCRCascade.routeID(for: model) }
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        PageReaders.reading(try await ocr(imageURL: page.imageURL, previousText: page.previousText,
                                          previousImageURL: page.previousImageURL, customPrompt: page.customPrompt,
                                          imageScale: page.imageScale))
    }
}

extension MistralClient: PageReader {
    var route: String { OCRCascade.routeID(for: model) }
    /// Mistral's OCR endpoint takes no prompt and no previous image; classification is its text heuristic.
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        PageReaders.reading(try await ocr(imageURL: page.imageURL, previousText: page.previousText,
                                          imageScale: page.imageScale))
    }
}

extension OpenAICompatibleClient: PageReader {
    /// The factory names the route (OpenAI, OpenRouter or the gateway); this is its fallback.
    var route: String { "OpenAI-compatible|\(modelID)" }
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        PageReaders.reading(try await ocr(imageURL: page.imageURL, previousText: page.previousText,
                                          previousImageURL: page.previousImageURL, customPrompt: page.customPrompt,
                                          imageScale: page.imageScale))
    }
}

extension LocalAgentClient: PageReader {
    var route: String { "LocalAgent|\(config.tool.binaryName)" }
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        PageReaders.reading(try await ocr(imageURL: page.imageURL, previousText: page.previousText,
                                          previousImageURL: page.previousImageURL, customPrompt: page.customPrompt,
                                          imageScale: page.imageScale))
    }
}

extension OnDeviceModelClient: PageReader {
    var route: String { "\(LLMProvider.appleVision.rawValue)|\(Self.modelID)" }
    /// The bench's request: the page alone, no prompt of the app's, no previous page (`fm_ocr.swift`).
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        StageMetrics.current?.call("on-device")
        return PageReaders.reading(try await ocr(imageURL: page.imageURL))
    }
}

extension IndraTinyClient: PageReader {
    var route: String { "\(LLMProvider.appleVision.rawValue)|\(Self.modelID)" }
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        StageMetrics.current?.call("indra-tiny")
        return PageReaders.reading(try await ocr(imageURL: page.imageURL))
    }
}

extension VisionClient: PageReader {
    var route: String { "\(LLMProvider.appleVision.rawValue)|macos-vision" }
    func read(_ page: PageReaderInput) async throws -> PageReading<OCRResult> {
        let metrics = StageMetrics.current
        return PageReaders.reading(try await ocr(imageURL: page.imageURL, previousText: page.previousText,
                                          previousImageURL: page.previousImageURL, customPrompt: page.customPrompt,
                                          imageScale: page.imageScale,
                                          onRecognition: { metrics?.call("system OCR") }))
    }
}
