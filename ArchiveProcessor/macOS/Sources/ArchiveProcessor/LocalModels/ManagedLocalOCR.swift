import Combine
import Foundation
import ProcessorCore

/// W49.proc-managed-local-ocr — the page readers the app downloads and runs itself, with no server to install. The
/// curated set is the local route's measured picks (`LocalModelRoute.picks`), each pinned to the revision the bench
/// read: Qwen3.5 9B (91.95 NES on the owner's 96, the best reader measured on a Mac) and Qwen3-VL 8B (89.68), against
/// Apple Vision's 83.07. Gemma 3 12B is not offered: it read the 96 at 52.5 (`segbench-results/ocr-gemma3-12b.md`).
/// The raw value is stored in `DefaultsKeys.gatewayManagedModel`.
/// License and research-use disclosure for opt-in downloadable local models (owner, 2026-12-22).
/// Models with non-commercial or research-only terms stay out of silent/default installs and bundled
/// archives, and require an explicit in-app click-through before user-initiated direct download.
struct ManagedModelLicense: Equatable, Sendable {
    enum Category: String, Sendable {
        case apache2 = "Apache 2.0"
        case mit = "MIT"
        case cc0 = "CC0 1.0"
        case ccBy = "CC BY 4.0"
        case ccBy2 = "CC BY 2.0"
        case ccBySA = "CC BY-SA 4.0"
        case qwenResearch = "Qwen Research License"
        case ccByNC = "CC BY-NC"
        case ccByNCSA = "CC BY-NC-SA"
        case modifiedOpenRAILM = "Modified OpenRAIL-M"

        var requiresNonCommercialClickThrough: Bool {
            switch self {
            case .apache2, .mit, .cc0, .ccBy, .ccBy2, .ccBySA: false
            case .qwenResearch, .ccByNC, .ccByNCSA, .modifiedOpenRAILM: true
            }
        }
    }

    let category: Category
    let termsURL: URL
    let notice: String
    /// Training-overlap, unverified-transfer, or wrong-script caveat disclosed in UI and Advisor.
    let caveat: String?

    var requiresClickThrough: Bool { category.requiresNonCommercialClickThrough }
}

/// Catalog-driven multi-runtime descriptor for an app-managed local OCR model
/// (W52.proc-local-runtime-mlx-specialists). Consolidates runtime kind, pinned weights/hashes,
/// exact decimal GB accounting, RAM floor, prompt/decoder contract, and license/overlap disclosures.
struct ManagedModelDescriptor: Sendable {
    let runtimeKind: LocalModelRuntimeKind
    let shortID: String
    let benchmarkRouteID: String
    let minMemoryGB: Double
    let model: LocalModelSupervisor.Model
    let pick: LocalModelRoute.Pick
    let license: ManagedModelLicense
    let summaryCaption: String?
}

enum ManagedOCRModel: String, CaseIterable, Identifiable, Sendable {
    case qwen35_9B = "mlx-community/Qwen3.5-9B-4bit"
    case qwen3VL8B = "mlx-community/Qwen3-VL-8B-Instruct-4bit"
    case lightOnOCR3_4B = "prithivMLmods/LightOnOCR-3-4B-MLX/8bit"
    case ovisOCR3 = "ATH-MaaS/OvisOCR3"
    case miniCPMOCR = "nativ-community/MiniCPM-OCR-1.0-bf16"
    case churro3B = "stanford-oval/churro-3B"
    case ememIndic = "ememdev/emem-indic-ocr-v1"
    case paddleOCR_VL18 = "mlx-community/PaddleOCR-VL-1.8-8bit"
    case xiaomiOCR0 = "SeerRay-Lab/Xiaomi-OCR-0"
    case qariOCR2B = "NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct"
    case altslateIndic = "altslate/indic-ocr-0.9b"
    case bdrcTibetan = "BDRC/tibetan-ocr"
    case sinhalaPaliLightOn = "pathnirvana/sinhala-pali-ocr-lightonocr-1b"
    case banditHanja = "dhchoi/bandit-ocr"
    case krakenMannheim = "zenodo/kraken-mannheim-german"
    case krakenCATMuSMedieval = "zenodo/kraken-catmus-medieval"
    case krakenMcCATMuS = "zenodo/kraken-mccatmus"
    case krakenRevCity = "zenodo/kraken-revcity"
    case krakenBBAWGreek = "zenodo/kraken-bbaw-greek"
    case krakenMuharaf = "zenodo/kraken-muharaf"
    case krakenOpenITIPersian = "zenodo/kraken-openiti-persian"
    case krakenOpenITIOttoman = "zenodo/kraken-openiti-ottoman"
    case krakenQoruyoSyriac = "zenodo/kraken-qoruyo-syriac"
    case krakenMiDRASH = "zenodo/kraken-midrash-geniza"
    case krakenBiblIA = "zenodo/kraken-biblia"
    case krakenOldCyrillic = "zenodo/kraken-old-cyrillic"
    case krakenSkoropis12 = "zenodo/kraken-skoropis-12"
    case krakenPPOCRv6 = "zenodo/kraken-ppocrv6-medium"
    case urduNastaliq = "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF"
    case honkokuOCR = "yuta1984/honkoku-ocr"
    case suryaFidelEthiopic = "kiyam/surya-fidel-hhd-ethiopic"
    case mangaOCR = "mayocream/manga-ocr"
    case tesseractCalfaArmenian = "calfa-ai/hye-tesseract"
    case tesseractHebrew = "tesseract/tessdata-best-heb"
    case tesseractYiddish = "tesseract/tessdata-best-yid"
    case tesseractJavanese = "tesseract/tessdata-jav-java-jav1"
    case tesseractIndonesian = "tesseract/tessdata-best-ind"
    case tesseractLatin = "tesseract/tessdata-best-latin"
    case indraFull12 = "datalab-to/indra-ocr"
    case graniteDoclingV2 = "ibm-granite/granite-docling-v2-2b-mlx"

    var id: String { rawValue }
    /// Generalist models eligible as an unprompted fresh-install default reader.
    var canBeDefaultReader: Bool { LocalModelRoute.automaticPicks.contains(pick) }
    /// All validated local models in the Historian's Atlas catalog can be selected as a reader once installed (F13).
    var canBeSelectedReader: Bool { true }
    var isOptInOnly: Bool { !canBeDefaultReader }
    var runtimeKind: LocalModelRuntimeKind { model.runtimeKind }

    /// Minimum Mac RAM (GB) required to offer this managed model.
    var minMemoryGB: Double {
        switch self {
        case .qwen35_9B, .qwen3VL8B, .lightOnOCR3_4B, .churro3B,
             .paddleOCR_VL18, .xiaomiOCR0, .qariOCR2B, .altslateIndic,
             .bdrcTibetan, .sinhalaPaliLightOn, .banditHanja,
             .krakenMannheim, .krakenCATMuSMedieval, .krakenMcCATMuS, .krakenRevCity,
             .krakenBBAWGreek, .krakenMuharaf, .krakenOpenITIPersian, .krakenOpenITIOttoman,
             .krakenQoruyoSyriac, .krakenMiDRASH, .krakenBiblIA, .krakenOldCyrillic,
             .krakenSkoropis12, .krakenPPOCRv6, .urduNastaliq,
             .honkokuOCR, .suryaFidelEthiopic, .mangaOCR,
             .graniteDoclingV2:
            16
        case .ovisOCR3, .miniCPMOCR, .ememIndic:
            18
        case .tesseractCalfaArmenian, .tesseractHebrew, .tesseractYiddish,
             .tesseractJavanese, .tesseractIndonesian, .tesseractLatin,
             .indraFull12:
            8
        }
    }

    /// Optional concise UI caption describing intended material / script scope.
    var summaryCaption: String? {
        switch self {
        case .ovisOCR3: "A compact reader for printed and typewritten material. See Local model benchmarks for measured examples."
        case .miniCPMOCR: "A compact reader for printed and typewritten English or Chinese."
        case .churro3B: "Historical print & manuscripts (non-commercial / research use only)."
        case .paddleOCR_VL18: "Compact 8-bit print and multilingual reader (1.10 GB download, ~2.5 GiB memory)."
        case .xiaomiOCR0: "Fast body-only print and Markdown reader (omits headers/footers; 89.1% NES on Mac BF16)."
        case .qariOCR2B: "Arabic print and historical specialist (Apache 2.0, loop-guarded)."
        case .altslateIndic: "Indic print specialist for Bengali, Gujarati, Telugu, Marathi, Hindi, and Malayalam (Apache 2.0)."
        case .bdrcTibetan: "Tibetan print and manuscript specialist (Apache 2.0, sequential image-token parity)."
        case .sinhalaPaliLightOn: "Sinhala and Pali print specialist (LightOnOCR 1B BF16 on MLX, Apache 2.0)."
        case .banditHanja: "Historical Korean and Hanja vertical-column specialist (MIT + dots.mocr terms)."
        case .krakenMannheim: "German Kurrent handwriting specialist (Kraken 7 + BLLA CPU, CC BY-SA 4.0)."
        case .krakenCATMuSMedieval: "Medieval & early modern Latin/Romance manuscript specialist (Kraken 7 + BLLA CPU, CC BY 4.0)."
        case .krakenMcCATMuS: "16th–21st c. European multilingual HTR/print specialist (Kraken 7 + BLLA CPU, CC BY 4.0)."
        case .krakenRevCity: "18th-century English archival handwriting specialist (Kraken 7 + BLLA CPU, Apache 2.0)."
        case .krakenBBAWGreek: "9th–12th c. Greek minuscule manuscript specialist (Kraken 7 + BLLA CPU, CC BY-SA 4.0)."
        case .krakenMuharaf: "19th–20th c. Levantine Arabic handwriting specialist (Kraken 7 + BLLA CPU, RTL, CC BY 4.0)."
        case .krakenOpenITIPersian: "Printed Persian book specialist (Kraken 7 + BLLA CPU, RTL, CC0)."
        case .krakenOpenITIOttoman: "Printed Ottoman Turkish book specialist (Kraken 7 + BLLA CPU, RTL, CC0)."
        case .krakenQoruyoSyriac: "Printed Eastern Syriac specialist with companion Syriac line segmenter (Kraken 7 CPU, RTL, CC BY 4.0)."
        case .krakenMiDRASH: "Medieval Hebrew & Judaeo-Arabic documentary Geniza hands (Kraken 7 + BLLA CPU, RTL, non-commercial CC BY-NC-SA 4.0)."
        case .krakenBiblIA: "Medieval Hebrew bookhand specialist with logical RTL reconstruction (Kraken 7 + BLLA CPU, CC BY-SA 4.0)."
        case .krakenOldCyrillic: "11th–16th c. Church Slavonic & Old Cyrillic uncial/semi-uncial specialist (Kraken 7 + BLLA CPU, CC BY 2.0)."
        case .krakenSkoropis12: "17th–18th c. Muscovite chancery cursive (skoropis) specialist (Kraken 7 + BLLA CPU, CC BY 4.0)."
        case .krakenPPOCRv6: "Multilingual CTC print & handwriting recognizer covering Latin, Cyrillic, Greek, Arabic, and Hebrew (Kraken 7 + BLLA CPU, Zenodo 21788410, Apache 2.0)."
        case .urduNastaliq: "Urdu Nastaliq print and lithograph specialist (llama.cpp Q8_0 GGUF + mmproj, logical RTL, Apache 2.0)."
        case .honkokuOCR: "Historical Japanese kuzushiji specialist with vertical RTL column reading order (ONNX Runtime CPU, CC BY-SA 4.0)."
        case .suryaFidelEthiopic: "Ge'ez / Ethiopic manuscript specialist via Surya RecognitionPredictor (MPS with CPU fallback, non-commercial CC BY-NC-SA 4.0)."
        case .mangaOCR: "Modern vertical Japanese column control paired with RTMDet-S vertical RTL line detection (ONNX + PyTorch, Apache 2.0)."
        case .tesseractCalfaArmenian: "Armenian print specialist via supervised offline Tesseract CPU (CC BY-NC 4.0, runs on 8 GB+ Macs)."
        case .tesseractHebrew: "Hebrew print reader via supervised offline Tesseract CPU (tessdata_best, RTL, Apache 2.0, runs on 8 GB+ Macs)."
        case .tesseractYiddish: "Western and historical Yiddish print reader via supervised offline Tesseract CPU (tessdata_best, RTL, Apache 2.0, runs on 8 GB+ Macs)."
        case .tesseractJavanese: "Javanese script print control via supervised offline Tesseract CPU (jav1, original Javanese Unicode, Apache 2.0, runs on 8 GB+ Macs)."
        case .tesseractIndonesian: "Indonesian newspaper and print column control via supervised offline Tesseract CPU (tessdata_best, Apache 2.0, runs on 8 GB+ Macs)."
        case .tesseractLatin: "Latin-script newspaper column control without English dictionary substitution via supervised offline Tesseract CPU (Apache 2.0, runs on 8 GB+ Macs)."
        case .indraFull12: "Multilingual CPU print, handwriting, and formula pack with script.onnx pre-pass classifier (114 MB, Modified OpenRAIL-M, runs on 8 GB+ Macs)."
        case .graniteDoclingV2: "Opt-in structured document, table (rowspan/colspan), and formula specialist via DocLang on MLX (2.79 GB, Apache 2.0)."
        default: nil
        }
    }

    /// Consolidated catalog-driven descriptor for runtime, weights, prompt/decoder, and license metadata.
    var descriptor: ManagedModelDescriptor {
        ManagedModelDescriptor(
            runtimeKind: runtimeKind,
            shortID: shortID,
            benchmarkRouteID: benchmarkRouteID,
            minMemoryGB: minMemoryGB,
            model: model,
            pick: pick,
            license: license,
            summaryCaption: summaryCaption
        )
    }

