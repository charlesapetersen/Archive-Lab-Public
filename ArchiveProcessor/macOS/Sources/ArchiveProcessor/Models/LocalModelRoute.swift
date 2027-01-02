import Foundation
import ProcessorCore

/// W41.app-local-models — an open-weight model on a server running on this Mac (LM Studio, Ollama or
/// `mlx_vlm.server`), reached through the gateway's OpenAI-compatible client with `GatewayConfig.localModel` set.
///
/// What the bench measured (`segbench-results/ocr-mac-local.md`, W41.mac-local-measure, Qwen3-VL 8B at 4-bit on the
/// 18 GB M3 Pro): where both finished a page, 4-bit read as well as the hosted bf16 (−0.17 NES over 91 pages); the
/// strict penalty (−2.15) came from whole-page failures. 3 of 99 pages looped to the 8,192-token cap at 7.3 minutes
/// each, and one reply broke the format. So the local route differs from a gateway in four ways, each here:
///   1. a lower token cap (`maxTokens`) — answered pages wrote a median 419 tokens, 90% under 928, and FarmShare's
///      2,000 pages 99.9% under 3,556 — so a loop stops at about half the time, and the reply is `length`, a failure
///      the cheap-first cascade escalates;
///   2. a repetition check (`isRepetitionLoop`) on a reply that ended by itself but looped;
///   3. one page at a time (one model, one GPU), with a timeout long enough for a slow Mac;
///   4. no API key, temperature 0, reasoning switched off (`applyReasoningOff`) and any reasoning text
///      (`<think>…</think>`) that comes anyway stripped.
/// The app's own reply format already keeps the text when the header tag is missing or unknown
/// (`OCRPrompt.parseResponse`), which is the lenient parser the measurement asked for.
enum LocalModelRoute {
    /// The reply budget for an OCR call. 4,096 sits above FarmShare's 99.9th percentile (3,556); its one longer
    /// page (5,766, a newspaper) is cut and escalated rather than read.
    static let maxTokens = 4096
    /// Per request, and the most `NetworkSession.shared` allows (its resource timeout). The 8B's slowest page took
    /// 445 s at 8,192 tokens; at 4,096 a loop on it stops in about 200 s.
    static let requestTimeout: TimeInterval = 600
    /// The placeholder sent as the bearer token: local servers take any key, and the Keychain holds none.
    static let placeholderKey = "local"

    /// The servers the Settings presets fill in. Each serves the OpenAI chat-completions API on this Mac.
    enum Server: String, CaseIterable, Identifiable {
        case lmStudio = "LM Studio"
        case ollama = "Ollama"
        case mlxVLM = "mlx-vlm"

        var id: String { rawValue }

        var baseURL: String {
            switch self {
            case .lmStudio: return "http://127.0.0.1:1234/v1"
            case .ollama: return "http://127.0.0.1:11434/v1"
            case .mlxVLM: return "http://127.0.0.1:8080/v1"
            }
        }
    }

    /// One model the route can offer, with the figures W41 has for it. `ids` is the name each server lists it under
    /// (the measured MLX build is exact; the others are those servers' usual names, and "Check server" shows the
    /// real list).
    struct Pick: Equatable, Identifiable {
        let name: String
        let precision: String
        let memoryGiB: Double
        /// Seconds a page for the time estimate: measured for the 8B, estimated from memory bandwidth otherwise.
        let secondsPerPage: Double
        let ids: [Server: String]
        /// NES on the owner's 16 handwritten test pages, strict (a failed page as 0), read on the 18 GB M3 Pro: the rule
        /// table's `handwritten` figure (`segbench-results/settings-routes-app.json`, reading stage). A free run's
        /// handwritten pages go to the downloaded pick with the highest (W49.proc-kind-split-mac).
        let handwrittenNES: Double
        /// True for specialized OCR models (LightOnOCR-3 4B) whose card requires an empty prompt and plain-text output.
        let plainOCRPrompt: Bool
        /// A publisher prompt whose reply is all transcription, including anything that resembles an app tag.
        let literalOCRPrompt: String?
        /// A system-message-only OCR prompt (sent as role "system" with an image-only user turn, e.g. CHURRO-3B).
        let systemOCRPrompt: String?
        /// True when the model returns CHURRO XML (`<HistoricalDocument>`) that must be stripped to plain text.
        let stripsChurroXML: Bool
        /// True when the model's OCR prompt requests Markdown that must be stripped to plain text.
        let stripsMarkdown: Bool
        /// True when the model returns dots.mocr / Bandit structured JSON layout blocks whose text must be extracted.
        let stripsDotsJSON: Bool
        /// Optional default repetition penalty sent on the initial local read (e.g. 1.05 for loop-prone specialists).
        let defaultRepetitionPenalty: Double?
        /// Optional longest-side pixel cap from the model card (LightOnOCR-3 4B: 2048 px).
        let maxImageSide: Int?

        init(name: String, precision: String, memoryGiB: Double, secondsPerPage: Double,
             ids: [Server: String], handwrittenNES: Double, plainOCRPrompt: Bool = false, maxImageSide: Int? = nil,
             literalOCRPrompt: String? = nil, systemOCRPrompt: String? = nil, stripsChurroXML: Bool = false,
             stripsMarkdown: Bool = false, stripsDotsJSON: Bool = false,
             defaultRepetitionPenalty: Double? = nil) {
            self.name = name
            self.precision = precision
            self.memoryGiB = memoryGiB
            self.secondsPerPage = secondsPerPage
            self.ids = ids
            self.handwrittenNES = handwrittenNES
            self.plainOCRPrompt = plainOCRPrompt
            self.maxImageSide = maxImageSide
            self.literalOCRPrompt = literalOCRPrompt
            self.systemOCRPrompt = systemOCRPrompt
            self.stripsChurroXML = stripsChurroXML
            self.stripsMarkdown = stripsMarkdown
            self.stripsDotsJSON = stripsDotsJSON
            self.defaultRepetitionPenalty = defaultRepetitionPenalty
        }

        var id: String { "\(name) \(precision)" }
        var displayName: String { "\(name), \(precision) (on this Mac)" }
        func modelID(for server: Server) -> String { ids[server] ?? ids[.mlxVLM] ?? name }
    }