    /// Atlas-driven local model recommendations for the given material, era, and Mac memory profile (F13).
    static func recommended(for query: AtlasLocalModelRouter.Query) -> [ManagedOCRModel] {
        AtlasLocalModelRouter.recommend(for: query).compactMap { ManagedOCRModel(rawValue: $0.model.id) }
    }
    /// For accessibility identifiers.
    var shortID: String {
        switch self {
        case .qwen35_9B: "qwen35-9b"
        case .qwen3VL8B: "qwen3vl-8b"
        case .lightOnOCR3_4B: "lightonocr3-4b"
        case .ovisOCR3: "ovisocr3"
        case .miniCPMOCR: "minicpm-ocr"
        case .churro3B: "churro-3b"
        case .ememIndic: "emem-indic"
        case .paddleOCR_VL18: "paddleocr-vl-18"
        case .xiaomiOCR0: "xiaomi-ocr-0"
        case .qariOCR2B: "qari-ocr-2b"
        case .altslateIndic: "altslate-indic"
        case .bdrcTibetan: "bdrc-tibetan"
        case .sinhalaPaliLightOn: "sinhala-pali-lighton"
        case .banditHanja: "bandit-hanja"
        case .krakenMannheim: "kraken-mannheim"
        case .krakenCATMuSMedieval: "kraken-catmus-medieval"
        case .krakenMcCATMuS: "kraken-mccatmus"
        case .krakenRevCity: "kraken-revcity"
        case .krakenBBAWGreek: "kraken-bbaw-greek"
        case .krakenMuharaf: "kraken-muharaf"
        case .krakenOpenITIPersian: "kraken-openiti-persian"
        case .krakenOpenITIOttoman: "kraken-openiti-ottoman"
        case .krakenQoruyoSyriac: "kraken-qoruyo-syriac"
        case .krakenMiDRASH: "kraken-midrash-geniza"
        case .krakenBiblIA: "kraken-biblia"
        case .krakenOldCyrillic: "kraken-old-cyrillic"
        case .krakenSkoropis12: "kraken-skoropis-12"
        case .krakenPPOCRv6: "kraken-ppocrv6"
        case .urduNastaliq: "urdu-nastaliq-2b"
        case .honkokuOCR: "honkoku-ocr"
        case .suryaFidelEthiopic: "surya-fidel-ethiopic"
        case .mangaOCR: "manga-ocr"
        case .tesseractCalfaArmenian: "tesseract-calfa-armenian"
        case .tesseractHebrew: "tesseract-heb"
        case .tesseractYiddish: "tesseract-yid"
        case .tesseractJavanese: "tesseract-jav1"
        case .tesseractIndonesian: "tesseract-ind"
        case .tesseractLatin: "tesseract-latin"
        case .indraFull12: "indra-full-12"
        case .graniteDoclingV2: "granite-docling-v2-2b"
        }
    }

    /// The address a managed gateway carries. Nothing is sent to it: the supervisor gives each request its worker's.
    static let baseURL = "app-managed://this-mac"

    var benchmarkRouteID: String {
        switch self {
        case .qwen35_9B: "qwen3.5-9b-mlx4"
        case .qwen3VL8B: "qwen3-vl-8b-mlx4"
        case .lightOnOCR3_4B: "lightonocr-3-4b-mlx8"
        case .ovisOCR3: "ovisocr3-bf16"
        case .miniCPMOCR: "minicpm-ocr-1.0-mlx-bf16"
        case .churro3B: "churro-3b-mlx8"
        case .ememIndic: "emem-indic-ocr-v1-mlx-bf16"
        case .paddleOCR_VL18: "paddleocr-vl-1.8-mlx8"
        case .xiaomiOCR0: "xiaomi-ocr-0-bf16"
        case .qariOCR2B: "qari-ocr-v03-2b-mlx-fp16"
        case .altslateIndic: "altslate-indic-ocr-0.9b-mlx-bf16"
        case .bdrcTibetan: "bdrc-tibetan-ocr-mlx-bf16"
        case .sinhalaPaliLightOn: "sinhala-pali-lightonocr-1b-mlx-bf16"
        case .banditHanja: "bandit-ocr-mlx-bf16"
        case .krakenMannheim: "kraken-mannheim-cpu"
        case .krakenCATMuSMedieval: "kraken-catmus-medieval-cpu"
        case .krakenMcCATMuS: "kraken-mccatmus-cpu"
        case .krakenRevCity: "kraken-revcity-cpu"
        case .krakenBBAWGreek: "kraken-bbaw-greek-cpu"
        case .krakenMuharaf: "kraken-muharaf-cpu"
        case .krakenOpenITIPersian: "kraken-openiti-persian-cpu"
        case .krakenOpenITIOttoman: "kraken-openiti-ottoman-cpu"
        case .krakenQoruyoSyriac: "kraken-qoruyo-syriac-cpu"
        case .krakenMiDRASH: "kraken-midrash-geniza-cpu"
        case .krakenBiblIA: "kraken-biblia-cpu"
        case .krakenOldCyrillic: "kraken-old-cyrillic-cpu"
        case .krakenSkoropis12: "kraken-skoropis-12-cpu"
        case .krakenPPOCRv6: "kraken-ppocrv6-medium-cpu"
        case .urduNastaliq: "urdu-nastaliq-ocr-qwen3vl-2b-gguf-q8"
        case .honkokuOCR: "honkoku-ocr-onnx"
        case .suryaFidelEthiopic: "surya-fidel-hhd-ethiopic-mps"
        case .mangaOCR: "manga-ocr-vertical"
        case .tesseractCalfaArmenian: "tesseract-calfa-hye-cpu"
        case .tesseractHebrew: "tesseract-heb-cpu"
        case .tesseractYiddish: "tesseract-yid-cpu"
        case .tesseractJavanese: "tesseract-jav1-cpu"
        case .tesseractIndonesian: "tesseract-ind-cpu"
        case .tesseractLatin: "tesseract-latin-cpu"
        case .indraFull12: "indra-ocr-1.2-cpu"
        case .graniteDoclingV2: "granite-docling-v2-2b-mlx"
        }
    }

    var pick: LocalModelRoute.Pick {
        switch self {
        case .qwen35_9B: LocalModelRoute.qwen35_9B4
        case .qwen3VL8B: LocalModelRoute.qwen3VL8B4
        case .lightOnOCR3_4B: LocalModelRoute.lightOnOCR3_4B8
        case .ovisOCR3: LocalModelRoute.ovisOCR3
        case .miniCPMOCR: LocalModelRoute.miniCPMOCR
        case .churro3B: LocalModelRoute.churro3B8
        case .ememIndic: LocalModelRoute.ememIndic
        case .paddleOCR_VL18: LocalModelRoute.paddleOCR_VL18
        case .xiaomiOCR0: LocalModelRoute.xiaomiOCR0
        case .qariOCR2B: LocalModelRoute.qariOCR2B
        case .altslateIndic: LocalModelRoute.altslateIndic
        case .bdrcTibetan: LocalModelRoute.bdrcTibetan
        case .sinhalaPaliLightOn: LocalModelRoute.sinhalaPaliLightOn
        case .banditHanja: LocalModelRoute.banditHanja
        case .krakenMannheim: LocalModelRoute.krakenMannheim
        case .krakenCATMuSMedieval: LocalModelRoute.krakenCATMuSMedieval
        case .krakenMcCATMuS: LocalModelRoute.krakenMcCATMuS
        case .krakenRevCity: LocalModelRoute.krakenRevCity
        case .krakenBBAWGreek: LocalModelRoute.krakenBBAWGreek
        case .krakenMuharaf: LocalModelRoute.krakenMuharaf
        case .krakenOpenITIPersian: LocalModelRoute.krakenOpenITIPersian
        case .krakenOpenITIOttoman: LocalModelRoute.krakenOpenITIOttoman
        case .krakenQoruyoSyriac: LocalModelRoute.krakenQoruyoSyriac
        case .krakenMiDRASH: LocalModelRoute.krakenMiDRASH
        case .krakenBiblIA: LocalModelRoute.krakenBiblIA
        case .krakenOldCyrillic: LocalModelRoute.krakenOldCyrillic
        case .krakenSkoropis12: LocalModelRoute.krakenSkoropis12
        case .krakenPPOCRv6: LocalModelRoute.krakenPPOCRv6
        case .urduNastaliq: LocalModelRoute.urduNastaliq
        case .honkokuOCR: LocalModelRoute.honkokuOCR
        case .suryaFidelEthiopic: LocalModelRoute.suryaFidelEthiopic
        case .mangaOCR: LocalModelRoute.mangaOCR
        case .tesseractCalfaArmenian: LocalModelRoute.tesseractCalfaArmenian
        case .tesseractHebrew: LocalModelRoute.tesseractHebrew
        case .tesseractYiddish: LocalModelRoute.tesseractYiddish
        case .tesseractJavanese: LocalModelRoute.tesseractJavanese
        case .tesseractIndonesian: LocalModelRoute.tesseractIndonesian
        case .tesseractLatin: LocalModelRoute.tesseractLatin
        case .indraFull12: LocalModelRoute.indraFull12
        case .graniteDoclingV2: LocalModelRoute.graniteDoclingV2
        }
    }

    /// Revisions as `ocr_mac_local.py` and `rotation_routes.py` read them; peaks the whole process's on the 18 GB M3
    /// Pro (`ocr-mac-local*.md`, 99 full pages; in-app 4-line scratch proofs peaked at 7.95 GB for Qwen3.5 9B,
    /// 7.71 GB for Qwen3-VL 8B, and 7.24 GB for LightOnOCR-3 4B); downloads measured on this Mac (Qwen3.5 9B: 5.98 GB /
    /// 5.57 GiB, W49.proc-managed-ocr-9b-check; Qwen3-VL 8B: 5.8 GB / 5.4 GiB; LightOnOCR-3 4B 8-bit: 5.16 GB / 4.81 GiB,
    /// W49.proc-kind-split-mac-fu).
    var model: LocalModelSupervisor.Model {
        switch self {
        case .qwen35_9B:
            LocalModelSupervisor.Model(name: "Qwen3.5 9B", repo: rawValue,
                                       revision: "8b2b98c00a6b4d291155e4890773ca8f769aee53", peakGB: 9.1, downloadGB: 6.0)
        case .qwen3VL8B:
            LocalModelSupervisor.Model(name: "Qwen3-VL 8B", repo: rawValue,
                                       revision: "defcdea7cc7a4b0858fea563cbbce171d328e457", peakGB: 8.4, downloadGB: 5.8)
        case .lightOnOCR3_4B:
            LocalModelSupervisor.Model(name: "LightOnOCR-3 4B", repo: "prithivMLmods/LightOnOCR-3-4B-MLX",
                                       revision: "e93084acf44a380776866b23b122f48fe47cab7f", peakGB: 7.9, downloadGB: 5.2,
                                       subpath: "8bit")
        case .ovisOCR3:
            LocalModelSupervisor.Model(name: "OvisOCR3", repo: rawValue,
                                       revision: "5b252386ba615bd464a5a26597560eaba87dae5c",
                                       peakGB: pick.memoryGiB, downloadGB: 1.7)
        case .miniCPMOCR:
            LocalModelSupervisor.Model(name: "MiniCPM-OCR 1.0", repo: rawValue,
                                       revision: "e25a68a1434d6696b2ed98b4c6ef6746e1c7b405",
                                       peakGB: pick.memoryGiB, downloadGB: 2.621146275,
                                       requiresCompactRuntime: true, files: Self.miniCPMFiles)
        case .churro3B:
            // On-device 8-bit conversion + validation load (`LocalModelWorker.py download`) measured at 5.11 GiB
            // lifetime peak (`ri_lifetime_max_phys_footprint`, 12.9 s, mlx-vlm 0.7.4) on an 18 GB Mac — below both
            // the 10.0 GiB 16–18 GB ceiling and the 5.8 GiB serving `peakGB` (W49.proc-s420-verify / S-421).
            LocalModelSupervisor.Model(name: "CHURRO-3B", repo: rawValue,
                                       revision: "ca2150ea465d5a3d67818c50e234b9422619c75d",
                                       peakGB: pick.memoryGiB, downloadGB: 7.525292232,
                                       quantizeBits: 8, installedGB: 4.630904456, stagingGB: 12.2,
                                       files: Self.churro3BFiles)
        case .ememIndic:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "9d5592ce6e4abfd0537504f4caa942824fe08e3f",
                                       peakGB: pick.memoryGiB, downloadGB: 1.930277314,
                                       subpath: "merged", requiredModule: "paddleocr_vl",
                                       files: Self.ememIndicFiles)
        case .paddleOCR_VL18:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "4c7db27f2445ca044fd9fca33096ad1e1733e166",
                                       peakGB: pick.memoryGiB, downloadGB: 1.100170041,
                                       requiredModule: "paddleocr_vl", files: Self.paddle18Files)
        case .xiaomiOCR0:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "ff990be318c4c68f7e621dd690231200f47e48c4",
                                       peakGB: pick.memoryGiB, downloadGB: 1.766940039,
                                       requiredModule: "qwen3_5", files: Self.xiaomiOCR0Files)
        case .qariOCR2B:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "dabe11e3990176858b26eacfef3ee16fff1d5970",
                                       peakGB: pick.memoryGiB, downloadGB: 4.433927516,
                                       requiredModule: "qwen2_vl", defaultRepetitionPenalty: 1.05,
                                       files: Self.qariOCR2BFiles)
        case .altslateIndic:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "a163620cbcf9e97a8cbc07f84e4b8ee50c82b401",
                                       peakGB: pick.memoryGiB, downloadGB: 1.930288690,
                                       requiredModule: "paddleocr_vl", files: Self.altslateIndicFiles)
        case .bdrcTibetan:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "50506eb6d8ed8738df86b448f6f6cdc688de29ea",
                                       peakGB: pick.memoryGiB, downloadGB: 1.629281686,
                                       requiredModule: "paddleocr_vl", sequentialImageTokenPositions: true,
                                       files: Self.bdrcTibetanFiles)
        case .sinhalaPaliLightOn:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "53e40dc61ca1b322039605bd27c195b1554a9ef3",
                                       peakGB: pick.memoryGiB, downloadGB: 2.022801487,
                                       requiredModule: "mistral3", defaultRepetitionPenalty: 1.05,
                                       files: Self.sinhalaPaliFiles)
        case .banditHanja:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "576c6217c9a6363703dd49fdbfda934b6a663bbc",
                                       peakGB: pick.memoryGiB, downloadGB: 6.094373644,
                                       requiredModule: "dots_ocr", minPixels: 3136, maxPixels: 11_289_600,
                                       stopTokenIDs: [151_673], logitBias: ["151643": -100, "151672": -100],
                                       files: Self.banditHanjaFiles)
        case .krakenMannheim:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "7933463",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016441777,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "german_handwriting.mlmodel",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "german_handwriting.mlmodel": .init(
                                               bytes: 16_441_777,
                                               sha256: "b81a07b9dce15569258750d1c9e9cf48478e37c167d2330c1626afc80f22cb90",
                                               url: "https://zenodo.org/records/7933463/files/german_handwriting.mlmodel"
                                           ),
                                       ])
        case .krakenCATMuSMedieval:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "12743230",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016332989,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "catmus-medieval.mlmodel",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "catmus-medieval.mlmodel": .init(
                                               bytes: 16_332_989,
                                               sha256: "d1c1fd46af4003b8cf9b18c7049f93f48a8df07f2cbdf29c1d407affe9e251bd",
                                               url: "https://zenodo.org/records/12743230/files/catmus-medieval.mlmodel"
                                           ),
                                       ])
        case .krakenMcCATMuS:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "13788177",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016173802,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "McCATMuS_nfd_nofix_V1.mlmodel",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "McCATMuS_nfd_nofix_V1.mlmodel": .init(
                                               bytes: 16_173_802,
                                               sha256: "dfb911ba25fd11f93efc1b0c340957162981ecfdaac0ee1e26793d491f770244",
                                               url: "https://zenodo.org/records/13788177/files/McCATMuS_nfd_nofix_V1.mlmodel"
                                           ),
                                       ])
        case .krakenRevCity:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "19238205",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016156526,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "revcity_july_2025.mlmodel",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "revcity_july_2025.mlmodel": .init(
                                               bytes: 16_156_526,
                                               sha256: "b8553455110cc5b4ed871655ea3f1637030423c2a2b7c4c001b3b37a00c72f4b",
                                               url: "https://zenodo.org/records/19238205/files/revcity_july_2025.mlmodel"
                                           ),
                                       ])
        case .krakenBBAWGreek:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "15838142",
                                       peakGB: pick.memoryGiB, downloadGB: 0.020148129,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "greek_minuscule_s9-12_NFC.mlmodel",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "greek_minuscule_s9-12_NFC.mlmodel": .init(
                                               bytes: 20_148_129,
                                               sha256: "8bd7dbf64350fde6e87aef628e491bdcaa7a4403aafba7b713c40612bf982aef",
                                               url: "https://zenodo.org/records/15838142/files/greek_minuscule_s9-12_NFC.mlmodel"
                                           ),
                                       ])
        case .krakenMuharaf:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "14295489",
                                       peakGB: pick.memoryGiB, downloadGB: 0.020102158,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "muharaf_rec_best.mlmodel",
                                       krakenTextDirection: "horizontal-rl",
                                       files: [
                                           "muharaf_rec_best.mlmodel": .init(
                                               bytes: 20_102_158,
                                               sha256: "726052869fa5aaf253d906d1c228e87bf80203a0cdcc8c3de50873d2697df178",
                                               url: "https://zenodo.org/records/14295489/files/muharaf_rec_best.mlmodel"
                                           ),
                                       ])
        case .krakenOpenITIPersian:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "7051644",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016280254,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "persian_best.mlmodel",
                                       krakenTextDirection: "horizontal-rl",
                                       files: [
                                           "persian_best.mlmodel": .init(
                                               bytes: 16_280_254,
                                               sha256: "1125bed95e5e0a08f4645547842e58e4bb8e573ce8de0b893b60db3713df7876",
                                               url: "https://zenodo.org/records/7051644/files/persian_best.mlmodel"
                                           ),
                                       ])
        case .krakenOpenITIOttoman:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "7050342",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016282182,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "ottoman_best.mlmodel",
                                       krakenTextDirection: "horizontal-rl",
                                       files: [
                                           "ottoman_best.mlmodel": .init(
                                               bytes: 16_282_182,
                                               sha256: "1b60d34d758ed9cddd14289d708be8ce584e74a170d0db252eab1ab8cf48e93b",
                                               url: "https://zenodo.org/records/7050342/files/ottoman_best.mlmodel"
                                           ),
                                       ])
        case .krakenQoruyoSyriac:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "17406690-17406626",
                                       peakGB: pick.memoryGiB, downloadGB: 0.021283521,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "SyrEastSyr_01_18.mlmodel",
                                       krakenSegmenterFile: "syr_print_seg03_91.mlmodel",
                                       krakenTextDirection: "horizontal-rl",
                                       files: [
                                           "SyrEastSyr_01_18.mlmodel": .init(
                                               bytes: 16_233_075,
                                               sha256: "3830bc93ae963a07c767ce6b4648eeeab3c0e4b3b01f1b9afa98e65e3fd5fbce",
                                               url: "https://zenodo.org/records/17406690/files/SyrEastSyr_01_18.mlmodel"
                                           ),
                                           "syr_print_seg03_91.mlmodel": .init(
                                               bytes: 5_050_446,
                                               sha256: "e937f7cfa5eb2e839b52f34f9da1e6aefdd9511116ed5137bc0f6b6d13595d2a",
                                               url: "https://zenodo.org/records/17406626/files/syr_print_seg03_91.mlmodel"
                                           ),
                                       ])
        case .krakenMiDRASH:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "17931017",
                                       peakGB: pick.memoryGiB, downloadGB: 0.023012191,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "MiDRASH_Gen_01.mlmodel",
                                       krakenTextDirection: "horizontal-rl",
                                       files: [
                                           "MiDRASH_Gen_01.mlmodel": .init(
                                               bytes: 23_012_191,
                                               sha256: "cadfdc9b4f5953417bad47cde6bc25b4809211b8eb2697494f3bb40dd2bce841",
                                               url: "https://zenodo.org/records/17931017/files/MiDRASH_Gen_01.mlmodel"
                                           ),
                                       ])
        case .krakenBiblIA:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "5468286",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016079359,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "BiblIA_01.mlmodel",
                                       krakenTextDirection: "horizontal-rl",
                                       krakenVisualRTL: true,
                                       files: [
                                           "BiblIA_01.mlmodel": .init(
                                               bytes: 16_079_359,
                                               sha256: "bb48c481d8c46b41465920482e253dc990163405c584d24700cfb0d9b4ca9147",
                                               url: "https://zenodo.org/records/5468286/files/BiblIA_01.mlmodel"
                                           ),
                                       ])
        case .krakenOldCyrillic:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "7755483",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016327306,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "Cyr02full_best.mlmodel",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "Cyr02full_best.mlmodel": .init(
                                               bytes: 16_327_306,
                                               sha256: "b7f5093da27b559dde74556badc31e5ac9888c4e0075e4700e6f450f2bead690",
                                               url: "https://zenodo.org/records/7755483/files/Cyr02full_best.mlmodel"
                                           ),
                                       ])
        case .krakenSkoropis12:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "22933888",
                                       peakGB: pick.memoryGiB, downloadGB: 0.016413854,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "skoropis-12.mlmodel",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "skoropis-12.mlmodel": .init(
                                               bytes: 16_413_854,
                                               sha256: "9949ce30244d3ae8d98fce989498d0eb1a1100b85c641f2f7730bf21e152a852",
                                               url: "https://zenodo.org/records/22933888/files/skoropis-12.mlmodel"
                                           ),
                                       ])
        case .krakenPPOCRv6:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue, revision: "21788410",
                                       peakGB: pick.memoryGiB, downloadGB: 0.063779644,
                                       runtimeKind: .krakenCPU,
                                       krakenRecognizerFile: "medium.safetensors",
                                       krakenTextDirection: "horizontal-lr",
                                       files: [
                                           "medium.safetensors": .init(
                                               bytes: 63_779_644,
                                               sha256: "15313b51ace64cbfa81f8f6ef25ad64f04e5a6fb7f7823e67b107527bc081ac9",
                                               url: "https://zenodo.org/records/21788410/files/medium.safetensors"
                                           ),
                                       ])
        case .urduNastaliq:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "09159ffbbd0d5b0efb63d832651136ea8d6ee3fd",
                                       peakGB: pick.memoryGiB, downloadGB: 2.653822528,
                                       runtimeKind: .llamaGGUF,
                                       defaultRepetitionPenalty: 1.05,
                                       ggufModelFile: "urdu-ocr-2b-v3-Q8_0.gguf",
                                       ggufMMProjFile: "urdu-ocr-2b-v3-mmproj-f16.gguf",
                                       ggufContextSize: 4096,
                                       ggufMaxTokens: 2048,
                                       ggufGPULayers: 99,
                                       files: [
                                           "urdu-ocr-2b-v3-Q8_0.gguf": .init(
                                               bytes: 1_834_427_616,
                                               sha256: "569cf9a54485a02b8731d31aaddff625980c8d2d30217c66d5b0bdd97455802b",
                                               url: "https://huggingface.co/OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF/resolve/09159ffbbd0d5b0efb63d832651136ea8d6ee3fd/urdu-ocr-2b-v3-Q8_0.gguf"
                                           ),
                                           "urdu-ocr-2b-v3-mmproj-f16.gguf": .init(
                                               bytes: 819_394_912,
                                               sha256: "f282698dbe50a592029cdb1f5a7eace8894936891848aa978912c180c5d48249",
                                               url: "https://huggingface.co/OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF/resolve/09159ffbbd0d5b0efb63d832651136ea8d6ee3fd/urdu-ocr-2b-v3-mmproj-f16.gguf"
                                           ),
                                       ])
        case .honkokuOCR:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "b0bc83884980826b884a2cfde5ca4275b7d911db",
                                       peakGB: pick.memoryGiB, downloadGB: 0.289194196,
                                       runtimeKind: .onnx,
                                       onnxAdapter: "honkoku",
                                       onnxDetectorFile: "rtmdet-s-1280x1280.onnx",
                                       onnxEncoderFile: "encoder.fp16.onnx",
                                       onnxDecoderPrefillFile: "decoder_prefill.int8.onnx",
                                       onnxDecoderStepFile: "decoder_step.int8.onnx",
                                       onnxTokenizerFile: "tokenizer.json",
                                       files: [
                                           "rtmdet-s-1280x1280.onnx": .init(
                                               bytes: 40_188_733,
                                               sha256: "f46267754d406431f6e035f9e20b8552af8ff1ab5ca13bcac8f4b1abbd02090c",
                                               url: "https://huggingface.co/nakamura196/ndl-koten-ocr-web-models/resolve/b452414d2990316ba38e137988a0754410a21e21/rtmdet-s-1280x1280.onnx"
                                           ),
                                           "encoder.fp16.onnx": .init(
                                               bytes: 183_086_925,
                                               sha256: "a783edb25180a0aaf148b4561d4d742a403b3823a8de38d97f94f7c8567894f3",
                                               url: "https://huggingface.co/yuta1984/honkoku-ocr/resolve/b0bc83884980826b884a2cfde5ca4275b7d911db/onnx/encoder.fp16.onnx"
                                           ),
                                           "decoder_prefill.int8.onnx": .init(
                                               bytes: 34_286_083,
                                               sha256: "aadbd475d00052ed7a99fd51653fa8d218a5c382eaa089f9766cd9cb24333318",
                                               url: "https://huggingface.co/yuta1984/honkoku-ocr/resolve/b0bc83884980826b884a2cfde5ca4275b7d911db/onnx/decoder_prefill.int8.onnx"
                                           ),
                                           "decoder_step.int8.onnx": .init(
                                               bytes: 31_050_707,
                                               sha256: "2907b39c8de6041a0645b23a30c57bd9ea55a2d91ef9aa06b425102a069411f4",
                                               url: "https://huggingface.co/yuta1984/honkoku-ocr/resolve/b0bc83884980826b884a2cfde5ca4275b7d911db/onnx/decoder_step.int8.onnx"
                                           ),
                                           "tokenizer.json": .init(
                                               bytes: 581_748,
                                               sha256: "e001acaa6fa2acaec56bd26f79804d5b397b9e7a2d72ec95b36df68310b18ecc",
                                               url: "https://huggingface.co/yuta1984/honkoku-ocr/resolve/b0bc83884980826b884a2cfde5ca4275b7d911db/tokenizer.json"
                                           ),
                                       ])
        case .suryaFidelEthiopic:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "8aecf271d7083c5c4011c7399707036821eb84a8",
                                       peakGB: pick.memoryGiB, downloadGB: 1.018029788,
                                       runtimeKind: .onnx,
                                       installedGB: 1.094961749,
                                       stagingGB: 1.094961749,
                                       onnxAdapter: "surya",
                                       onnxLangs: ["am"],
                                       files: [
                                           "config.json": .init(
                                               bytes: 8_050,
                                               sha256: "4435ea166dba61e9fdbb4d1830d888d02682344e67344f4ecee67d931353778a",
                                               url: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic/resolve/8aecf271d7083c5c4011c7399707036821eb84a8/config.json"
                                           ),
                                           "generation_config.json": .init(
                                               bytes: 163,
                                               sha256: "cc4f27659eda15ee1ca5a62414d766af49611aa7ab765ee96c1afbd0482cee3e",
                                               url: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic/resolve/8aecf271d7083c5c4011c7399707036821eb84a8/generation_config.json"
                                           ),
                                           "preprocessor_config.json": .init(
                                               bytes: 556,
                                               sha256: "154d2e813295ce61f99c26237e05b6ee546acd22fd342fc52aafa1686f844e09",
                                               url: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic/resolve/8aecf271d7083c5c4011c7399707036821eb84a8/preprocessor_config.json"
                                           ),
                                           "tokenizer_config.json": .init(
                                               bytes: 25_580,
                                               sha256: "cad27f73063c484267efd1acea6ad4587a9dc4550e49db4c2c73a5c6fc8e3a0f",
                                               url: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic/resolve/8aecf271d7083c5c4011c7399707036821eb84a8/tokenizer_config.json"
                                           ),
                                           "special_tokens_map.json": .init(
                                               bytes: 3_084,
                                               sha256: "0e27e9eb707dae4988375eaea1128b0b05a87e51210a4fdcd325ba62182bde11",
                                               url: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic/resolve/8aecf271d7083c5c4011c7399707036821eb84a8/special_tokens_map.json"
                                           ),
                                           "added_tokens.json": .init(
                                               bytes: 3_018,
                                               sha256: "0004781309423057d33b9edf50d2669253d4347873ea33d4e7755cb866f23883",
                                               url: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic/resolve/8aecf271d7083c5c4011c7399707036821eb84a8/added_tokens.json"
                                           ),
                                           "model.safetensors": .init(
                                               bytes: 941_057_376,
                                               sha256: "a956383d53a8781429f15e489ed8a8bf605da5219f196460b17dc16542b9444f",
                                               url: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic/resolve/8aecf271d7083c5c4011c7399707036821eb84a8/model.safetensors"
                                           ),
                                           "det__config.json": .init(
                                               bytes: 856,
                                               sha256: "f83fc392a1c403879d724cf2d6481267f6c4642099d25e4b17c85536773715b3",
                                               url: "https://models.datalab.to/text_detection/2025_02_28/config.json"
                                           ),
                                           "det__preprocessor_config.json": .init(
                                               bytes: 373,
                                               sha256: "594344843fcd54db03240194c7677b5c459e78d349e68d4a89d7d91e4fa90587",
                                               url: "https://models.datalab.to/text_detection/2025_02_28/preprocessor_config.json"
                                           ),
                                           "det__model.safetensors": .init(
                                               bytes: 76_930_732,
                                               sha256: "1d555099f4fa4590b9ffab7866d308c1c2853f436bf68ab6953e76decc12e788",
                                               url: "https://models.datalab.to/text_detection/2025_02_28/model.safetensors"
                                           ),
                                       ])
        case .mangaOCR:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "4380edba990b959c508752350955350c1c80c31c",
                                       peakGB: pick.memoryGiB, downloadGB: 0.503250201,
                                       runtimeKind: .onnx,
                                       onnxAdapter: "manga-ocr",
                                       onnxDetectorFile: "rtmdet-s-1280x1280.onnx",
                                       files: [
                                           "rtmdet-s-1280x1280.onnx": .init(
                                               bytes: 40_188_733,
                                               sha256: "f46267754d406431f6e035f9e20b8552af8ff1ab5ca13bcac8f4b1abbd02090c",
                                               url: "https://huggingface.co/nakamura196/ndl-koten-ocr-web-models/resolve/b452414d2990316ba38e137988a0754410a21e21/rtmdet-s-1280x1280.onnx"
                                           ),
                                           "config.json": .init(
                                               bytes: 77_546,
                                               sha256: "8c0e395de8fa699daaac21aee33a4ba9bd1309cfbff03147813d2a025f39f349",
                                               url: "https://huggingface.co/mayocream/manga-ocr/resolve/4380edba990b959c508752350955350c1c80c31c/config.json"
                                           ),
                                           "preprocessor_config.json": .init(
                                               bytes: 228,
                                               sha256: "af4eb4d79cf61b47010fc0bc9352ee967579c417423b4917188d809b7e048948",
                                               url: "https://huggingface.co/mayocream/manga-ocr/resolve/4380edba990b959c508752350955350c1c80c31c/preprocessor_config.json"
                                           ),
                                           "tokenizer_config.json": .init(
                                               bytes: 486,
                                               sha256: "d775ad1deac162dc56b84e9b8638f95ed8a1f263d0f56f4f40834e26e205e266",
                                               url: "https://huggingface.co/mayocream/manga-ocr/resolve/4380edba990b959c508752350955350c1c80c31c/tokenizer_config.json"
                                           ),
                                           "special_tokens_map.json": .init(
                                               bytes: 112,
                                               sha256: "303df45a03609e4ead04bc3dc1536d0ab19b5358db685b6f3da123d05ec200e3",
                                               url: "https://huggingface.co/mayocream/manga-ocr/resolve/4380edba990b959c508752350955350c1c80c31c/special_tokens_map.json"
                                           ),
                                           "vocab.txt": .init(
                                               bytes: 24_072,
                                               sha256: "344fbb6b8bf18c57839e924e2c9365434697e0227fac00b88bb4899b78aa594d",
                                               url: "https://huggingface.co/mayocream/manga-ocr/resolve/4380edba990b959c508752350955350c1c80c31c/vocab.txt"
                                           ),
                                           "model.safetensors": .init(
                                               bytes: 462_959_024,
                                               sha256: "75cbff89aa1c03330b966b24867fd656a953a7df7e8f938a7a061d2b0eb4eb67",
                                               url: "https://huggingface.co/mayocream/manga-ocr/resolve/4380edba990b959c508752350955350c1c80c31c/model.safetensors"
                                           ),
                                       ])
        case .tesseractCalfaArmenian:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "4c3ce664973c91001cb2e8f8c3f5084d7183f2a2",
                                       peakGB: pick.memoryGiB, downloadGB: 0.003546877,
                                       runtimeKind: .tesseract,
                                       tesseractLang: "hye-calfa-n",
                                       tesseractPSM: 3,
                                       tesseractColumnOrder: "columns-ltr",
                                       files: [
                                           "hye-calfa-n.traineddata": .init(
                                               bytes: 3_546_877,
                                               sha256: "6528090c586a268bbde90c445b7a940cadd915097f4e08bb0f6951f89cd35474",
                                               url: "https://huggingface.co/calfa-ai/hye-tesseract/resolve/4c3ce664973c91001cb2e8f8c3f5084d7183f2a2/hye-calfa-n.traineddata"
                                           ),
                                       ])
        case .tesseractHebrew:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "e12c65a915945e4c28e237a9b52bc4a8f39a0cec",
                                       peakGB: pick.memoryGiB, downloadGB: 0.003704077,
                                       runtimeKind: .tesseract,
                                       tesseractLang: "heb",
                                       tesseractPSM: 3,
                                       tesseractColumnOrder: "columns-rtl",
                                       files: [
                                           "heb.traineddata": .init(
                                               bytes: 3_704_077,
                                               sha256: "dbaa827aea6bc21215638447f17783a1004987c2d0bf5573d111fee397abdae5",
                                               url: "https://raw.githubusercontent.com/tesseract-ocr/tessdata_best/e12c65a915945e4c28e237a9b52bc4a8f39a0cec/heb.traineddata"
                                           ),
                                       ])
        case .tesseractYiddish:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "e12c65a915945e4c28e237a9b52bc4a8f39a0cec",
                                       peakGB: pick.memoryGiB, downloadGB: 0.003278995,
                                       runtimeKind: .tesseract,
                                       tesseractLang: "yid",
                                       tesseractPSM: 3,
                                       tesseractColumnOrder: "columns-rtl",
                                       files: [
                                           "yid.traineddata": .init(
                                               bytes: 3_278_995,
                                               sha256: "086ec92aea9c7016c74b503c3d24906381e7e57cc3f487f12e1784eb2530ba94",
                                               url: "https://raw.githubusercontent.com/tesseract-ocr/tessdata_best/e12c65a915945e4c28e237a9b52bc4a8f39a0cec/yid.traineddata"
                                           ),
                                       ])
        case .tesseractJavanese:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "26c96cc9f9cacf96909b7b010a6f9aae95d4bc32",
                                       peakGB: pick.memoryGiB, downloadGB: 0.004819028,
                                       runtimeKind: .tesseract,
                                       tesseractLang: "jav1",
                                       tesseractPSM: 6,
                                       tesseractColumnOrder: "lines",
                                       tesseractScriptBlock: "A980-A9DF",
                                       files: [
                                           "jav1.traineddata": .init(
                                               bytes: 4_819_028,
                                               sha256: "52210573091c78d1a83454c385e6b5f69a3d2c660ed70e15debe896633a4be94",
                                               url: "https://raw.githubusercontent.com/Shreeshrii/tessdata_jav_java/26c96cc9f9cacf96909b7b010a6f9aae95d4bc32/tessdata_best/jav1.traineddata"
                                           ),
                                       ])
        case .tesseractIndonesian:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "e12c65a915945e4c28e237a9b52bc4a8f39a0cec",
                                       peakGB: pick.memoryGiB, downloadGB: 0.008253606,
                                       runtimeKind: .tesseract,
                                       tesseractLang: "ind",
                                       tesseractPSM: 3,
                                       tesseractColumnOrder: "columns-ltr",
                                       files: [
                                           "ind.traineddata": .init(
                                               bytes: 8_253_606,
                                               sha256: "1f6596041ffb4cd5094e5f98764db43cfde04edb8f02b988f90ebc1353ac73b8",
                                               url: "https://raw.githubusercontent.com/tesseract-ocr/tessdata_best/e12c65a915945e4c28e237a9b52bc4a8f39a0cec/ind.traineddata"
                                           ),
                                       ])
        case .tesseractLatin:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "e12c65a915945e4c28e237a9b52bc4a8f39a0cec",
                                       peakGB: pick.memoryGiB, downloadGB: 0.101402885,
                                       runtimeKind: .tesseract,
                                       tesseractLang: "Latin",
                                       tesseractPSM: 3,
                                       tesseractColumnOrder: "columns-ltr",
                                       tesseractDisableDawg: true,
                                       files: [
                                           "Latin.traineddata": .init(
                                               bytes: 101_402_885,
                                               sha256: "cf7216998bf7f363f18e3def04cc6b28ae954d2a5a3bdad09f743c9d3538ef35",
                                               url: "https://raw.githubusercontent.com/tesseract-ocr/tessdata_best/e12c65a915945e4c28e237a9b52bc4a8f39a0cec/script/Latin.traineddata"
                                           ),
                                       ])
        case .indraFull12:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "a04fa100e778192aa54d040a983983c6d3ee4ce5",
                                       peakGB: pick.memoryGiB, downloadGB: 0.114387760,
                                       runtimeKind: .indraCPU,
                                       files: Self.indraFull12Files)
        case .graniteDoclingV2:
            LocalModelSupervisor.Model(name: pick.name, repo: rawValue,
                                       revision: "893a0b601f59a2d0415f683236c02b69f99fd8c5",
                                       peakGB: pick.memoryGiB, downloadGB: 2.792138109,
                                       requiresCompactRuntime: true,
                                       requiredModule: "granite_docling",
                                       skipSpecialTokens: false,
                                       docLangConvert: true,
                                       files: Self.graniteDoclingV2Files)
        }
    }

    /// Pinned SHA-256 checksums for Granite Docling V2 2B MLX (`ibm-granite/granite-docling-v2-2b-mlx`,
    /// 8 runtime files, 2,792,138,109 bytes, Apache 2.0).
    private static let graniteDoclingV2Files: [String: LocalModelSupervisor.PinnedFile] = [
        "chat_template.jinja": .init(bytes: 588, sha256: "a4b0bf4348b014acca131da664d05b61e39d5dc8af980f1913846a57ccc6d289"),
        "config.json": .init(bytes: 2_590, sha256: "491d7f5c6a019fb7fd8e38892994e1fa7436450d68afa04c829b58735b978b95"),
        "generation_config.json": .init(bytes: 236, sha256: "5505d350f4d2e97546fa75b6e41f167eec6b68f72274af6e7456c6c5e583526a"),
        "model.safetensors": .init(bytes: 2_778_544_061, sha256: "67715245e9e615bfa8c39c401605cbc9d8a826f907d72eb82c107fe08066611b"),
        "model.safetensors.index.json": .init(bytes: 85_812, sha256: "82e078fa0bc934993300c3c88312cb63ab845829d447f9fae1e762a04990b4d1"),
        "processor_config.json": .init(bytes: 789, sha256: "b3a681c77881e9281d68d3e88f525f48242f2eec4cb311b73a4686507c1a5437"),
        "tokenizer.json": .init(bytes: 13_385_514, sha256: "15021f1dcf6a15acdd41da0894165be39af26e75ca96b0bcd9db9a444fa62461"),
        "tokenizer_config.json": .init(bytes: 118_519, sha256: "bd6d42822612120f084dfedaf9774a6ea66df8ad262e90ec3a0855c87cde56ca"),
    ]

    /// Pinned SHA-256 checksums for Full Indra 1.2 (`datalab-to/indra-ocr@v1.2.0`, 31 files, 114,387,760 bytes).
    /// User-initiated direct download only (never bundled) behind Modified OpenRAIL-M click-through.
    private static let indraFull12Files: [String: LocalModelSupervisor.PinnedFile] = [
        "LICENSE": .init(bytes: 14_744, sha256: "b6be9042dce439368b606444256cd97624a97c67dfae33957b87c3a0b461ae03"),
        "det.onnx": .init(bytes: 389_948, sha256: "f2bd4cba23e9c328cf7ec824634e423e191a2c6aacbbf35c62bd79dd70f62f59"),
        "hw.onnx": .init(bytes: 191_005, sha256: "a93343c37e5566669252b718145bc6419b359a3bc44c4e22121a12a6d76fec4a"),
        "lm.npz": .init(bytes: 15_375_436, sha256: "c5846a4fd7b56419a75d9555a8372fcacf922e88b7b5bf514658f16614f8b6de"),
        "lm_cjk.npz": .init(bytes: 18_955_160, sha256: "6d64f13f4f90f4e529bd63340c6df76238d007feaef2abb903d8cd28d92bc2f3"),
        "lm_world.npz": .init(bytes: 11_641_215, sha256: "34df5e74a2fcbb9cf5e7f360a559375ffa2e04d2d2943a42308c177bcb444d5d"),
        "math_accept.json": .init(bytes: 661, sha256: "6674eb765cd5dc67a3db7f2b61b50647e972e69395057f45440f8b17a953c2fb"),
        "math_dec_init.onnx": .init(bytes: 1_356_364, sha256: "1d371ab2da0010fab9f5bd9d305f0320d71f0770e483bcbe7e71e00704da878d"),
        "math_dec_step_kv.onnx": .init(bytes: 13_307_265, sha256: "7ea2499f0b85b53fe360db740b3489088672740fb28cee74ddff6aa4b2b058c4"),
        "math_enc.onnx": .init(bytes: 9_889_575, sha256: "579e79144546471c2a169a1578961c70800efd3716712fe7e79b3da67ca5a327"),
        "math_gate.json": .init(bytes: 332, sha256: "6ba44123d58d444004ccacf07f38814feb9acecaffb24eb7c1098a5c29744b24"),
        "math_meta.json": .init(bytes: 29_820, sha256: "bd444fc8ca287d9f46209c8186618d63f03ebd11268dd867c6e2774511fe8d35"),
        "math_span.json": .init(bytes: 6_116, sha256: "6b9e00d9c590e62cca0ca13e3bcf7be4438744af14df08ba93e74e2353856d62"),
        "math_span.onnx": .init(bytes: 281_670, sha256: "3a2cf3522a5b2328978e3960c1f3f3534bc277331413d1f669dac30470beb05d"),
        "math_span_img.json": .init(bytes: 84, sha256: "4ebc1eecc3faf4cd2c8804bb3a87a372e6619fb347482a2c868465cf5ded695e"),
        "math_span_img.onnx": .init(bytes: 538_375, sha256: "f53a6ee1450c746e8b7e26e8c50ce3ef8ee676be51891e0c1f107330b3bb85eb"),
        "mathcls.onnx": .init(bytes: 191_005, sha256: "faddb072a2fab660f800cee954c05799090ab023f8b121e9fab354b0bfbf48d2"),
        "meta.json": .init(bytes: 212_035, sha256: "8c28c6f0aeb81fa23b39ba4e5a89279a19755719fde5b948e0c8dacd71700115"),
        "order.onnx": .init(bytes: 3_025_760, sha256: "39e88629bca761896834379e33e65ffbf5a4b92bb937d60a73797cf8d23a7fc0"),
        "orient.onnx": .init(bytes: 371_802, sha256: "20eaf670f55a7cf9facfe1bdd6c7b8e40be75bbf4d48a3df43f66aa3bbd874fd"),
        "rec.onnx": .init(bytes: 5_040_846, sha256: "f70335cbbe4162130a414d6c360857f05b6380d4f9af5d8980685508be7bb0f7"),
        "rec_cjk.onnx": .init(bytes: 10_174_686, sha256: "e4703a817d413713089a078acbb2ba022dc20e6d688abfa1e2ff3a3bcb904f61"),
        "rec_hw.onnx": .init(bytes: 5_073_807, sha256: "727feec5fa3f0258e74194e55a6904b9d588a0943e79496b09db24602c9c489b"),
        "rec_rtl.onnx": .init(bytes: 4_811_378, sha256: "4e03410c5c8bc403597073b6f33c5f8e3bdcaa51094702ec36e6dfd7b599d267"),
        "rec_world.onnx": .init(bytes: 5_626_675, sha256: "050392e23392bee3bd40509689319f204372947d145d10ce4dd3026cf091d544"),
        "rotcls.onnx": .init(bytes: 58_060, sha256: "bcc035ac8b60696b1464e6c10d9eaa3e51a8f725617849dd3e1be00fd96c5bcd"),
        "script.onnx": .init(bytes: 191_630, sha256: "b6ce4e926e19c243faaf37bd46880398bf2cb4ae56a29e1177a3b017c1280e36"),
        "table_verify.json": .init(bytes: 6_407, sha256: "3aa1e21044109c17d46842f8306b68c4919e506840fa3a76ba071ca2c850edd9"),
        "tsr_refine.onnx": .init(bytes: 472_688, sha256: "742c4f35c44935f723e24ec0d41361b0ac7d8de72372c0812a9730356db34f8e"),
        "tsr_rel.onnx": .init(bytes: 5_632_014, sha256: "013cc764c34978cf762c59e1c774f643112b8afd7a3409a1ae840da0ff8f59fc"),
        "tsr_split.onnx": .init(bytes: 1_521_197, sha256: "1df1e71a0da41251d3da15f1e61b9426ab9b83454674e8a5f43ac1461d309454"),
    ]

    /// The shared software (uv, Python and mlx-vlm), measured: about 1.3 GB, once for every model.
    static let softwareGB = 1.3

    /// SHA256SUMS at the pinned BF16 conversion revision, limited to runtime files.
    private static let miniCPMFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "chat_template.jinja": .init(bytes: 7_698, sha256: "5ab57b7da5912d92dd9ab46a77b14964bd86a919bce9722eda0dfcc950620706"),
        "config.json": .init(bytes: 3_262, sha256: "0c1c7791d0db9e73b09b0d0758ce82d8ab5fc0909b743695d65b8a4f705dda2d"),
        "conversion.json": .init(bytes: 435, sha256: "c1dcc26be9a21005a2653de1b3cf49187a2ed9d12069e7ed64a3cb2dd28dbbb4"),
        "generation_config.json": .init(bytes: 186, sha256: "b648cbc1b915542198fbfd98657705ebef2c354204ed4706cb859efefb90ce00"),
        "model.safetensors": .init(bytes: 2_601_072_861, sha256: "a8a8a3cfc3fc1ef2eebe5ceb456cbfe45d9b04bbb6395ab7f64f375fcf0520ff"),
        "model.safetensors.index.json": .init(bytes: 65_304, sha256: "7b66e3d82eeeab9b2da6f7db33b7a58d8a886e24c312ebc7da02bb24ee21926d"),
        "preprocessor_config.json": .init(bytes: 374, sha256: "ace5e0b55828c4f2f7ca8bddc2ef378dc5e8033aedffe927fb0c19c8ceed9002"),
        "processor_config.json": .init(bytes: 1_049, sha256: "6ba5c8a09416302f846f7b5d4c5535c4344a02ef5c016b499703284a27373e22"),
        "tokenizer.json": .init(bytes: 19_993_565, sha256: "6269eb38f25c20c0f2ba676577f2e5603f79eab3be573dfdaa727ca6eeb5522d"),
        "tokenizer_config.json": .init(bytes: 1_201, sha256: "7f534ec298b3213a633776ad7f3375a949598ca204dc4938bf52267eedfba6b8"),
        "video_preprocessor_config.json": .init(bytes: 340, sha256: "e64a82b0663a284c1bc27ede70d1fe51f1e60628b6df725a581e5609f1432153"),
    ]

    /// Pinned runtime files at `stanford-oval/churro-3B@ca2150ea465d5a3d67818c50e234b9422619c75d`.
    private static let churro3BFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "LICENSE": .init(bytes: 7_387, sha256: "b5c0e5cf74cf51af1ecbc4af597cfcd13fd9925611838884a681070838a14a50"),
        "added_tokens.json": .init(bytes: 605, sha256: "58b54bbe36fc752f79a24a271ef66a0a0830054b4dfad94bde757d851968060b"),
        "chat_template.json": .init(bytes: 1_049, sha256: "94174d7176c52a7192f96fc34eb2cf23c7c2059d63cdbfadca1586ba89731fb7"),
        "config.json": .init(bytes: 1_489, sha256: "01013e158ab7f6b1edb02783dabcec35739085e653a4601886b83f6c8f0e03dd"),
        "generation_config.json": .init(bytes: 260, sha256: "90e92cbc8634d6f5b1cb1ae58a3c48724a1ce1f11f8b7aecb5b9b3fd5d5a06bf"),
        "merges.txt": .init(bytes: 1_671_853, sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        "model-00001-of-00002.safetensors": .init(bytes: 4_997_750_760, sha256: "e2841a6d79d847b123e125c3128cbfcf8cb9ed95ff9398e23361f6299482ec2a"),
        "model-00002-of-00002.safetensors": .init(bytes: 2_511_587_184, sha256: "03129b299615ba7beecbe6e352f17d53bd2ad2e428e1b8fbd08031af07bbef35"),
        "model.safetensors.index.json": .init(bytes: 65_448, sha256: "eafcf7eb80f0e63f73ef902b792726372d9a5ac90f7c724898006882705360da"),
        "preprocessor_config.json": .init(bytes: 793, sha256: "20a94dc2abc27a53422220b7c951892f3bf3e73ebcff56fb75080820b3836367"),
        "special_tokens_map.json": .init(bytes: 613, sha256: "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
        "tokenizer.json": .init(bytes: 11_422_064, sha256: "ba0c439f7be467bf47d12a7e6f9adc6116201056fc60c67f431c679b7c16afc8"),
        "tokenizer_config.json": .init(bytes: 4_904, sha256: "6af9d7650bd290792021b04092c3e0321b9681f35c844ca2c2452a39d046af9d"),
        "video_preprocessor_config.json": .init(bytes: 990, sha256: "992ac059269fd032c197ea295c9cf987f27c26eb4418231f206204ce939f932c"),
        "vocab.json": .init(bytes: 2_776_833, sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
    ]

    /// The native MLX reader needs only these pinned data files from the upstream merged checkpoint.
    private static let ememIndicFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "added_tokens.json": .init(bytes: 25_381, sha256: "f59f889088e0fe21c523e7cf121bb6dca3b0bb148cb7159fbb4572c74dfc5644"),
        "chat_template.jinja": .init(bytes: 1_474, sha256: "2f27812dab7f333e471884e0c803d807f11953d5453140dfb1aaba234f872bc8"),
        "config.json": .init(bytes: 2_059, sha256: "ce7f4565f8b1db78532ad5d1b9ebe55c2139d49bd4cb04778b580a08a598f171"),
        "generation_config.json": .init(bytes: 133, sha256: "a6701d78ab3b4d972307cdec3b69d4c13f46e0d5140514f50ab7d84259324b94"),
        "model.safetensors": .init(bytes: 1_917_255_968, sha256: "9bf4776a55b4f2d7fc2f5c1fd0721ad6c6101dc40c253dfdb21a06b8cfe3a0ad"),
        "preprocessor_config.json": .init(bytes: 641, sha256: "111872ab1e8bb7fd040ac5087bfced7ab8f011f02139b088cba294964c3b1d0e"),
        "processor_config.json": .init(bytes: 137, sha256: "1568858960a9760c54431dae693a6152e601ff55cdf6d2eab97a4a99958faea0"),
        "special_tokens_map.json": .init(bytes: 1_151, sha256: "d3a125c03103deb2acaf7730791bdbbf196f620e5a2213b664511ff9b4b25bab"),
        "tokenizer.json": .init(bytes: 11_189_060, sha256: "c8a215a59183d0d0781adc33bacd3ce6162716f7fd568fb30234a74d69803a7d"),
        "tokenizer.model": .init(bytes: 1_614_363, sha256: "34ef7db83df785924fb83d7b887b6e822a031c56e15cff40aaf9b982988180df"),
        "tokenizer_config.json": .init(bytes: 186_947, sha256: "1f979337347cc0cb72a6282d8a23ed183539aa81a87a906f022aee2bab83c7c5"),
    ]

    /// Pinned runtime files at `mlx-community/PaddleOCR-VL-1.8-8bit@4c7db27f2445ca044fd9fca33096ad1e1733e166` (1.100170041 GB).
    private static let paddle18Files: [String: LocalModelSupervisor.PinnedFile] = [
        "LICENSE": .init(bytes: 11_376, sha256: "b8c4d7deccd236af023af1c88c4d4e8f0fc2f41914e0fb23a3ec9678fb5a8456"),
        "added_tokens.json": .init(bytes: 25_435, sha256: "d6c4f5455c5a5f4fe27fc12fcb48e1823829ace3cf43c64fd9f08199e0c91a73"),
        "chat_template.jinja": .init(bytes: 1_474, sha256: "2f27812dab7f333e471884e0c803d807f11953d5453140dfb1aaba234f872bc8"),
        "config.json": .init(bytes: 2_701, sha256: "63d6979def77caac26a6cbf9798764d06a534878723c8e84681dbeb29a520cc5"),
        "generation_config.json": .init(bytes: 133, sha256: "f688e88f7f102d267e2d4b774b521f019f92ad279ad4b9cfbf7d1fd9f6abd28c"),
        "model.safetensors": .init(bytes: 1_088_866_630, sha256: "c20ee2be998256854822389cc1e0876b9e316b7df058197ee49de44cc03535e1"),
        "model.safetensors.index.json": .init(bytes: 69_880, sha256: "6b27d4a81b0461e6d65431072ad6d617d83c95213de7ba9684abf1e79c2fe095"),
        "preprocessor_config.json": .init(bytes: 641, sha256: "111872ab1e8bb7fd040ac5087bfced7ab8f011f02139b088cba294964c3b1d0e"),
        "processor_config.json": .init(bytes: 609, sha256: "37e0b148483ccbd862ec95e5a4ccd9d5a6a8e79e8b49db95eeefcb94fcb436e2"),
        "special_tokens_map.json": .init(bytes: 1_152, sha256: "215bf3a1b155fafe3497f8790bedf280af92d29c2f0286c2f87a5c78baff8f7c"),
        "tokenizer.json": .init(bytes: 11_189_060, sha256: "c8a215a59183d0d0781adc33bacd3ce6162716f7fd568fb30234a74d69803a7d"),
        "tokenizer_config.json": .init(bytes: 950, sha256: "166973d1c25b8362213b2c8959327308bb9f013e884ee50ebf268c34ab15120e"),
    ]

    /// Pinned runtime files at `SeerRay-Lab/Xiaomi-OCR-0@ff990be318c4c68f7e621dd690231200f47e48c4` (1.766940039 GB).
    private static let xiaomiOCR0Files: [String: LocalModelSupervisor.PinnedFile] = [
        "chat_template.jinja": .init(bytes: 7_755, sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        "config.json": .init(bytes: 2_747, sha256: "2eb95982069a24336fe66b3a0869ea5a711aba7566787d4a599654907ecc070c"),
        "model.safetensors": .init(bytes: 1_746_937_856, sha256: "d4551e9f6127ac9e35cff7b4f7a72a90410e03e6c8676a36f0e2b7eaeb5d5348"),
        "processor_config.json": .init(bytes: 1_191, sha256: "d89ef49ce9cd37fbf510158e13c1ef063d9286411c1ec9049932dbe0487143b1"),
        "tokenizer.json": .init(bytes: 19_989_325, sha256: "06b9509352d2af50381ab2247e083b80d32d5c0aba91c272ca9ff729b6a0e523"),
        "tokenizer_config.json": .init(bytes: 1_165, sha256: "792fa3f0cb88b111e54ef3134c873531008c4df471d108da17903426e308aa7b"),
    ]

    /// Pinned runtime files at `NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct@dabe11e3990176858b26eacfef3ee16fff1d5970` (4.433927516 GB).
    private static let qariOCR2BFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "added_tokens.json": .init(bytes: 392, sha256: "7fa54985b58718a8fdb4f4d97484c4bd908db114847675e4bf3afe3e1d5d7bd4"),
        "chat_template.json": .init(bytes: 1_049, sha256: "94174d7176c52a7192f96fc34eb2cf23c7c2059d63cdbfadca1586ba89731fb7"),
        "config.json": .init(bytes: 1_171, sha256: "d6a99cdecd5eac99cff77545a515e8ad3462a58fab6b9532be6892cfe2f32944"),
        "generation_config.json": .init(bytes: 215, sha256: "4b0f3bea71ca65668bc7e65dc0def040af20b3e7f0991c940eb8149ac3139a7c"),
        "merges.txt": .init(bytes: 1_671_853, sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        "model.safetensors": .init(bytes: 4_418_050_120, sha256: "45122cde2b1899960d4517b093199858c44f48955155f820bd408b9e81ea684a"),
        "preprocessor_config.json": .init(bytes: 572, sha256: "29d27c703e5186231bc2ca07a876738a9f67ef5cb300ea2f72cf4048170d090d"),
        "special_tokens_map.json": .init(bytes: 613, sha256: "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
        "tokenizer.json": .init(bytes: 11_420_371, sha256: "091aa7594dc2fcfbfa06b9e3c22a5f0562ac14f30375c13af7309407a0e67b8a"),
        "tokenizer_config.json": .init(bytes: 4_327, sha256: "2cd4a50de05e1e2a916d04cb62522216d5a3af31bec65dbea96806d75f4b4b16"),
        "vocab.json": .init(bytes: 2_776_833, sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
    ]

    /// Pinned runtime files at `altslate/indic-ocr-0.9b@a163620cbcf9e97a8cbc07f84e4b8ee50c82b401` (1.93028869 GB).
    private static let altslateIndicFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "LICENSE": .init(bytes: 11_376, sha256: "b8c4d7deccd236af023af1c88c4d4e8f0fc2f41914e0fb23a3ec9678fb5a8456"),
        "added_tokens.json": .init(bytes: 25_381, sha256: "f59f889088e0fe21c523e7cf121bb6dca3b0bb148cb7159fbb4572c74dfc5644"),
        "chat_template.jinja": .init(bytes: 1_474, sha256: "2f27812dab7f333e471884e0c803d807f11953d5453140dfb1aaba234f872bc8"),
        "config.json": .init(bytes: 2_059, sha256: "ce7f4565f8b1db78532ad5d1b9ebe55c2139d49bd4cb04778b580a08a598f171"),
        "generation_config.json": .init(bytes: 133, sha256: "a6701d78ab3b4d972307cdec3b69d4c13f46e0d5140514f50ab7d84259324b94"),
        "model.safetensors": .init(bytes: 1_917_255_968, sha256: "9702f7d51a86b3f33baba2252905d803030f3adb269c09fd108c31e9eef73bed"),
        "preprocessor_config.json": .init(bytes: 641, sha256: "111872ab1e8bb7fd040ac5087bfced7ab8f011f02139b088cba294964c3b1d0e"),
        "processor_config.json": .init(bytes: 137, sha256: "1568858960a9760c54431dae693a6152e601ff55cdf6d2eab97a4a99958faea0"),
        "special_tokens_map.json": .init(bytes: 1_151, sha256: "d3a125c03103deb2acaf7730791bdbbf196f620e5a2213b664511ff9b4b25bab"),
        "tokenizer.json": .init(bytes: 11_189_060, sha256: "c8a215a59183d0d0781adc33bacd3ce6162716f7fd568fb30234a74d69803a7d"),
        "tokenizer.model": .init(bytes: 1_614_363, sha256: "34ef7db83df785924fb83d7b887b6e822a031c56e15cff40aaf9b982988180df"),
        "tokenizer_config.json": .init(bytes: 186_947, sha256: "1f979337347cc0cb72a6282d8a23ed183539aa81a87a906f022aee2bab83c7c5"),
    ]

    /// Pinned runtime files at `BDRC/tibetan-ocr@50506eb6d8ed8738df86b448f6f6cdc688de29ea` (1.629281686 GB).
    private static let bdrcTibetanFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "chat_template.jinja": .init(bytes: 1_474, sha256: "2f27812dab7f333e471884e0c803d807f11953d5453140dfb1aaba234f872bc8"),
        "config.json": .init(bytes: 2_061, sha256: "1a138082c39a89ef40f949f38ca81c679c27cba5a2fbfc6299fe23655a3380ff"),
        "generation_config.json": .init(bytes: 133, sha256: "58683ad5b639852b47bf5adae1f9918fd5036ece3a31d27adfdf4e6c502cfff9"),
        "model.safetensors": .init(bytes: 1_628_770_560, sha256: "2a698bc88308b27656c808c87c33778feb3873c54ebf4bf334f9e17185532514"),
        "processor_config.json": .init(bytes: 747, sha256: "b002669d1e2797ad4189241b769e95f66fe71bdea4a74b820248e671dd773234"),
        "tokenizer.json": .init(bytes: 427_163, sha256: "b43d267313973a979b4c07e740395a3c11d7aab21d52e5bf05be111af855249f"),
        "tokenizer.model": .init(bytes: 59_509, sha256: "3f9f0fb64c94b09e89e9664c154c94dab86b447d1118b8dc3da64d6e00506558"),
        "tokenizer_config.json": .init(bytes: 20_039, sha256: "540391eb757839b6009acfdf0b4842a2cd56a12ac45a00cbb19bdf68d9fff6f1"),
    ]

    /// Pinned runtime files at `pathnirvana/sinhala-pali-ocr-lightonocr-1b@53e40dc61ca1b322039605bd27c195b1554a9ef3` (2.022801487 GB).
    private static let sinhalaPaliFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "added_tokens.json": .init(bytes: 707, sha256: "c0284b582e14987fbd3d5a2cb2bd139084371ed9acbae488829a1c900833c680"),
        "chat_template.jinja": .init(bytes: 720, sha256: "0942a43ee0ba48a608814e0b40ac9cb70bcc29ea72f19c84b1bf2597f05aa2bd"),
        "config.json": .init(bytes: 2_363, sha256: "43b62f9ec0a7207f67fd032f7ef9719fa8b6b44d7b3cf20fbc2346329493ff3a"),
        "generation_config.json": .init(bytes: 181, sha256: "07841a32891d6fbf1a3ff7bb814c20cd8bded9d96fdb7157cc440179106d2170"),
        "model.safetensors": .init(bytes: 2_011_367_496, sha256: "a8793896182ff16f4a8e7f2a475ec1483466a2ecf5b9f88d73796ea0cd9481d8"),
        "processor_config.json": .init(bytes: 1_023, sha256: "5292a61a089835ec6884836e3896bba1fc571c60df872e3ca9eb45bd3288910d"),
        "special_tokens_map.json": .init(bytes: 613, sha256: "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
        "tokenizer.json": .init(bytes: 11_422_822, sha256: "f54b55fa0c3aba0c91ce09ea79ae4e62da24e2a1a630f96c4bae34aba25e234a"),
        "tokenizer_config.json": .init(bytes: 5_562, sha256: "31f5876fbfe2bba0d931d540b84f4ffa03eb7c364d31858c38d1bf2c2fff97f3"),
    ]

    /// Pinned runtime files at `dhchoi/bandit-ocr@576c6217c9a6363703dd49fdbfda934b6a663bbc` (6.094373644 GB).
    private static let banditHanjaFiles: [String: LocalModelSupervisor.PinnedFile] = [
        "added_tokens.json": .init(bytes: 1_211, sha256: "a39f5c220cae459aeab35a1ba37c663783861634815d98d4fe89940e1a1a5cb8"),
        "chat_template.json": .init(bytes: 1_146, sha256: "ea9d40a496f46d2f49636f02f9d1db1ee073d51df79a2873c92bec63d22d9263"),
        "config.json": .init(bytes: 1_444, sha256: "7eb8825c631a94f6af3ab9fd97dde06bfcd30bfb5d83ed2b455c23ffd81255c5"),
        "generation_config.json": .init(bytes: 88, sha256: "0e91c7a59d8737d25607b173f32f8bc9e0cc84813e7bab23debde725972ec253"),
        "merges.txt": .init(bytes: 1_671_853, sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        "model-00001-of-00002.safetensors": .init(bytes: 4_988_290_528, sha256: "22ac12fb012ef3d00623d5b00a9d7de2b3ec6fd8372051c1a1fde31b66fac075"),
        "model-00002-of-00002.safetensors": .init(bytes: 1_090_141_200, sha256: "45fc7d29b269d12feb648ab8ba489a74191b8b9d0019c32cc4b4e3c577f16b8e"),
        "model.safetensors.index.json": .init(bytes: 52_251, sha256: "d6964efa1c1486d09e717b870cea376d97072f57c1dacf299b858faf11d5e0f0"),
        "preprocessor_config.json": .init(bytes: 650, sha256: "456ddabb36db4c3a4ea3f06cd01daa07d1151b51afa993cfefd650e3dc458b20"),
        "processor_config.json": .init(bytes: 122, sha256: "61f0bc54a751bdb41d01fe499997ac803c7f3af7ea9de16e0ed8458eaee07ed3"),
        "special_tokens_map.json": .init(bytes: 608, sha256: "4e52afb97b2caf04d89437f08f41146314c0f1a6228178479e5b3021426d2a1f"),
        "tokenizer.json": .init(bytes: 11_426_251, sha256: "904d81ff0cfa066dbc0b6a21e10ded6ebb7c2d8df14100d851f90bb7878bd5de"),
        "tokenizer_config.json": .init(bytes: 9_459, sha256: "444ca6032a156f548251c270308a978fda1d55fa4abbb22d611844f409020ead"),
        "vocab.json": .init(bytes: 2_776_833, sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
    ]

    static let miniCPMTermsURL = URL(string: "https://huggingface.co/openbmb/MiniCPM-OCR-1.0#license")!
    static let churro3BTermsURL = URL(string: "https://huggingface.co/stanford-oval/churro-3B/blob/ca2150ea465d5a3d67818c50e234b9422619c75d/LICENSE")!

    var license: ManagedModelLicense {
        switch self {
        case .churro3B:
            ManagedModelLicense(
                category: .qwenResearch,
                termsURL: Self.churro3BTermsURL,
                notice: "CHURRO-3B is licensed under the Qwen Research License for non-commercial and research use only. "
                    + "Weights download directly from stanford-oval/churro-3B on Hugging Face (7.53 GB) and convert on this Mac to 4.63 GB 8-bit MLX.",
                caveat: "Trained on CHURRO-DS across many historical archives; strong scores on overlapping sources may reflect training exposure rather than verified out-of-distribution transfer. Best for historical print and manuscripts."
            )
        case .ememIndic:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/ememdev/emem-indic-ocr-v1/tree/9d5592ce6e4abfd0537504f4caa942824fe08e3f")!,
                notice: "Apache 2.0 weights from Vortx AI Private Limited (emem.dev), derived from altslate Indic OCR and PaddleOCR-VL.",
                caveat: "Try on Kannada and Gurmukhi-script print. Exact training overlap is unknown. Transfer to other collections is unverified. Tamil–English and Odia performed poorly."
            )
        case .miniCPMOCR:
            ManagedModelLicense(
                category: .apache2,
                termsURL: Self.miniCPMTermsURL,
                notice: "OpenBMB Apache 2.0 weights. MLX conversion by Nativ.",
                caveat: "Manual choice for printed or typed pages. Primarily reads English and Chinese."
            )
        case .paddleOCR_VL18:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/mlx-community/PaddleOCR-VL-1.8-8bit/blob/4c7db27f2445ca044fd9fca33096ad1e1733e166/LICENSE")!,
                notice: "PaddlePaddle Apache 2.0 weights (8-bit MLX conversion by mlx-community).",
                caveat: "Compact print and multilingual reader. Prone to repetition loops on dense whole-page newspapers; exact public-page training overlap is unknown."
            )
        case .xiaomiOCR0:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/SeerRay-Lab/Xiaomi-OCR-0")!,
                notice: "SeerRay-Lab Apache 2.0 weights (BF16 on Apple silicon).",
                caveat: "Fast print and Markdown reader. Prompt intentionally omits page headers and footers and reflows line breaks."
            )
        case .qariOCR2B:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct")!,
                notice: "NAMAA-Space Apache 2.0 weights (Qwen2-VL 2B Arabic OCR).",
                caveat: "Arabic print and historical specialist (loop-guarded). Training sources are incompletely documented; exact overlap with historical Arabic collections is unknown."
            )
        case .altslateIndic:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/altslate/indic-ocr-0.9b/blob/a163620cbcf9e97a8cbc07f84e4b8ee50c82b401/LICENSE")!,
                notice: "altslate Apache 2.0 weights derived from PaddleOCR-VL.",
                caveat: "Measured on Bengali, Gujarati, Telugu, Tamil, Marathi, Hindi, and Malayalam print (use emem Indic OCR for Kannada and Gurmukhi). Trained on modern printed Indic corpora including Wikisource; exact edition overlap is unknown. Mixed Tamil–English pages scored lower."
            )
        case .bdrcTibetan:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/BDRC/tibetan-ocr")!,
                notice: "Buddhist Digital Resource Center (BDRC) Apache 2.0 weights (PaddleOCR-VL Tibetan).",
                caveat: "Trained on BDRC/ALL-BDRC-alignments; strong scores on BDRC pecha and manuscripts reflect same-publisher domain exposure. Transfer to modern Tibetan newspapers is unverified."
            )
        case .sinhalaPaliLightOn:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/pathnirvana/sinhala-pali-ocr-lightonocr-1b")!,
                notice: "Path Nirvana Foundation Apache 2.0 weights (LightOnOCR 1B BF16).",
                caveat: "Trained on Sinhala-script Pali prints and Sri Lankan legislative acts; same-source exposure applies to those families. Runs in native BF16 on Apple silicon with loop guard."
            )
        case .banditHanja:
            ManagedModelLicense(
                category: .mit,
                termsURL: URL(string: "https://huggingface.co/dhchoi/bandit-ocr")!,
                notice: "dhchoi MIT-licensed merged fine-tune of dots.mocr (upstream MIT terms apply).",
                caveat: "Trained on Joseon Sillok and AI Hub historical Korean/Hanja woodblock prints and manuscripts; overlap applies to those sources. Best for vertical Hanja columns; modern Hangul prose scored lower."
            )
        case .krakenMannheim:
            ManagedModelLicense(
                category: .ccBySA,
                termsURL: URL(string: "https://zenodo.org/records/7933463")!,
                notice: "UB Mannheim CC BY-SA 4.0 Kraken HTR weights (Zenodo 7933463).",
                caveat: "Transfer-verified on 16th–19th c. German Kurrent hands (72.6% NES on L6). No benchmark source in published training list."
            )
        case .krakenCATMuSMedieval:
            ManagedModelLicense(
                category: .ccBy,
                termsURL: URL(string: "https://zenodo.org/records/12743230")!,
                notice: "CATMuS Medieval 1.5.0 CC BY 4.0 Kraken HTR weights (Zenodo 12743230).",
                caveat: "Transfer-verified on Iberian archival hands (65.6% NES on L5); lower on dense medieval Latin charters (38.7% NES on L7)."
            )
        case .krakenMcCATMuS:
            ManagedModelLicense(
                category: .ccBy,
                termsURL: URL(string: "https://zenodo.org/records/13788177")!,
                notice: "McCATMuS V1 CC BY 4.0 Kraken HTR weights (Zenodo 13788177).",
                caveat: "Trained on 22 European historical datasets (16th–21st c.); exact overlap with specific archival collections is unknown."
            )
        case .krakenRevCity:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://zenodo.org/records/19238205")!,
                notice: "American Philosophical Society Apache 2.0 Kraken HTR weights (Zenodo 19238205).",
                caveat: "Trained on the Revolutionary City 18th-century English corpus (APS/HSP/LCP); same-source overlap applies to RevCity collections."
            )
        case .krakenBBAWGreek:
            ManagedModelLicense(
                category: .ccBySA,
                termsURL: URL(string: "https://zenodo.org/records/15838142")!,
                notice: "BBAW Patristic Text Archive CC BY-SA 4.0 Kraken HTR weights (Zenodo 15838142).",
                caveat: "Trained on 9th–12th c. Greek minuscule manuscripts (unpublished training list); exact overlap with benchmark Greek sources is unknown."
            )
        case .krakenMuharaf:
            ManagedModelLicense(
                category: .ccBy,
                termsURL: URL(string: "https://zenodo.org/records/14295489")!,
                notice: "Muharaf Corpus CC BY 4.0 Kraken HTR weights (Zenodo 14295489).",
                caveat: "Trained on the Muharaf Levantine Arabic handwriting corpus; source overlap applies to Muharaf collections and out-of-distribution transfer is unverified."
            )
        case .krakenOpenITIPersian:
            ManagedModelLicense(
                category: .cc0,
                termsURL: URL(string: "https://zenodo.org/records/7051644")!,
                notice: "OpenITI Corpus CC0 1.0 Kraken printed Persian weights (Zenodo 7051644).",
                caveat: "Trained on OpenITI printed Persian books; transfer to degraded lithographs or Nasta'liq manuscripts is unverified."
            )
        case .krakenOpenITIOttoman:
            ManagedModelLicense(
                category: .cc0,
                termsURL: URL(string: "https://zenodo.org/records/7050342")!,
                notice: "OpenITI Corpus CC0 1.0 Kraken printed Ottoman Turkish weights (Zenodo 7050342).",
                caveat: "Trained on OpenITI printed Ottoman Turkish books; transfer to handwritten Ottoman rik'a is unverified."
            )
        case .krakenQoruyoSyriac:
            ManagedModelLicense(
                category: .ccBy,
                termsURL: URL(string: "https://zenodo.org/records/17406690")!,
                notice: "Beth Mardutho Qoruyo CC BY 4.0 Eastern Syriac print recognizer (Zenodo 17406690) and companion segmenter (Zenodo 17406626).",
                caveat: "Built for printed Eastern Syriac; transfer to Western/Serto print or manuscripts is unverified."
            )
        case .krakenMiDRASH:
            ManagedModelLicense(
                category: .ccByNCSA,
                termsURL: URL(string: "https://zenodo.org/records/17931017")!,
                notice: "MiDRASH Geniza 01 is licensed under CC BY-NC-SA 4.0 for non-commercial use only (Zenodo 17931017).",
                caveat: "Trained on Cairo Geniza medieval Hebrew and Judaeo-Arabic documentary hands; source overlap applies to Geniza collections."
            )
        case .krakenBiblIA:
            ManagedModelLicense(
                category: .ccBySA,
                termsURL: URL(string: "https://zenodo.org/records/5468286")!,
                notice: "BiblIA 01 CC BY-SA 4.0 Kraken medieval Hebrew weights (Zenodo 5468286).",
                caveat: "Trained on the BiblIA medieval Hebrew bookhand corpus (source overlap applies); visual-order lines are reversed to logical Unicode order."
            )
        case .krakenOldCyrillic:
            ManagedModelLicense(
                category: .ccBy2,
                termsURL: URL(string: "https://zenodo.org/records/7755483")!,
                notice: "Old Cyrillic Uncial/Semi-Uncial CC BY 2.0 Kraken weights (Zenodo 7755483).",
                caveat: "Trained on Church Slavonic uncial and semi-uncial manuscripts (11th–16th c.); source overlap applies to named training codices."
            )
        case .krakenSkoropis12:
            ManagedModelLicense(
                category: .ccBy,
                termsURL: URL(string: "https://zenodo.org/records/22933888")!,
                notice: "skoropis-12 CC BY 4.0 Kraken 17th–18th c. Muscovite cursive weights (Zenodo 22933888).",
                caveat: "Specialized for 1620–1720 Russian chancery skoropis; transfer to modern Cyrillic print or later cursive is unverified."
            )
        case .krakenPPOCRv6:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://zenodo.org/records/21788410")!,
                notice: "Benjamin Kiessling Apache 2.0 Kraken port of PP-OCRv6 medium (Zenodo 21788410).",
                caveat: "Multilingual CTC recognizer (Latin, Cyrillic, Greek, Arabic, Hebrew; 0 Ethiopic pages — Ethiopic PP-OCRv6 is separate Zenodo 22757232). Training list includes Königsfelden, German Kurrent, OCR-D, EPARCHOS, and Muharaf."
            )
        case .urduNastaliq:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF")!,
                notice: "OmgItsAmmer Apache 2.0 Qwen3-VL-2B Urdu Nastaliq fine-tune (Q8_0 GGUF + mmproj-f16 via llama.cpp).",
                caveat: "Trained on Rekhta, UNB, UrduDoc, PuristanLabs1/urdu-ocr-1M, qaari-0.1-ocr-urdu-news, and OUHD-L handwriting; check publication overlap. Pinned to Q8_0 (Mac parity with Colab PEFT on N10 historical Nastaliq print, preserving logical RTL order)."
            )
        case .honkokuOCR:
            ManagedModelLicense(
                category: .ccBySA,
                termsURL: URL(string: "https://huggingface.co/yuta1984/honkoku-ocr")!,
                notice: "yuta1984/honkoku-ocr (CC BY-SA 4.0) paired with NDL Koten OCR-Lite RTMDet-S line detector (CC BY 4.0).",
                caveat: "Trained on Minna de Honkoku kuzushiji transcriptions (yuta1984/honkoku-data); E13 shares Minna de Honkoku provenance so audit work IDs before treating E13 scores as strictly disjoint. Preserves vertical right-to-left column reading order."
            )
        case .suryaFidelEthiopic:
            ManagedModelLicense(
                category: .ccByNCSA,
                termsURL: URL(string: "https://huggingface.co/kiyam/surya-fidel-hhd-ethiopic")!,
                notice: "kiyam/surya-fidel-hhd-ethiopic (CC BY-NC-SA 4.0, non-commercial use only) paired with Surya text detection (2025_02_28).",
                caveat: "Non-commercial research use only. Trained on OCR-Ethiopic/HHD-Ethiopic and upanzi/fidel-dataset. Whole-page Surya line detection scored ~19.7% Strict NES on N14/N41/N67 manuscripts and can repeat stock phrases; opt-in diagnostic specialist."
            )
        case .mangaOCR:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/mayocream/manga-ocr")!,
                notice: "mayocream/manga-ocr (Apache 2.0) paired with NDL Koten OCR-Lite RTMDet-S vertical line detector (CC BY 4.0).",
                caveat: "Vertical modern Japanese column control (224x224 ViT-BERT line recognizer with RTL column ordering). Not suited for cursive kuzushiji (use Honkoku Kuzushiji OCR) or dense multi-tier historical spreads."
            )
        case .tesseractCalfaArmenian:
            ManagedModelLicense(
                category: .ccByNC,
                termsURL: URL(string: "https://huggingface.co/calfa-ai/hye-tesseract")!,
                notice: "calfa-ai/hye-tesseract (hye-calfa-n.traineddata, CC BY-NC 4.0, non-commercial use only).",
                caveat: "Non-commercial research use only. Specialized for printed Armenian books and newspapers (29.1% Strict NES, 64.3% word F1 on 4-page N207 1873 Mshak draw); manuscript transfer is unverified."
            )
        case .tesseractHebrew:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://github.com/tesseract-ocr/tessdata_best/blob/main/LICENSE")!,
                notice: "Tesseract tessdata_best Hebrew LSTM weights (heb.traineddata, Apache 2.0).",
                caveat: "Offline CPU Hebrew print recognizer (90.5% NES, 2.7 s/page on E9). For medieval Hebrew manuscripts use Kraken BiblIA / MiDRASH or a VLM."
            )
        case .tesseractYiddish:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://github.com/tesseract-ocr/tessdata_best/blob/main/LICENSE")!,
                notice: "Tesseract tessdata_best Yiddish LSTM weights (yid.traineddata, Apache 2.0).",
                caveat: "Offline CPU Western & historical Yiddish print recognizer (60.1% NES, 3.5 s/page on E11 1737 Amsterdam print). Print-only control."
            )
        case .tesseractJavanese:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://github.com/Shreeshrii/tessdata_jav_java/blob/master/LICENSE")!,
                notice: "Shreeshrii/tessdata_jav_java Javanese script LSTM weights (jav1.traineddata, Apache 2.0).",
                caveat: "Font-based Javanese script print control verified to emit original Javanese Unicode (U+A980–A9DF; 17.2% Strict NES, 44.1% word F1, 94.7% script purity on 4-page N25 draw). Line-crop mode; not suited for palm-leaf manuscripts."
            )
        case .tesseractIndonesian:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://github.com/tesseract-ocr/tessdata_best/blob/main/LICENSE")!,
                notice: "Tesseract tessdata_best Indonesian LSTM weights (ind.traineddata, Apache 2.0).",
                caveat: "Offline CPU Indonesian/Malay print and newspaper column control (4.1% Strict NES, 63.4% word F1 on 4-page E16 broadsheet draw — column-order errors depress NES; runs on 8 GB+ Macs)."
            )
        case .tesseractLatin:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://github.com/tesseract-ocr/tessdata_best/blob/main/LICENSE")!,
                notice: "Tesseract tessdata_best script/Latin LSTM weights (Latin.traineddata, Apache 2.0).",
                caveat: "Offline CPU Latin-script newspaper column control with English/system dictionary substitution disabled (load_system_dawg=0, load_freq_dawg=0) for non-English Latin languages (e.g. isiXhosa L17) and 8 GB+ Macs."
            )
        case .indraFull12:
            ManagedModelLicense(
                category: .modifiedOpenRAILM,
                termsURL: URL(string: "https://huggingface.co/datalab-to/indra-ocr/blob/a04fa100e778192aa54d040a983983c6d3ee4ce5/LICENSE")!,
                notice: "Full Indra 1.2 weights (datalab-to/indra-ocr@v1.2.0) are licensed under the AI PUBS Modified OpenRAIL-M License (organization revenue/use restrictions apply; never bundled with Archive Processor). By downloading, you confirm your use complies with the pinned terms.",
                caveat: "Fast 114 MB multilingual CPU print, handwriting, and formula pack (84.76% NES / 0.24 s median on 96-page-benchmark, 688 MiB peak RSS; includes script.onnx for shadow script/vertical/RTL pre-pass). Runs on 8 GB+ Macs; script-specific and historical handwriting transfer thresholds vary by stratum."
            )
        case .graniteDoclingV2:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/ibm-granite/granite-docling-v2-2b-mlx")!,
                notice: "IBM Granite Docling V2 2B MLX weights (Apache 2.0).",
                caveat: "Opt-in structured document, table (rowspan/colspan), and formula specialist via DocLang on 16 GB+ Macs (~4.5 GiB peak). Intended for explicit structured Retry/Improve OCR with automatic fallback to whole-page text when structure validation fails or non-Latin scripts are out of domain."
            )
        default:
            ManagedModelLicense(
                category: .apache2,
                termsURL: URL(string: "https://huggingface.co/\(model.repo)")!,
                notice: "From Hugging Face (Apache 2.0).",
                caveat: nil
            )
        }
    }

    /// What it needs, said before the download starts.
    var sizeNote: String {
        let m = model
        return "\(Self.gb(m.downloadGB)) GB download · up to \(Self.gb(m.downloadGB + Self.softwareGB)) GB disk space "
            + "· \(Self.gb(m.peakGB)) GB memory in use."
    }

    var downloadNote: String {
        if model.requiresCompactRuntime {
            let softwareGB = Double(LocalModelSupervisor.compactRuntimeMB) / 1000
            let ready = model.docLangConvert ? LocalModelSupervisor.doclingRuntimeInstalled()
                : LocalModelSupervisor.compactRuntimeInstalled
            let software = ready ? "" : " Allow \(Self.gb(softwareGB)) GB more on this Mac for shared software."
            if self == .miniCPMOCR {
                return "2.621 GB of weights · English and Chinese page OCR · runs on this Mac. "
                    + "OpenBMB Apache 2.0 weights. MLX conversion by Nativ." + software
            }
            return "\(Self.gb(model.downloadGB)) GB download · \(Self.gb(model.peakGB)) GB memory in use. "
                + license.notice + software
        }
        if model.requiresIndraRuntime {
            let mb = Int((model.downloadGB * 1000).rounded())
            let software = LocalModelSupervisor.indraRuntimeInstalled ? ""
                : " Allow about \(LocalModelSupervisor.indraRuntimeMB) MB on this Mac for the shared Indra CPU runtime."
            return "\(mb) MB download · \(Self.gb(model.peakGB)) GB memory in use (Indra CPU, offline). "
                + license.notice + software
        }
        if self == .churro3B {
            let software = LocalModelSupervisor.runtimeInstalled ? "" : " Allow \(Self.gb(Self.softwareGB)) GB more on this Mac for shared software."
            return "7.53 GB download (converts locally to 4.63 GB 8-bit MLX; needs 12.2 GB temporary space) · \(Self.gb(model.peakGB)) GB memory in use. "
                + license.notice + software
        }
        if model.requiresKrakenRuntime {
            let mb = max(1, Int((model.downloadGB * 1000).rounded()))
            let softwareGB = Double(LocalModelSupervisor.krakenRuntimeMB) / 1000
            let software = LocalModelSupervisor.krakenRuntimeInstalled ? "" : " Allow \(Self.gb(softwareGB)) GB on this Mac for the shared Kraken 7 CPU runtime."
            return "\(mb) MB download · \(Self.gb(model.peakGB)) GB memory in use (Kraken 7 + BLLA CPU). "
                + license.notice + software
        }
        if model.requiresLlamaGGUFRuntime {
            let softwareMB = LocalModelSupervisor.llamaRuntimeMB
            let software = LocalModelSupervisor.llamaRuntimeInstalled ? "" : " Allow about \(softwareMB) MB on this Mac for the shared llama.cpp runtime."
            return "\(Self.gb(model.downloadGB)) GB download · \(Self.gb(model.peakGB)) GB memory in use (llama.cpp GGUF, Metal with CPU fallback). "
                + license.notice + software
        }
        if model.requiresONNXRuntime {
            let mb = max(1, Int((model.downloadGB * 1000).rounded()))
            let sizeText = mb >= 1000 ? "\(Self.gb(model.downloadGB)) GB" : "\(mb) MB"
            let softwareGB = Double(LocalModelSupervisor.onnxRuntimeMB) / 1000
            let software = LocalModelSupervisor.onnxRuntimeInstalled ? "" : " Allow \(Self.gb(softwareGB)) GB on this Mac for the shared ONNX / PyTorch specialist runtime."
            return "\(sizeText) download · \(Self.gb(model.peakGB)) GB memory in use (ONNX / PyTorch specialist). "
                + license.notice + software
        }
        if model.requiresTesseractRuntime {
            let mb = max(1, Int((model.downloadGB * 1000).rounded()))
            let softwareMB = LocalModelSupervisor.tesseractRuntimeMB
            let software = LocalModelSupervisor.tesseractRuntimeInstalled
                ? ""
                : (LocalModelSupervisor.tesseractBinary() == nil
                    ? " Requires Homebrew Tesseract (brew install tesseract) plus about \(softwareMB) MB for the worker environment."
                    : " Allow about \(softwareMB) MB on this Mac for the lightweight Tesseract worker environment.")
            return "\(mb) MB download · \(Self.gb(model.peakGB)) GB memory in use (Tesseract CPU, offline). "
                + license.notice + software
        }
        return sizeNote + " " + license.notice
    }

    private static func gb(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// The models this Mac can run, recommended first, gated by each model's RAM floor and memory ceiling.
    static func offered(memoryGB: Double? = nil) -> [ManagedOCRModel] {
        guard ManagedGemma.supportedArchitecture else { return [] }
#if DEBUG
        let memoryGB = memoryGB ?? ProcessorUITestConfiguration.managedOCRMemoryGB ?? LocalModelRoute.thisMacMemoryGB
#else
        let memoryGB = memoryGB ?? LocalModelRoute.thisMacMemoryGB
#endif
        let profile = MacLocalModelProfile.forMemoryGB(memoryGB)
        if !profile.supportsLocalModels {
            guard memoryGB >= 8 else { return [] }
            return allCases.filter { m in
                if m.runtimeKind == .tesseract {
                    return memoryGB >= m.minMemoryGB
                        && m.model.peakGB <= LocalModelSupervisor.tesseractMemoryCeilingGB
                }
                if m.runtimeKind == .indraCPU {
                    return memoryGB >= m.minMemoryGB
                        && m.model.peakGB <= LocalModelSupervisor.indraMemoryCeilingGB
                }
                return false
            }
        }
        let suggested = LocalModelRoute.picks(memoryGB: memoryGB).compactMap { p in allCases.first { $0.pick == p } }
        let suggestedSet = Set(suggested)
        let extras = allCases.filter { m in
            !suggestedSet.contains(m)
                && memoryGB >= m.minMemoryGB
                && m.model.peakGB <= profile.memoryCeilingGB
        }
        return suggested + extras
    }

    static func stored(_ d: UserDefaults = .standard) -> ManagedOCRModel? {
        ManagedOCRModel(rawValue: d.string(forKey: DefaultsKeys.gatewayManagedModel) ?? "")
    }

    /// W49.proc-managed-mac-image-calls — the Mac's page-image calls to Qwen3-VL 8B (the date search in
    /// `DateRoute.runLocal`, the image half of `ItemFieldExtractor`'s `.mac` call). With the app's own copy installed,
    /// the request goes to its worker through `LocalModelSupervisor.withEndpoint` (its secret, one model loaded, one
    /// request at a time); otherwise to the mlx-vlm server only with internal storage. The body and its
    /// limits are the caller's either way. A managed failure throws, which the callers read as no reply.
    static func sendImageCall(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let supervisor = await LocalModelSupervisor.serving
        let model = qwen3VL8B.model
        guard await supervisor.isInstalled(model) else {
            // An external store must not turn a managed request into a server-side model fetch.
            if await supervisor.usesExternalWeights { throw LocalModelSupervisor.Failure.runtime }
            return try await supervisor.withExternalServerTurn(named: model.name) {
                try await NetworkSession.data(for: request, policy: .nonIdempotent, maxRetries: 0, followRedirects: false)
            }
        }
        return try await supervisor.withEndpoint(model) { url, secret in
            var pointed = request
            pointed.url = url
            pointed.setValue(secret, forHTTPHeaderField: "Authorization")
            return try await NetworkSession.data(for: pointed, policy: .nonIdempotent, maxRetries: 0, followRedirects: false)
        }
    }

    /// W49.proc-managed-item-fields-text — the Mac item-field call's Qwen3.5 4B text half (publication date).
    /// With the app's own Qwen3.5 4B installed, routes through `LocalModelSupervisor.withEndpoint` (one model loaded at
    /// a time, never beside Qwen3-VL 8B); otherwise falls back to the mlx-vlm server at 127.0.0.1:8080 only with internal storage.
    static func sendItemFieldTextCall(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let supervisor = await LocalModelSupervisor.serving
        let model = LocalModelSupervisor.qwen35_4b
        guard await supervisor.isInstalled(model) else {
            // An external store must not turn a managed request into a server-side model fetch.
            if await supervisor.usesExternalWeights { throw LocalModelSupervisor.Failure.runtime }
            return try await supervisor.withExternalServerTurn(named: model.name) {
                try await NetworkSession.data(for: request, policy: .nonIdempotent, maxRetries: 0, followRedirects: false)
            }
        }
        return try await supervisor.withEndpoint(model) { url, secret in
            var pointed = request
            pointed.url = url
            pointed.setValue(secret, forHTTPHeaderField: "Authorization")
            return try await NetworkSession.data(for: pointed, policy: .nonIdempotent, maxRetries: 0, followRedirects: false)
        }
    }
}