    // W43.app-guide-refresh: the figures are the Phase 4 rule table's Mac rows (`segbench-results/settings-routes.json`,
    // reading stage; NES on the owner's 96, time like for like on 16 of them on an 18 GB M3 Pro, model load apart,
    // `ocr-time-like-for-like.md`; memory the whole process's peak, `ocr-mac-local*.md`).
    static let qwen35_9B4 = Pick(
        name: "Qwen3.5 9B", precision: "4-bit", memoryGiB: 9.1,
        secondsPerPage: 33.73,
        ids: [.mlxVLM: "mlx-community/Qwen3.5-9B-4bit", .ollama: "qwen3.5:9b", .lmStudio: "qwen/qwen3.5-9b"],
        handwrittenNES: 88.06)
    static let qwen3VL8B4 = Pick(
        name: "Qwen3-VL 8B", precision: "4-bit", memoryGiB: 8.4,
        secondsPerPage: 35.09,
        ids: [.mlxVLM: "mlx-community/Qwen3-VL-8B-Instruct-4bit", .ollama: "qwen3-vl:8b", .lmStudio: "qwen/qwen3-vl-8b"],
        handwrittenNES: 89.24)
    /// W49.proc-kind-split-mac-fu: B1's Mac handwriting pick (`lightonocr-3-4b-mlx8`, `ocr-mac-local-hw.md`): 89.91 NES
    /// on the owner's 16 handwritten pages (0.67 ahead of Qwen3-VL 8B's 89.24), 89.17 overall, 96/96 finished, 23.8 s
    /// median a page, 7.9 GB whole-process peak on the 18 GB M3 Pro.
    static let lightOnOCR3_4B8 = Pick(
        name: "LightOnOCR-3 4B", precision: "8-bit", memoryGiB: 7.9,
        secondsPerPage: 23.8,
        ids: [.mlxVLM: "prithivMLmods/LightOnOCR-3-4B-MLX/8bit", .ollama: "lightonocr-3:4b",
              .lmStudio: "prithivmlmods/lightonocr-3-4b-mlx"],
        handwrittenNES: 89.91,
        plainOCRPrompt: true, maxImageSide: 2048)

    /// W46.model-sweep-photo-layout. The app-managed BF16 snapshot and its publisher's prompts/plain_ocr.txt.
    /// The 96-photo Mac measurement supplies its time, memory and handwriting score.
    static let ovisOCR3 = Pick(
        name: "OvisOCR3", precision: "BF16", memoryGiB: 4.6, secondsPerPage: 10.98,
        ids: [.mlxVLM: "ATH-MaaS/OvisOCR3"], handwrittenNES: 84.65, maxImageSide: 2400,
        literalOCRPrompt: """
        Read all the text in the image. Directly output the content.

        Rules:
        1. Preserve the original text exactly without translation, paraphrasing, correction, or completion.
        2. Follow the natural human reading order.
        3. Output plain text only. Use spaces and line breaks only to preserve text separation and reading order.
        4. Do not output Markdown, HTML, JSON, bounding boxes, category labels, explanations, or code fences.
        """)

    /// W52.proc-local-compact-managed-ocr: the pinned BF16 Mac benchmark.
    static let miniCPMOCR = Pick(
        name: "MiniCPM-OCR 1.0", precision: "BF16", memoryGiB: 5.0, secondsPerPage: 8.29,
        ids: [.mlxVLM: "nativ-community/MiniCPM-OCR-1.0-bf16"], handwrittenNES: 84.57,
        maxImageSide: 2048, literalOCRPrompt: "Convert this page to markdown.", stripsMarkdown: true)

    /// W52.proc-local-compact-managed-ocr (owner, 2026-12-22): CHURRO-3B quantized to 8-bit MLX on device (~5.8 GB
    /// serving peak on 16 GB+ Macs; on-device 8-bit conversion + validation measured at 5.11 GiB lifetime peak on an
    /// 18 GB Mac, under the 10.0 GiB ceiling, W49.proc-s420-verify), using its system-message-only XML prompt and
    /// XML-stripping adapter. Opt-in non-commercial only.
    static let churro3B8 = Pick(
        name: "CHURRO-3B", precision: "8-bit", memoryGiB: 5.8, secondsPerPage: 9.37,
        ids: [.mlxVLM: "stanford-oval/churro-3B"], handwrittenNES: 0,
        systemOCRPrompt: "Transcribe the entirety of this historical document to XML format.",
        stripsChurroXML: true)

    /// Measured on frozen Kannada and Gurmukhi-script print, with the publisher's literal OCR prompt.
    static let ememIndic = Pick(
        name: "emem Indic OCR", precision: "BF16", memoryGiB: 5.0, secondsPerPage: 11,
        ids: [.mlxVLM: "ememdev/emem-indic-ocr-v1"], handwrittenNES: 0,
        maxImageSide: 2048, literalOCRPrompt: "OCR:")

    /// W52.proc-local-runtime-mlx-specialists: compact 8-bit MLX PaddleOCR-VL 1.8 (1.10 GB, 2.52 GiB footprint on 18 GB Mac).
    static let paddleOCR_VL18 = Pick(
        name: "PaddleOCR-VL 1.8", precision: "8-bit", memoryGiB: 3.0, secondsPerPage: 6.1,
        ids: [.mlxVLM: "mlx-community/PaddleOCR-VL-1.8-8bit"], handwrittenNES: 0,
        maxImageSide: 2048, literalOCRPrompt: "OCR:", stripsMarkdown: true)

    /// W52.proc-local-runtime-mlx-specialists: fast Markdown/print reader (89.07% 96-page-benchmark Mac BF16 parity, 1.77 GB, 8.8 s/page).
    static let xiaomiOCR0 = Pick(
        name: "Xiaomi-OCR-0", precision: "BF16", memoryGiB: 4.5, secondsPerPage: 8.8,
        ids: [.mlxVLM: "SeerRay-Lab/Xiaomi-OCR-0"], handwrittenNES: 86.15,
        maxImageSide: 2400,
        literalOCRPrompt: "Extract all information from the main body of the document image and represent it in markdown format, ignoring headers and footers. Tables should be expressed in OTSL format, formulas in the document should be represented using LATEX format, and the parsing should be organized according to the reading order.",
        stripsMarkdown: true)