/// Independent download state for each specialist, sharing the supervisor and its selected store.
@MainActor
final class ManagedSpecialist: ObservableObject {
    static let segmenter = ManagedSpecialist(model: LocalSegmenter.model,
        supported: supportsManagedModels && LocalSegmenter.defaultWeightsPublished)
    static let publication = ManagedSpecialist(model: LocalModelSupervisor.qwen35_4b,
                                                supported: supportsManagedModels)

    private static var supportsManagedModels: Bool {
        ManagedGemma.supportedArchitecture && LocalModelSupervisor.currentProfile.supportsLocalModels
    }

    @Published private(set) var state: ManagedLocalOCR.State = .notInstalled
    @Published private(set) var partial = false
    private var installation: Task<Void, Never>?
    private let supervisor: LocalModelSupervisor

    let model: LocalModelSupervisor.Model
    let supported: Bool

    init(model: LocalModelSupervisor.Model, supported: Bool, supervisor: LocalModelSupervisor = .shared) {
        self.model = model
        self.supported = supported
        self.supervisor = supervisor
        refresh()
    }

    func refresh(changedFolder: Bool = false) {
        guard installation == nil, state != .removing else { return }
        if !changedFolder, case .failed = state, !supervisor.isInstalled(model) { return }
        state = supervisor.isInstalled(model) ? .installed : .notInstalled
        partial = state == .notInstalled && supervisor.downloadedBytes(model) > 0
    }

    func download() {
        guard installation == nil, state != .removing, supported || KeychainHelper.isHeadlessTestMode else { return }
        do {
            if let spaceIssue = try supervisor.spaceError(for: model) {
                state = .failed(spaceIssue)
                return
            }
        } catch {
            state = .failed(supervisor.storageIssue ?? error.localizedDescription)
            return
        }
        state = .installing("Preparing the download…", nil)
        installation = Task {
            defer { installation = nil }
            do {
                try await supervisor.install(model) { step in
                    guard case .installing = self.state else { return }
                    self.state = switch step {
                    case .waiting: .installing("Waiting for another model’s download to finish…", nil)
                    case .waitingForReading: .installing("Waiting for the current reading run to finish…", nil)
                    case .preparing: .installing("Preparing \(self.model.name) for this Mac…", nil)
                    case .software: .installing("Installing shared software…", nil)
                    case .model(let share): .installing("Downloading \(self.model.name)…", share)
                    }
                }
                state = .installed
                partial = false
            } catch {
                if supervisor.downloadedBytes(model) > 0 { partial = true }
                if error as? LocalModelSupervisor.Failure == .tooLarge {
                    state = .failed("The model needs more memory than this Mac can spare.")
                } else if error as? LocalModelSupervisor.Failure == .conversion {
                    state = .failed("The downloaded model could not be prepared for this Mac. Check free disk space and try again. If it fails again, remove the model and download it again.")
                } else if case LocalModelSupervisor.Failure.insufficientSpace(let message) = error {
                    state = .failed(message)
                } else {
                    state = Task.isCancelled || error is CancellationError
                        ? .failed("Download cancelled. What arrived is kept; Download again resumes it.")
                        : .failed(supervisor.storageIssue ?? "The model could not be downloaded. Check your connection and free disk space, then try again.")
                }
            }
        }
    }