    /// W52.proc-local-runtime-mlx-specialists: Arabic print & historical specialist (Apache 2.0, 4.43 GB, 5.86 GiB footprint, loop-guarded).
    static let qariOCR2B = Pick(
        name: "Qari-OCR 2B", precision: "FP16", memoryGiB: 6.2, secondsPerPage: 26.0,
        ids: [.mlxVLM: "NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct"], handwrittenNES: 0,
        maxImageSide: 2048,
        literalOCRPrompt: "Below is the image of one page of a document, as well as some raw textual content that was previously extracted for it. Just return the plain text representation of this document as if you were reading it naturally. Do not hallucinate.",
        stripsMarkdown: true, defaultRepetitionPenalty: 1.05)

    /// W52.proc-local-runtime-mlx-specialists: Indic print specialist (Bengali/Telugu/Tamil/Gujarati/Devanagari, 1.93 GB, 3.46 GiB footprint).
    static let altslateIndic = Pick(
        name: "altslate Indic OCR", precision: "BF16", memoryGiB: 4.0, secondsPerPage: 7.0,
        ids: [.mlxVLM: "altslate/indic-ocr-0.9b"], handwrittenNES: 0,
        maxImageSide: 2048, literalOCRPrompt: "OCR:")

    /// W52.proc-local-runtime-mlx-specialists: Tibetan print & manuscript specialist (Apache 2.0, 1.63 GB, 3.30 GiB footprint, sequential image-token positions).
    static let bdrcTibetan = Pick(
        name: "BDRC Tibetan OCR", precision: "BF16", memoryGiB: 4.0, secondsPerPage: 13.0,
        ids: [.mlxVLM: "BDRC/tibetan-ocr"], handwrittenNES: 0,
        maxImageSide: 2048, literalOCRPrompt: "Extract all Tibetan text. Preserve line breaks.")

    /// W52.proc-local-runtime-mlx-specialists: Sinhala & Pali print specialist (LightOnOCR 1B BF16 on MLX, 2.02 GB, 5.63 GiB footprint, loop-guarded).
    static let sinhalaPaliLightOn = Pick(
        name: "Sinhala-Pali LightOnOCR", precision: "BF16", memoryGiB: 6.0, secondsPerPage: 23.0,
        ids: [.mlxVLM: "pathnirvana/sinhala-pali-ocr-lightonocr-1b"], handwrittenNES: 0,
        plainOCRPrompt: true, maxImageSide: 2048, defaultRepetitionPenalty: 1.05)

    /// W52.proc-local-runtime-mlx-specialists: historical Korean/Hanja vertical-column specialist (dots.mocr, MIT, 6.09 GB, 7.55 GiB footprint).
    static let banditHanja = Pick(
        name: "Bandit Hanja OCR", precision: "BF16", memoryGiB: 8.0, secondsPerPage: 24.0,
        ids: [.mlxVLM: "dhchoi/bandit-ocr"], handwrittenNES: 0,
        maxImageSide: 2048,
        literalOCRPrompt: """
        Please output the layout information from the PDF image, including each layout element's bbox, its category, and the corresponding text content within the bbox.

        1. Bbox format: [x1, y1, x2, y2]

        2. Layout Categories: The possible categories are ['Caption', 'Footnote', 'Formula', 'List-item', 'Page-footer', 'Page-header', 'Picture', 'Section-header', 'Table', 'Text', 'Title'].

        3. Text Extraction & Formatting Rules:
            - Picture: For the 'Picture' category, the text field should be omitted.
            - Formula: Format its text as LaTeX.
            - Table: Format its text as HTML.
            - All Others (Text, Title, etc.): Format their text as Markdown.

        4. Constraints:
            - The output text must be the original text from the image, with no translation.
            - All layout elements must be sorted according to human reading order.

        5. Final Output: The entire output must be a single JSON object.
        """,
        stripsDotsJSON: true)