    func cancel() { installation?.cancel() }
    func cancelAll() { installation?.cancel() }

    func remove() async {
        guard installation == nil, state != .removing else { return }
        let before = state
        state = .removing
        do {
            try await supervisor.remove(model)
            state = .notInstalled
            partial = false
        } catch LocalModelSupervisor.Failure.installing {
            state = before
        } catch {
            state = supervisor.isInstalled(model) ? before
                : .failed("The model could not be removed completely. Quit the app and try again.")
        }
    }
}

/// The downloads, removals and failures the operator sees for the managed page readers. `LocalModelSupervisor` installs
/// and runs them; this keeps each one's state for Settings › Models.
@MainActor
final class ManagedLocalOCR: ObservableObject {
    static let shared = ManagedLocalOCR()

    enum State: Equatable {
        case notInstalled
        case installing(String, Double?)
        case failed(String)
        case installed
        case removing
    }

    @Published private(set) var states: [ManagedOCRModel: State] = [:]
    /// Models with a download's files left on disk but not installed (a cancel or a failure): Remove deletes them.
    @Published private(set) var partial: Set<ManagedOCRModel> = []
    private var installations: [ManagedOCRModel: Task<Void, Never>] = [:]
    private let supervisor: LocalModelSupervisor

    init(supervisor: LocalModelSupervisor = .shared) {
        self.supervisor = supervisor
        refresh()
    }

    func refresh(changedFolder: Bool = false) {
        for m in ManagedOCRModel.allCases where installations[m] == nil && state(m) != .removing {
            if !changedFolder, case .failed = state(m), !supervisor.isInstalled(m.model) { continue }
            partial.remove(m)
            states[m] = supervisor.isInstalled(m.model) ? .installed : .notInstalled
            if states[m] == .notInstalled, supervisor.hasPartialDownload(m.model) { partial.insert(m) }
        }
    }

    func state(_ m: ManagedOCRModel) -> State { states[m] ?? .notInstalled }

    /// Downloads the model (and the shared software, if it is missing). Also the retry after a failure: the installer
    /// keeps what already arrived and fetches the rest.
    func download(_ m: ManagedOCRModel) {
        guard installations[m] == nil, state(m) != .removing, ManagedOCRModel.offered().contains(m) || KeychainHelper.isHeadlessTestMode else { return }
        do {
            if let spaceIssue = try supervisor.spaceError(for: m.model) {
                states[m] = .failed(spaceIssue)
                return
            }
        } catch {
            states[m] = .failed(supervisor.storageIssue ?? error.localizedDescription)
            return
        }
        states[m] = .installing("Preparing the download…", nil)
        installations[m] = Task {
            defer { installations[m] = nil }
            do {
                try await supervisor.install(m.model) { step in
                    guard case .installing = self.states[m] else { return }
                    self.states[m] = switch step {
                    case .waiting: .installing("Waiting for another model’s download to finish…", nil)
                    case .waitingForReading: .installing("Waiting for the current reading run to finish…", nil)
                    case .preparing: .installing("Preparing \(m.model.name) for this Mac…", nil)
                    case .software: .installing("Installing the reader’s software…", nil)
                    case .model(let share): .installing("Downloading \(m.model.name)…", share)
                    }
                }
                states[m] = .installed
                partial.remove(m)
            } catch {
                if supervisor.hasPartialDownload(m.model) { partial.insert(m) }
                // A Reader chosen before its download finished (Local HD) is not left on a model that never arrived.
                let d = UserDefaults.standard
                if supervisor.storageIssue == nil, ManagedOCRModel.stored(d) == m, d.bool(forKey: DefaultsKeys.useGateway), !supervisor.isInstalled(m.model) {
                    ReaderChoice.appleVision.apply(d)
                }
                states[m] = Task.isCancelled || error is CancellationError
                    ? .failed("Download cancelled. What arrived is kept; Download again resumes it.")
                    : .failed(supervisor.storageIssue ?? Self.failure(error))
            }
        }
    }