    /// W52.proc-local-runtime-kraken-cpu: curated Kraken 7.1.1 + BLLA CPU historical/script specialist packs.
    /// Each runs offline on CPU through LocalModelSupervisor with fixed-baseline crop parity and RTL/reading-order support.
    /// Archival scan timings reflect Mac CPU measurements (~39 s/p for BLLA + VGSL in specialists.md; ~25 s/p for
    /// Qoruyo's faster Syriac segmenter; 140.3 s/p median for BLLA + PP-OCRv6 medium in indra-bhl-compact-20261216.md).
    /// `handwrittenNES` stays 0 because none of these specialists was scored on the 96-page-benchmark handwritten panel.
    static let krakenMannheim = Pick(
        name: "Mannheim German Kurrent", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-mannheim-german"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenCATMuSMedieval = Pick(
        name: "CATMuS Medieval", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-catmus-medieval"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenMcCATMuS = Pick(
        name: "McCATMuS", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-mccatmus"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenRevCity = Pick(
        name: "RevCity 18c English", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-revcity"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenBBAWGreek = Pick(
        name: "BBAW Greek Minuscule", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-bbaw-greek"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenMuharaf = Pick(
        name: "Muharaf Arabic", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-muharaf"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenOpenITIPersian = Pick(
        name: "OpenITI Printed Persian", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-openiti-persian"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenOpenITIOttoman = Pick(
        name: "OpenITI Printed Ottoman", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-openiti-ottoman"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenQoruyoSyriac = Pick(
        name: "Qoruyo Eastern Syriac", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 25.0,
        ids: [.mlxVLM: "zenodo/kraken-qoruyo-syriac"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenMiDRASH = Pick(
        name: "MiDRASH Geniza 01", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-midrash-geniza"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenBiblIA = Pick(
        name: "BiblIA Hebrew", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-biblia"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenOldCyrillic = Pick(
        name: "Old Cyrillic Uncial", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-old-cyrillic"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenSkoropis12 = Pick(
        name: "skoropis-12 Muscovite", precision: "CPU", memoryGiB: 4.5, secondsPerPage: 39.0,
        ids: [.mlxVLM: "zenodo/kraken-skoropis-12"], handwrittenNES: 0, plainOCRPrompt: true)
    static let krakenPPOCRv6 = Pick(
        name: "PP-OCRv6 Medium (Kraken)", precision: "CPU", memoryGiB: 5.0, secondsPerPage: 140.3,
        ids: [.mlxVLM: "zenodo/kraken-ppocrv6-medium"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-gguf-llama: Urdu Nastaliq print/lithograph specialist (llama.cpp Q8_0 GGUF + mmproj-f16,
    /// Apple Silicon Metal with CPU fallback, Apache 2.0, 2.65 GB, 3.67 GiB peak, 65.9% NES on 6-book N10 sample).
    static let urduNastaliq = Pick(
        name: "Urdu Nastaliq OCR 2B", precision: "Q8_0 GGUF", memoryGiB: 4.2, secondsPerPage: 34.0,
        ids: [.mlxVLM: "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF"], handwrittenNES: 0,
        maxImageSide: 2048,
        literalOCRPrompt: "Read all the Urdu text in this image exactly as written.",
        defaultRepetitionPenalty: 1.05)

    /// W52.proc-local-runtime-onnx-honkoku-surya: Japanese kuzushiji vertical RTL specialist (RTMDet-S ONNX +
    /// Honkoku encoder.fp16.onnx + INT8 KV-cached decoder, CPU, CC BY-SA 4.0, 0.29 GB, 2.27 GiB peak, 87.4% E13 NES).
    static let honkokuOCR = Pick(
        name: "Honkoku Kuzushiji OCR", precision: "ONNX", memoryGiB: 2.6, secondsPerPage: 62.1,
        ids: [.mlxVLM: "yuta1984/honkoku-ocr"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-onnx-honkoku-surya: Ethiopic/Ge'ez manuscript specialist (Surya 0.13.1 Detection +
    /// RecognitionPredictor, MPS float16 with CPU fallback, CC BY-NC-SA 4.0 click-through, 1.02 GB, 4.20 GiB peak).
    static let suryaFidelEthiopic = Pick(
        name: "Surya Fidel Ethiopic", precision: "PyTorch MPS", memoryGiB: 4.6, secondsPerPage: 4.8,
        ids: [.mlxVLM: "kiyam/surya-fidel-hhd-ethiopic"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-onnx-honkoku-surya: Vertical modern Japanese column control (RTMDet-S ONNX +
    /// mayocream/manga-ocr ViT-BERT, MPS with CPU fallback, Apache 2.0, 0.50 GB, 2.28 GiB peak).
    static let mangaOCR = Pick(
        name: "manga-ocr (Vertical JP)", precision: "ONNX + PyTorch", memoryGiB: 2.6, secondsPerPage: 2.4,
        ids: [.mlxVLM: "mayocream/manga-ocr"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-tesseract-packs: Calfa Armenian print specialist (`hye-calfa-n.traineddata`,
    /// CC BY-NC 4.0 click-through, 3.55 MB, 0.12 GiB measured peak, 64.3% wF1 / 24.4 s/p on N207 1873 Mshak broadsheets).
    static let tesseractCalfaArmenian = Pick(
        name: "Calfa Armenian OCR", precision: "Tesseract CPU", memoryGiB: 0.4, secondsPerPage: 24.4,
        ids: [.mlxVLM: "calfa-ai/hye-tesseract"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-tesseract-packs: Hebrew print (`tessdata_best` `heb.traineddata`, Apache 2.0,
    /// 3.70 MB, 0.12 GiB measured peak, 90.52% NES / 2.68 s/page on E9).
    static let tesseractHebrew = Pick(
        name: "Tesseract Hebrew Print", precision: "Tesseract CPU", memoryGiB: 0.4, secondsPerPage: 2.7,
        ids: [.mlxVLM: "tesseract/tessdata-best-heb"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-tesseract-packs: Western/historical Yiddish print (`tessdata_best` `yid.traineddata`,
    /// Apache 2.0, 3.28 MB, 0.12 GiB measured peak, 60.13% NES / 3.53 s/page on E11).
    static let tesseractYiddish = Pick(
        name: "Tesseract Yiddish Print", precision: "Tesseract CPU", memoryGiB: 0.4, secondsPerPage: 3.5,
        ids: [.mlxVLM: "tesseract/tessdata-best-yid"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-tesseract-packs: Javanese script print (`Shreeshrii/tessdata_jav_java` `jav1.traineddata`,
    /// Apache 2.0, 4.82 MB, 0.12 GiB measured peak, 94.7% original Javanese Unicode output / 2.48 s/page on N25).
    static let tesseractJavanese = Pick(
        name: "Tesseract Javanese (jav1)", precision: "Tesseract CPU", memoryGiB: 0.4, secondsPerPage: 2.5,
        ids: [.mlxVLM: "tesseract/tessdata-jav-java-jav1"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-tesseract-packs: Indonesian newspaper & print column control (`tessdata_best`
    /// `ind.traineddata`, Apache 2.0, 8.25 MB, 0.23 GiB measured peak, 63.38% wF1 / 43.7 s/p on E16 broadsheets).
    static let tesseractIndonesian = Pick(
        name: "Tesseract Indonesian Columns", precision: "Tesseract CPU", memoryGiB: 0.5, secondsPerPage: 43.7,
        ids: [.mlxVLM: "tesseract/tessdata-best-ind"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-runtime-tesseract-packs: Latin-script newspaper column control (`tessdata_best`
    /// `script/Latin.traineddata` with `load_system_dawg=0` / `load_freq_dawg=0`, Apache 2.0, 101.4 MB, 0.40 GiB peak).
    static let tesseractLatin = Pick(
        name: "Tesseract Latin Columns", precision: "Tesseract CPU", memoryGiB: 0.6, secondsPerPage: 10.8,
        ids: [.mlxVLM: "tesseract/tessdata-best-latin"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-full-indra-and-script-router: Full Indra 1.2 multilingual CPU pack (`datalab-to/indra-ocr`
    /// v1.2.0, Modified OpenRAIL-M click-through, 114.39 MB weights, 0.67 GiB measured peak RSS, 0.24 s/p median
    /// on 96-page-benchmark at 84.76% NES; includes `script.onnx`, `hw.onnx`, `orient.onnx`, and math/formula graphs).
    static let indraFull12 = Pick(
        name: "Indra OCR 1.2 (Full CPU)", precision: "ONNX CPU", memoryGiB: 0.8, secondsPerPage: 0.24,
        ids: [.mlxVLM: "datalab-to/indra-ocr"], handwrittenNES: 0, plainOCRPrompt: true)

    /// W52.proc-local-layout-tables-specialists: IBM Granite Docling V2 2B MLX structured document/table/formula
    /// specialist (`ibm-granite/granite-docling-v2-2b-mlx`, Apache 2.0, 2.79 GB download, ~4.5 GiB peak MLX;
    /// `<doclang>` prompt with `skip_special_tokens=False` and DocLang -> HTML/Markdown conversion).
    static let graniteDoclingV2 = Pick(
        name: "Granite Docling V2 2B", precision: "8-bit MLX", memoryGiB: 4.5, secondsPerPage: 13.84,
        ids: [.mlxVLM: "ibm-granite/granite-docling-v2-2b-mlx"], handwrittenNES: 0,
        maxImageSide: 2048, literalOCRPrompt: "<doclang>", stripsMarkdown: true)

    static let manualSpecialists = [
        miniCPMOCR, churro3B8, ememIndic,
        paddleOCR_VL18, xiaomiOCR0, qariOCR2B, altslateIndic, bdrcTibetan, sinhalaPaliLightOn, banditHanja,
        krakenMannheim, krakenCATMuSMedieval, krakenMcCATMuS, krakenRevCity, krakenBBAWGreek,
        krakenMuharaf, krakenOpenITIPersian, krakenOpenITIOttoman, krakenQoruyoSyriac,
        krakenMiDRASH, krakenBiblIA, krakenOldCyrillic, krakenSkoropis12, krakenPPOCRv6,
        urduNastaliq, honkokuOCR, suryaFidelEthiopic, mangaOCR,
        tesseractCalfaArmenian, tesseractHebrew, tesseractYiddish,
        tesseractJavanese, tesseractIndonesian, tesseractLatin,
        indraFull12, graniteDoclingV2,
    ]

    /// Apple Vision's NES on the same 16 handwritten pages (`apple-vision`'s `handwritten` figure, the same table): a
    /// local reader takes a free run's handwritten pages only when it reads them better than this.
    static let visionHandwrittenNES = 60.58

    /// Preset and automatic handwriting choices.
    static let automaticPicks = [qwen35_9B4, qwen3VL8B4, lightOnOCR3_4B8]

    /// The measured local pick matching `modelID` (from an app-managed model or LM Studio / Ollama / mlx-vlm server).
    static func pick(forModelID modelID: String) -> Pick? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let recognized = automaticPicks + [ovisOCR3] + manualSpecialists
        if let exact = recognized.first(where: { $0.ids.values.contains { $0.lowercased() == lower } }) { return exact }
        if lower == "prithivmlmods/lightonocr-3-4b-mlx" || lower == "lightonocr-3-4b-mlx8" { return lightOnOCR3_4B8 }
        // mlx_vlm.server may serve a local snapshot path whose tail names the repo (or repo/8bit).
        return recognized.first { pick in
            pick.ids.values.contains { id in
                let candidate = id.lowercased()
                return lower.hasSuffix("/\(candidate)")
            }
        }
    }

    /// True when `modelID` refers to LightOnOCR-3 4B (app-managed download or external local server).
    static func isLightOnOCR(_ modelID: String?) -> Bool {
        guard let modelID else { return false }
        return pick(forModelID: modelID) == lightOnOCR3_4B8
    }

    /// Seconds a page for the time estimate of a run on `modelID`: its pick's figure, or the Qwen3-VL 8B's for a
    /// model the bench has no Mac figure for.
    static func secondsPerPage(modelID: String) -> Double {
        pick(forModelID: modelID)?.secondsPerPage ?? qwen3VL8B4.secondsPerPage
    }

    /// The models to offer for a Mac with this much memory, the recommended one first: the rule table's laptop picks
    /// (`13-stage-rules/04-reading.md` §9, profile 1). With no fallback for a failed page (the default) the solver
    /// ranks on strict NES, where Qwen3.5 9B leads, followed by Qwen3-VL 8B and LightOnOCR-3 4B (handwriting pick).
    /// A 32 or 64 GB Mac gets the same picks (owner call 7.6, 2026-11-06):
    /// no 27B-class reader has been measured on a Mac, so none is offered until one is (`W46.ocr-mac-27b`). Empty below
    /// 16 GB, where no measured model leaves room for the rest of the Mac: Apple Vision is the local choice.
    static func picks(memoryGB: Double) -> [Pick] {
        MacLocalModelProfile.forMemoryGB(memoryGB).supportsLocalModels ? automaticPicks : []
    }

    /// This Mac's memory as Apple sells it: an "18 GB" Mac reports 18 GiB.
    static var thisMacMemoryGB: Double {
        MacLocalModelProfile.physicalMemoryGB()
    }

    /// A sentence for Settings: what this Mac can run and why, adapted to its RAM profile.
    static func recommendationNote(memoryGB: Double) -> String {
        let profile = MacLocalModelProfile.forMemoryGB(memoryGB)
        let gb = Int(memoryGB)
        guard let first = picks(memoryGB: memoryGB).first else {
            return "\(gb) GB memory. Local models require at least 16 GB; use Apple Vision on this Mac."
        }
        let tail = ItemFieldExtractor.tailPages
        let cap = "\(profile.itemFieldHeadPages)+\(tail)"
        switch profile.tier {
        case .belowMinimum:
            return "\(gb) GB memory. Local models require at least 16 GB; use Apple Vision on this Mac."
        case .compact:
            var note = "\(gb) GB memory · \(first.name) recommended (compact local profile: \(profile.itemFieldImageLongSide) px, \(cap) item-field pages)."
            if profile.advisesClosingOtherApps { note += " Close other apps before reading." }
            return note
        case .standard, .spacious:
            return "\(gb) GB memory · \(first.name) recommended (full local profile: \(profile.itemFieldImageLongSide) px, \(cap) item-field pages, up to \(Int(profile.memoryCeilingGB)) GB model ceiling)."
        }
    }

    /// Settings' warning about whole newspaper pages (W41.app-local-models-fu1): 18 of 32 answered broadsheets needed
    /// more than the cap on FarmShare (4,341 to 7,371 tokens, `segbench-results/local-route-guards.md`).
    static let newspaperNote = "Whole newspaper pages mostly fail here: on our measurement 18 of 32 broadsheets needed "
        + "more than the \(maxTokens)-token cap. Leave newspapers to the escalation model, or read them in regions."

    // MARK: Reasoning off

    /// Turns a thinking model's reasoning off, under every spelling the presets' servers read (W41.app-local-models-fu2).
    /// On FarmShare, Qwen3.5 4B and Qwen3.6 27B and 35B-A3B spent the tagging call's 512 tokens thinking on 300 of 300
    /// documents and dated none; with reasoning off they dated a printed year at 95.8-97.5% (Gemini 97.5%;
    /// `segbench-results/date-tagging.md`). Qwen3-VL 8B does not think, and its template ignores the switch.
    ///   - `enable_thinking`: mlx-vlm (0.7.4's request schema reads it at the top level, checked in its source).
    ///   - `chat_template_kwargs.enable_thinking`: vLLM and llama.cpp's server pass it to the chat template.
    ///   - `think`: Ollama's own field; whether its OpenAI endpoint reads it is unchecked.
    /// Each server ignores the names it does not know (mlx-vlm's schema allows extra fields, vLLM warns and drops them,
    /// Ollama's JSON decoding skips them). No `reasoning_effort`: vLLM has validated it against low, medium and high,
    /// so "none" could fail every call there. A server that ignores all three still thinks, and a reply with no answer then
    /// fails (`textAnswer`, and OCR's own check) rather than being read as one.
    static func applyReasoningOff(_ body: inout [String: Any]) {
        body["enable_thinking"] = false
        body["chat_template_kwargs"] = ["enable_thinking": false]
        body["think"] = false
    }

    /// A text call's answer (classification, tags, segmentation), or nil when the reply holds none: cut at its token
    /// budget, empty, or ending in reasoning (an unclosed `<think>`, which `strippingReasoning` keeps). The caller
    /// throws, so the tagger records its failure instead of parsing the model's thinking as tags. A cut reply is no
    /// answer even when it began one: a cut JSON object never parsed, and a cut collection name is worse than none.
    static func textAnswer(_ content: String?, finish: String?) -> String? {
        guard finish != "length", let content else { return nil }
        let answer = strippingReasoning(content)
        return answer.isEmpty || answer.contains("<think>") ? nil : answer
    }

    static let noTextAnswer = "The local model's reply held no answer (all reasoning, or cut at its token budget)"

    /// dots.mocr / Bandit structured JSON layout extraction, matching `family_parse.py:dots_texts`.
    /// Strips outer code fences, parses a JSON array (or `layout`/`elements` object), drops `Picture`
    /// items, strips HTML tags from table/block text, and joins non-empty `"text"` values in emitted order.
    /// Recovers completed layout blocks when a JSON array or layout wrapper was truncated.
    static func extractDotsJSON(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNL = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNL)...])
            }
            if let fenceRange = text.range(of: "```", options: .backwards) {
                text = String(text[..<fenceRange.lowerBound])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return "" }

        func cleanBlock(_ s: String) -> String {
            let stripped = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            return stripped
                .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            let items: [[String: Any]]
            if let arr = obj as? [[String: Any]] {
                items = arr
            } else if let dict = obj as? [String: Any] {
                items = (dict["layout"] as? [[String: Any]]) ?? (dict["elements"] as? [[String: Any]]) ?? []
            } else {
                items = []
            }
            if !items.isEmpty {
                var blocks: [String] = []
                for item in items {
                    let category = (item["category"] as? String ?? "").lowercased()
                    if category == "picture" { continue }
                    if let t = item["text"] as? String {
                        let cleaned = cleanBlock(t)
                        if !cleaned.isEmpty { blocks.append(cleaned) }
                    }
                }
                return blocks.joined(separator: "\n\n")
            }
        }

        // Fallback: recover only complete JSON layout objects from truncated JSON so category filtering still applies.
        if text.hasPrefix("{") {
            guard let prefix = text.range(of: #"^\{\s*"(?:layout|elements)"\s*:\s*\["#,
                                          options: .regularExpression) else { return "" }
            text = String(text[text.index(before: prefix.upperBound)...])
        }
        if text.hasPrefix("[") {
            var blocks: [String] = []
            var depth = 0
            var arrayDepth = 0
            var inString = false
            var escaped = false
            var objectStart: String.Index?
            var idx = text.startIndex
            while idx < text.endIndex {
                let ch = text[idx]
                if inString {
                    if escaped { escaped = false }
                    else if ch == "\\" { escaped = true }
                    else if ch == "\"" { inString = false }
                } else {
                    if ch == "\"" {
                        inString = true
                    } else if ch == "[" {
                        arrayDepth += 1
                    } else if ch == "]" {
                        arrayDepth -= 1
                        if arrayDepth == 0 { break }
                    } else if ch == "{" {
                        if depth == 0, arrayDepth == 1 { objectStart = idx }
                        depth += 1
                    } else if ch == "}" {
                        depth -= 1
                        if depth == 0, let start = objectStart {
                            let slice = String(text[start...idx])
                            objectStart = nil
                            if let objData = slice.data(using: .utf8),
                               let dict = try? JSONSerialization.jsonObject(with: objData) as? [String: Any] {
                                let category = (dict["category"] as? String ?? "").lowercased()
                                if category != "picture", let t = dict["text"] as? String {
                                    let cleaned = cleanBlock(t)
                                    if !cleaned.isEmpty { blocks.append(cleaned) }
                                }
                            }
                        } else if depth < 0 {
                            depth = 0
                            objectStart = nil
                        }
                    }
                }
                idx = text.index(after: idx)
            }
            if !blocks.isEmpty { return blocks.joined(separator: "\n\n") }
            return ""
        }
        return text
    }

    /// CHURRO-3B reference XML extraction: Page Header/Body/Footer, excluding descriptive metadata.
    /// Matches `ArchiveProcessor/scripts/segbench/sherlock/family-coverage/family_parse.py:churro`
    /// and `farmshare_results.py:churro_text`, skipping excluded subtrees in the XML parser so
    /// self-closing tags like `<Gap/>` never swallow following text.
    static func extractChurroXML(_ raw: String) -> String {
        guard raw.contains("HistoricalDocument") else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let delegate = ChurroXMLDelegate()
        let parser = XMLParser(data: Data(raw.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { return "" }
        return delegate.result
    }

    private final class ChurroXMLDelegate: NSObject, XMLParserDelegate {
        private static let excludedTags: Set<String> = ["Description", "Deletion", "Illegible", "Gap"]
        private static let sectionTags: Set<String> = ["Header", "Body", "Footer"]

        private var pageDepth = 0
        private var sectionDepth = 0
        private var excludedDepth = 0
        private var currentLines: [String] = []
        private var currentBuffer = ""
        private var currentSections: [String] = []
        private var pages: [String] = []

        var result: String {
            pages.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func localName(_ name: String) -> String {
            if let idx = name.lastIndex(of: "}") { return String(name[name.index(after: idx)...]) }
            if let idx = name.lastIndex(of: ":") { return String(name[name.index(after: idx)...]) }
            return name
        }

        private func flushBuffer() {
            let trimmed = currentBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { currentLines.append(trimmed) }
            currentBuffer = ""
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = Self.localName(elementName)
            if excludedDepth > 0 || Self.excludedTags.contains(local) {
                if excludedDepth == 0 && sectionDepth > 0 { flushBuffer() }
                excludedDepth += 1
                return
            }
            if local == "Page" {
                pageDepth += 1
                if pageDepth == 1 { currentSections = [] }
            } else if pageDepth > 0 && Self.sectionTags.contains(local) {
                sectionDepth += 1
                if sectionDepth == 1 {
                    currentLines = []
                    currentBuffer = ""
                }
            } else if sectionDepth > 0 {
                flushBuffer()
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard sectionDepth > 0, excludedDepth == 0 else { return }
            currentBuffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            if excludedDepth > 0 {
                excludedDepth -= 1
                return
            }
            let local = Self.localName(elementName)
            if pageDepth > 0 && Self.sectionTags.contains(local) {
                if sectionDepth == 1 {
                    flushBuffer()
                    if !currentLines.isEmpty {
                        currentSections.append(currentLines.joined(separator: "\n"))
                    }
                    currentLines = []
                }
                sectionDepth = max(0, sectionDepth - 1)
            } else if local == "Page" {
                if pageDepth == 1 && !currentSections.isEmpty {
                    pages.append(currentSections.joined(separator: "\n"))
                    currentSections = []
                }
                pageDepth = max(0, pageDepth - 1)
            } else if sectionDepth > 0 {
                flushBuffer()
            }
        }
    }

    // MARK: Reply guards

    /// Removes a reasoning block (`<think>…</think>`) a server returned inline, and a dangling close tag left when the
    /// template opened the block itself. An unclosed `<think>` keeps everything: it is not ours to guess where it ends.
    static func strippingReasoning(_ content: String) -> String {
        var s = content
        while let open = s.range(of: "<think>"), let close = s.range(of: "</think>", range: open.upperBound..<s.endIndex) {
            s.removeSubrange(open.lowerBound..<close.upperBound)
        }
        if !s.contains("<think>"), let close = s.range(of: "</think>") {
            s.removeSubrange(s.startIndex..<close.upperBound)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether a reply ends in a loop: its tail repeats one span of 4 to 400 characters, back to back, at least
    /// `minRepeats` times and over at least `minLoopChars` characters. Set well above what a page legitimately
    /// repeats — a form's blank rows or a column of dot leaders runs to a few hundred characters, while a runaway
    /// reply repeats for thousands (a 4,096-token reply is about 15,000 characters). A span needs at least three different visible characters, so leaders, rules and
    /// empty table rows ("......", "____", "|   |   |") never count, however long.
    static func isRepetitionLoop(_ text: String, minLoopChars: Int = 2000, minRepeats: Int = 8) -> Bool {
        let chars = Array(text.unicodeScalars.suffix(6000))
        let n = chars.count
        guard n >= minLoopChars else { return false }
        for period in 4...400 where period * minRepeats <= n {
            var run = 0
            var i = n - 1
            while i - period >= 0, chars[i] == chars[i - period] {
                run += 1
                i -= 1
            }
            let looped = run + period   // the first copy plus every character that matched the one before it
            guard looped >= minLoopChars, looped >= period * minRepeats else { continue }
            let visible = Set(chars[(n - period)...].filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
            if visible.count >= 3 { return true }
        }
        return false
    }

    static let loopedReply = OCRResult(
        text: nil, classification: nil,
        errorMessage: "The local model's reply repeated itself; the page was not read",
        errorCode: OCRFailureCode.cutOff)

    /// A streamed chat-completions reply as it arrives (W41.app-local-models-fu1): server-sent events, `data: {json}`
    /// lines and a closing `data: [DONE]`, as LM Studio, Ollama and mlx-vlm send them for `stream: true`.
    /// `isRepetitionLoop` runs on the content every `checkEvery` characters, so a loop is caught near where it starts:
    /// replayed over 62 of Qwen3-VL 8B's FarmShare runaways at every 250 characters it fired on 51, after a median
    /// 1,232 tokens (`segbench-results/local-route-guards.md`), where the cap reads 4,096.
    struct StreamedReply {
        static let checkEvery = 250

        private(set) var content = ""
        /// Reasoning a server streams in its own field (`reasoning_content`, `reasoning`), kept only to catch a loop in it.
        private var reasoning = ""
        var hasReasoning: Bool { !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        private(set) var finish: String?
        private(set) var completionTokens: Int?
        /// Whether the closing `data: [DONE]` came. With no finish reason either, the reply ended early (the server
        /// stopped or unloaded the model) and is not a transcription.
        private(set) var sawDone = false
        private(set) var error: String?
        /// Whether any `data:` line came. None means the server ignored `stream` (or failed) and sent a plain body.
        private(set) var sawEvents = false
        private var lines: [String] = []
        private var length = 0
        private var checkedAt = 0
        private var reasoningLength = 0
        private var reasoningCheckedAt = 0

        /// Whether the reply came to an end the server reported, rather than a connection that just closed.
        var isComplete: Bool { sawDone || finish != nil }

        /// The lines that were not events, as one body: an error status's, or a whole reply from a server that
        /// ignored `stream`.
        var rawBody: Data { Data(lines.joined(separator: "\n").utf8) }

        /// Takes one line of the response. Returns false once the content loops, the cue to close the request.
        mutating func take(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else {
                if !sawEvents { lines.append(line) }
                return true
            }
            sawEvents = true
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { sawDone = true; return true }
            guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { return true }
            if let failure = json["error"] as? [String: Any] {
                error = (failure["message"] as? String) ?? "The local server failed while answering"
            } else if let failure = json["error"] as? String {
                error = failure
            }
            if let usage = json["usage"] as? [String: Any] {
                completionTokens = usage["completion_tokens"] as? Int ?? completionTokens
            }
            guard let choice = (json["choices"] as? [[String: Any]])?.first else { return true }
            let delta = choice["delta"] as? [String: Any]
            if let piece = delta?["content"] as? String {
                content += piece
                length += piece.unicodeScalars.count
            }
            if let piece = (delta?["reasoning_content"] ?? delta?["reasoning"]) as? String {
                reasoning += piece
                reasoningLength += piece.unicodeScalars.count
            }
            if let reason = choice["finish_reason"] as? String { finish = reason }
            if length - checkedAt >= Self.checkEvery {
                checkedAt = length
                if LocalModelRoute.isRepetitionLoop(content) { return false }
            }
            if reasoningLength - reasoningCheckedAt >= Self.checkEvery {
                reasoningCheckedAt = reasoningLength
                if LocalModelRoute.isRepetitionLoop(reasoning) { return false }
            }
            return true
        }
    }

    /// The penalty of the second reading, FarmShare's (`fs_ocr.py` `RETRY`), with temperature still 0.
    static let retryRepetitionPenalty = 1.05

    /// Whether a failed page is read once more (W41.app-local-models-fu1): a reply that looped or reached the cap. On
    /// FarmShare a second reading with this penalty answered 9 of Qwen3-VL 8B's 71 looped pages. Not a timeout, which
    /// already took up to ten minutes, and not an error.
    static func shouldReadAgain(_ result: OCRResult) -> Bool {
        result.errorCode == OCRFailureCode.cutOff && result.errorMessage != timedOutReply.errorMessage
    }

    /// The penalty under both names in use: mlx-vlm (and vLLM) read `repetition_penalty`, LM Studio `repeat_penalty`.
    /// Each server ignores the other's name. Ollama's OpenAI endpoint takes neither (an unchecked reading of its
    /// documentation), so there the second reading repeats the first request.
    static func applyRetryPenalty(_ body: inout [String: Any]) {
        body["repetition_penalty"] = retryRepetitionPenalty
        body["repeat_penalty"] = retryRepetitionPenalty
    }

    /// The second reading's result: its text when it answered, else a failure with both readings in the reason. A
    /// second reading that failed some other way (a server that refused the penalty field, or one that fell over) keeps
    /// the first reading's code, so the page still escalates as the looped page it is and the run's retry passes, which
    /// take 5xx codes, do not read it twice more.
    static func afterSecondReading(first: OCRResult, second: OCRResult) -> OCRResult {
        guard second.errorCode != nil else { return second }
        let firstWhat = first.errorMessage == loopedReply.errorMessage
            ? "repeated itself" : "reached the \(maxTokens)-token cap"
        let sameKind = [OCRFailureCode.cutOff, OCRFailureCode.unparsable].contains(second.errorCode ?? "")
        return OCRResult(
            text: nil, classification: nil,
            errorMessage: (second.errorMessage ?? "The page was not read")
                + " (read twice: the first reply \(firstWhat); the second, with a repetition penalty, failed too)",
            errorCode: sameKind ? second.errorCode : first.errorCode)
    }

    /// The first reading's failure when the second could not be made at all (the server stopped answering).
    static func afterFailedSecondReading(first: OCRResult, error: Error) -> OCRResult {
        OCRResult(text: nil, classification: nil,
                  errorMessage: (first.errorMessage ?? "The page was not read")
                    + " (a second reading could not be made: \(error.localizedDescription))",
                  errorCode: first.errorCode)
    }

    static let emptyReply = OCRResult(
        text: nil, classification: nil,
        errorMessage: "The local reader finished without returning any text. Check the scan in Preview or try another reader.",
        errorCode: OCRFailureCode.unparsable)

    static let reasoningOnlyReply = OCRResult(
        text: nil, classification: nil,
        errorMessage: "The local reader returned reasoning without a transcription. Try another reader.",
        errorCode: OCRFailureCode.unparsable)

    static let endedEarlyReply = OCRResult(
        text: nil, classification: nil,
        errorMessage: "The local server's reply ended before it finished (was the model unloaded?)",
        errorCode: OCRFailureCode.unparsable)

    static let timedOutReply = OCRResult(
        text: nil, classification: nil,
        errorMessage: "The local model did not finish within \(Int(requestTimeout)) s (a slow Mac, a big model, or a loop the check did not see)",
        errorCode: OCRFailureCode.cutOff)

    /// Whether the address is this Mac (the presets' 127.0.0.1, `localhost`, `::1`); Settings warns otherwise, since
    /// the local route's single worker, cap and escalation are wrong for a remote paid gateway.
    static func isLoopback(_ baseURL: String) -> Bool {
        guard let host = URL(string: baseURL)?.host?.lowercased() else { return false }
        if host == "localhost" || host == "::1" || host == "[::1]" { return true }
        // A dotted IPv4 address in 127.0.0.0/8, not a name that merely starts "127." (W47.ct-capture-gemma review).
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127"
            && octets.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && UInt8($0) != nil }
    }

    // MARK: Server check

    /// The model names the server at `baseURL` lists (`GET /models`, the OpenAI shape LM Studio, Ollama and
    /// mlx-vlm share). Throws with a readable message when nothing answers. `URLSession.shared` with a short timeout,
    /// like `KeyValidator`: the OCR session waits for connectivity and retries, so a stopped server would hang the
    /// button.
    static func listModels(baseURL: String) async throws -> [String] {
        guard let url = URL(string: "\(GatewayConfig.normalizedBaseURL(baseURL))/models") else { throw OCRError.networkError("Invalid server URL: \(baseURL)") }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Bearer \(placeholderKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw OCRError.networkError("The server answered \(status)") }
        return parseModelList(data)
    }

    /// What "Check server" says: whether the configured model is among those the server lists.
    static func checkSummary(models: [String], modelID: String) -> String {
        if models.isEmpty { return "The server answers but lists no models: load or download one in it first." }
        let listed = models.prefix(8).joined(separator: ", ") + (models.count > 8 ? ", …" : "")
        if models.contains(modelID) { return "The server answers and lists \(modelID). Ready." }
        return "The server answers, but does not list \(modelID.isEmpty ? "a model ID" : modelID). It lists: \(listed). "
            + "Put one of those in Model ID, or download the model in the server."
    }

    static func parseModelList(_ data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["data"] as? [[String: Any]] else { return [] }
        return items.compactMap { $0["id"] as? String }
    }
}