    func cancel(_ m: ManagedOCRModel) { installations[m]?.cancel() }

    /// Cancels every in-flight download task (e.g. on app termination, S-058).
    func cancelAll() { for m in Array(installations.keys) { installations[m]?.cancel() } }

    /// Removes the model's files. If it was the Reader, Apple Vision becomes the Reader, so a run never waits on a model
    /// that is gone.
    func remove(_ m: ManagedOCRModel, defaults d: UserDefaults = .standard) async {
        guard installations[m] == nil, state(m) != .removing else { return }
        let before = state(m)
        states[m] = .removing
        do {
            try await supervisor.remove(m.model)
            states[m] = .notInstalled
            partial.remove(m)
        } catch let error as LocalModelStorage.Failure {
            states[m] = .failed(error.localizedDescription)
            return
        } catch LocalModelSupervisor.Failure.installing {
            states[m] = before
            return
        } catch {
            states[m] = supervisor.isInstalled(m.model) ? before
                : .failed("The model could not be removed completely. Quit the app and try again.")
            if supervisor.isInstalled(m.model) || supervisor.storageIssue != nil { return }
        }
        if ManagedOCRModel.stored(d) == m {
            if d.bool(forKey: DefaultsKeys.useGateway) { ReaderChoice.appleVision.apply(d) }
            d.set("", forKey: DefaultsKeys.gatewayManagedModel)
        }
    }

    /// Makes the installed model the Reader.
    func use(_ m: ManagedOCRModel, defaults d: UserDefaults = .standard) {
        guard m.canBeSelectedReader, state(m) == .installed else { return }
        ReaderChoice.managed(m).apply(d)
    }

    static func failure(_ error: Error) -> String {
        if case LocalModelSupervisor.Failure.insufficientSpace(let message) = error {
            return message
        }
        if (error as? URLError)?.code == .notConnectedToInternet {
            return "You’re offline. Reconnect to the internet and try the download again."
        }
        if error as? LocalModelSupervisor.Failure == .conversion {
            return "The downloaded model could not be prepared for this Mac. Check free disk space and try again. If it fails again, remove the model and download it again."
        }
        let reason = switch error as? LocalModelSupervisor.Failure {
        case .runtime, .installer: "The installer could not be prepared."
        case .software: "The reader's software could not be installed."
        case .model: "The model could not be downloaded."
        case .tooLarge: "The model needs more memory than this Mac can spare."
        default: "The model could not be set up."
        }
        return reason + " Check your connection and free disk space, then try again."
    }
}
