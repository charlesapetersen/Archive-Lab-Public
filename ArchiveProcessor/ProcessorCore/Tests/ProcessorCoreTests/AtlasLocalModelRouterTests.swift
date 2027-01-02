import ProcessorCore
import XCTest

final class AtlasLocalModelRouterTests: XCTestCase {
    func testScannedTypescriptUsesVisionOnlyForLatinOrUnknownWriting() {
        let defaultTag = "managed|mlx-community/Qwen3.5-9B-4bit"
        for (languages, scripts, expected) in [
            (["en"], [], "appleVision"),
            ([], [], "appleVision"),
            (["he"], [], defaultTag),
            ([], ["Beng"], defaultTag)
        ] {
            XCTAssertEqual(AtlasLocalModelRouter.scannedPDFReaderTag(
                for: .typewritten, defaultReaderTag: defaultTag, defaultReadsOnThisMac: true,
                installedModelIDs: [], languages: languages, scripts: scripts
            ), expected)
        }
    }

    func testPrintedOverrideDoesNotReplaceNewspaperReader() {
        let qwen = "mlx-community/Qwen3.5-9B-4bit"
        let xiaomi = "SeerRay-Lab/Xiaomi-OCR-0"
        let main = "managed|" + qwen
        let printReader = "managed|" + xiaomi
        let readers = AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: true, defaultReaderTag: main, defaultReadsOnThisMac: true,
            explicitOverrides: [.printed: printReader], installedModelIDs: [qwen, xiaomi],
            memoryGB: 24
        )
        XCTAssertEqual(readers[.printed], printReader)
        XCTAssertEqual(readers[.newspapers] ?? main, main)
    }

    func testIndraMatchesAssameseAndScriptOnlyQueries() throws {
        let indra = try XCTUnwrap(AtlasCatalog.bundled.localModel(id: "datalab-to/indra-ocr"))
        XCTAssertTrue(Set(["Beng", "Gujr", "Taml", "Telu", "Knda", "Thai"]).isSubset(of: indra.strengthScripts))
        XCTAssertTrue(indra.hasComparableMacScore)
        XCTAssertEqual(indra.overallNES, 84.76, accuracy: 0.01)
        XCTAssertNil(indra.printedNES)
        XCTAssertNil(indra.typewrittenNES)
        XCTAssertEqual(indra.handwrittenNES, 0)
        let unknownScripts = Set(indra.strengthScripts).subtracting(WritingCatalog.script.entries.map(\.id))
        XCTAssertTrue(unknownScripts.isEmpty, "Indra uses unknown script IDs: \(unknownScripts.sorted())")
        XCTAssertEqual(WritingCatalog.typicalScripts(for: ["th"]), ["Thai"])
        for languages in [["as"], []] {
            let recommendations = AtlasLocalModelRouter.recommend(
                for: .init(languages: languages, scripts: ["Beng"], kinds: [.printed],
                           memoryGB: 8, allowNonCommercial: true),
                catalog: .bundled
            )
            XCTAssertTrue(recommendations.contains { $0.id == "datalab-to/indra-ocr" })
        }
    }

    func testBelow16GBReturnsEmpty() {
        let recs = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["en"], kinds: [.printed], memoryGB: 8)
        )
        XCTAssertTrue(recs.isEmpty)
    }

    func testHandwritingPrefersLightOnOnLatinAndQwenOnNonLatin() {
        let latinHW = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["en"], scripts: ["latin"], kinds: [.handwritten], memoryGB: 24)
        )
        XCTAssertEqual(latinHW.first?.model.id, "prithivMLmods/LightOnOCR-3-4B-MLX/8bit")

        let arabicHW = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["ar"], scripts: ["arabic"], kinds: [.handwritten], memoryGB: 24)
        )
        XCTAssertEqual(arabicHW.first?.model.id, "mlx-community/Qwen3-VL-8B-Instruct-4bit")
    }

    func testIndicScriptRecommendsEmemSpecialistWhenMemoryPermits() {
        let kannada = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["kn"], scripts: ["Knda"], kinds: [.printed], memoryGB: 24)
        )
        XCTAssertEqual(Array(kannada.prefix(2).map(\.model.id)), ["altslate/indic-ocr-0.9b", "ememdev/emem-indic-ocr-v1"])

        // On 16 GB Mac, ememIndic (18 GB min) is excluded cleanly while altslate Indic (16 GB min) remains available.
        let kannada16 = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["kn"], scripts: ["Knda"], kinds: [.printed], memoryGB: 16)
        )
        XCTAssertFalse(kannada16.contains { $0.model.id == "ememdev/emem-indic-ocr-v1" })
        XCTAssertEqual(kannada16.first?.model.id, "altslate/indic-ocr-0.9b")

        // Handwritten Kannada must NOT recommend either print-only Indic specialist ahead of Qwen3-VL.
        let kannadaHW = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["kn"], scripts: ["Knda"], kinds: [.handwritten], memoryGB: 24)
        )
        XCTAssertNotEqual(kannadaHW.first?.model.id, "ememdev/emem-indic-ocr-v1")
        XCTAssertNotEqual(kannadaHW.first?.model.id, "altslate/indic-ocr-0.9b")
    }

    func testNonCommercialModelRespectsConsentUnlessInstalled() {
        let disallowed = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["la"], era: "medieval", kinds: [.handwritten], memoryGB: 24, allowNonCommercial: false)
        )
        XCTAssertFalse(disallowed.contains { $0.model.id == "stanford-oval/churro-3B" })

        let installed = AtlasLocalModelRouter.recommend(
            for: .init(
                languages: ["la"],
                era: "medieval",
                kinds: [.handwritten],
                memoryGB: 24,
                installedModelIDs: ["stanford-oval/churro-3B"],
                allowNonCommercial: false
            )
        )
        XCTAssertTrue(installed.contains { $0.model.id == "stanford-oval/churro-3B" })
    }

    func testBestInstalledModelRoutesByPageKind() {
        let installed: Set<String> = [
            "mlx-community/Qwen3.5-9B-4bit",
            "prithivMLmods/LightOnOCR-3-4B-MLX/8bit",
            "ememdev/emem-indic-ocr-v1",
        ]
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(for: .handwritten, installedModelIDs: installed, memoryGB: 24, languages: ["en"]),
            "prithivMLmods/LightOnOCR-3-4B-MLX/8bit"
        )
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(for: .printed, installedModelIDs: installed, memoryGB: 24, languages: ["zh"]),
            "mlx-community/Qwen3.5-9B-4bit"
        )
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(for: .printed, installedModelIDs: installed, memoryGB: 24, languages: ["kn"], scripts: ["Knda"]),
            "ememdev/emem-indic-ocr-v1"
        )
    }

    func testInstalledHandwritingSpecialistWithoutOwner96Measurement() {
        let tibetan = "BDRC/tibetan-ocr"
        XCTAssertEqual(
            AtlasLocalModelRouter.scannedPDFReaderTag(
                for: .handwritten, defaultReaderTag: "appleVision", defaultReadsOnThisMac: true,
                installedModelIDs: [tibetan], memoryGB: 24, languages: ["bo"], scripts: ["Tibt"]),
            "managed|" + tibetan
        )
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(
                for: .mixed, installedModelIDs: [tibetan], memoryGB: 24, scripts: ["Tibt"]),
            tibetan
        )
        XCTAssertNil(AtlasLocalModelRouter.bestInstalledModelID(
            for: .handwritten, installedModelIDs: [tibetan], memoryGB: 24, languages: ["bo"], scripts: ["hebrew"]))
    }

    func testMatchingPrintSpecialistComesBeforeKnownScriptMismatch() {
        let calfa = "calfa-ai/hye-tesseract"
        let lightOn = "prithivMLmods/LightOnOCR-3-4B-MLX/8bit"
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(
                for: .printed, installedModelIDs: [calfa, lightOn], memoryGB: 24, languages: ["hy"], scripts: ["Armn"]),
            calfa
        )
        let recommendations = AtlasLocalModelRouter.recommend(for: .init(
            languages: ["hy"], scripts: ["Armn"], kinds: [.printed], memoryGB: 24,
            installedModelIDs: [calfa, lightOn]))
        XCTAssertLessThan(
            recommendations.firstIndex { $0.id == calfa } ?? .max,
            recommendations.firstIndex { $0.id == lightOn } ?? -1
        )
        let qwen = "mlx-community/Qwen3.5-9B-4bit"
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(
                for: .printed, installedModelIDs: [qwen, calfa, lightOn],
                memoryGB: 24, languages: ["hy"], scripts: ["Armn"]),
            qwen
        )
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(
                for: .printed, installedModelIDs: [qwen, "tesseract/tessdata-best-heb", lightOn],
                memoryGB: 24, languages: ["he"], scripts: ["hebrew"]),
            qwen
        )
    }

    func testNoiseFloorPreventsOvisFromBeatingQwen35OnPrintedAndNewspapers() {
        let bothInstalled: Set<String> = [
            "mlx-community/Qwen3.5-9B-4bit",
            "ATH-MaaS/OvisOCR3",
        ]
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(for: .printed, installedModelIDs: bothInstalled, memoryGB: 24),
            "mlx-community/Qwen3.5-9B-4bit"
        )
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(for: .newspapers, installedModelIDs: bothInstalled, memoryGB: 24),
            "mlx-community/Qwen3.5-9B-4bit"
        )
        // When only OvisOCR3 is installed, it still routes cleanly.
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(for: .newspapers, installedModelIDs: ["ATH-MaaS/OvisOCR3"], memoryGB: 24),
            "ATH-MaaS/OvisOCR3"
        )
        // Uninstalled OvisOCR3 must not skew the noise-floor band between installed LightOnOCR-3 and MiniCPM-OCR.
        XCTAssertEqual(
            AtlasLocalModelRouter.bestInstalledModelID(
                for: .printed,
                installedModelIDs: ["prithivMLmods/LightOnOCR-3-4B-MLX/8bit", "nativ-community/MiniCPM-OCR-1.0-bf16"],
                memoryGB: 24
            ),
            "prithivMLmods/LightOnOCR-3-4B-MLX/8bit"
        )
    }

    func testMultiRuntimeCatalogIncludesValidatedMLXSpecialistsAndRoutesByScript() {
        let catalog = AtlasCatalog.bundled
        XCTAssertEqual(catalog.localModels.count, 40)
        XCTAssertTrue(catalog.localModels.contains { $0.id == "ibm-granite/granite-docling-v2-2b-mlx" })
        XCTAssertEqual(catalog.localModels.filter { $0.effectiveRuntimeKind.isMLX }.count, 15)
        XCTAssertEqual(catalog.localModel(id: "ibm-granite/granite-docling-v2-2b-mlx")?.effectiveRuntimeKind, .mlxCompact)
        XCTAssertEqual(catalog.localModels.filter { $0.effectiveRuntimeKind == .krakenCPU }.count, 14)
        XCTAssertEqual(catalog.localModels.filter { $0.effectiveRuntimeKind == .llamaGGUF }.count, 1)
        XCTAssertEqual(catalog.localModels.filter { $0.effectiveRuntimeKind == .onnx }.count, 3)
        XCTAssertEqual(catalog.localModels.filter { $0.effectiveRuntimeKind == .tesseract }.count, 6)
        XCTAssertEqual(catalog.localModels.filter { $0.effectiveRuntimeKind == .indraCPU }.count, 1)
        XCTAssertEqual(catalog.localModel(id: "nativ-community/MiniCPM-OCR-1.0-bf16")?.effectiveRuntimeKind, .mlxCompact)
        XCTAssertEqual(catalog.localModel(id: "BDRC/tibetan-ocr")?.effectiveRuntimeKind, .mlxStandard)
        XCTAssertEqual(catalog.localModel(id: "zenodo/kraken-mannheim-german")?.effectiveRuntimeKind, .krakenCPU)
        XCTAssertEqual(catalog.localModel(id: "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF")?.effectiveRuntimeKind, .llamaGGUF)
        XCTAssertEqual(catalog.localModel(id: "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF")?.requiresNonCommercialClickThrough, false)
        XCTAssertEqual(catalog.localModel(id: "yuta1984/honkoku-ocr")?.effectiveRuntimeKind, .onnx)
        XCTAssertEqual(catalog.localModel(id: "yuta1984/honkoku-ocr")?.requiresNonCommercialClickThrough, false)
        XCTAssertEqual(catalog.localModel(id: "kiyam/surya-fidel-hhd-ethiopic")?.effectiveRuntimeKind, .onnx)
        XCTAssertEqual(catalog.localModel(id: "kiyam/surya-fidel-hhd-ethiopic")?.requiresNonCommercialClickThrough, true)
        XCTAssertEqual(catalog.localModel(id: "mayocream/manga-ocr")?.effectiveRuntimeKind, .onnx)
        XCTAssertEqual(catalog.localModel(id: "mayocream/manga-ocr")?.requiresNonCommercialClickThrough, false)
        XCTAssertEqual(catalog.localModel(id: "zenodo/kraken-midrash-geniza")?.requiresNonCommercialClickThrough, true)
        XCTAssertEqual(catalog.localModel(id: "zenodo/kraken-biblia")?.requiresNonCommercialClickThrough, false)

        let urdu = AtlasLocalModelRouter.recommend(for: .init(languages: ["ur"], scripts: ["persianOttomanUrdu"], kinds: [.printed], memoryGB: 18))
        XCTAssertEqual(urdu.first?.model.id, "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF")

        // Urdu Nastaliq must not hijack Persian, Ottoman Turkish, or unmeasured handwritten Urdu.
        let persian = AtlasLocalModelRouter.recommend(for: .init(languages: ["fa"], scripts: ["persianOttomanUrdu"], kinds: [.printed], memoryGB: 18))
        XCTAssertNotEqual(persian.first?.model.id, "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF")
        let ottoman = AtlasLocalModelRouter.recommend(for: .init(languages: ["ota"], scripts: ["persianOttomanUrdu"], kinds: [.printed], memoryGB: 18))
        XCTAssertNotEqual(ottoman.first?.model.id, "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF")
        let handwrittenUrdu = AtlasLocalModelRouter.recommend(for: .init(languages: ["ur"], scripts: ["persianOttomanUrdu"], kinds: [.handwritten], memoryGB: 18))
        XCTAssertNotEqual(handwrittenUrdu.first?.model.id, "OmgItsAmmer/urdu-nastaliq-ocr-qwen3vl-2b-GGUF")

        // W46.p30: Unverified / 0-scored specialists (BDRC Mac shim, Sinhala-Pali, Qoruyo Syriac) stay
        // eligible as script specialists without jumping ahead of measured generalists into Band 1.
        let tibetan = AtlasLocalModelRouter.recommend(for: .init(languages: ["bo"], scripts: ["Tibt"], kinds: [.printed], memoryGB: 18))
        XCTAssertTrue(tibetan.contains { $0.model.id == "BDRC/tibetan-ocr" })
        XCTAssertNotEqual(tibetan.first?.model.id, "BDRC/tibetan-ocr")

        let sinhala = AtlasLocalModelRouter.recommend(for: .init(languages: ["si"], scripts: ["Sinh"], kinds: [.printed], memoryGB: 18))
        XCTAssertTrue(sinhala.contains { $0.model.id == "pathnirvana/sinhala-pali-ocr-lightonocr-1b" })
        XCTAssertNotEqual(sinhala.first?.model.id, "pathnirvana/sinhala-pali-ocr-lightonocr-1b")

        let bengali = AtlasLocalModelRouter.recommend(for: .init(languages: ["bn"], scripts: ["Beng"], kinds: [.printed], memoryGB: 18))
        XCTAssertEqual(bengali.first?.model.id, "altslate/indic-ocr-0.9b")

        // W46.p30 & W52.proc-atlas-failure-routing-upgrades (U4): Indic Band-1 alignment.
        let tamil = AtlasLocalModelRouter.recommend(for: .init(languages: ["ta"], scripts: ["Taml"], kinds: [.printed], memoryGB: 18))
        XCTAssertFalse(tamil.contains { $0.model.id == "altslate/indic-ocr-0.9b" })
        XCTAssertFalse(tamil.contains { $0.model.id == "ememdev/emem-indic-ocr-v1" })

        let odia = AtlasLocalModelRouter.recommend(for: .init(languages: ["or"], scripts: ["Orya"], kinds: [.printed], memoryGB: 24))
        XCTAssertFalse(odia.contains { $0.model.id == "altslate/indic-ocr-0.9b" })
        XCTAssertFalse(odia.contains { $0.model.id == "ememdev/emem-indic-ocr-v1" })

        for (lang, script) in [("pa", "Guru"), ("gu", "Gujr"), ("ml", "Mlym"), ("te", "Telu")] {
            let recs = AtlasLocalModelRouter.recommend(for: .init(languages: [lang], scripts: [script], kinds: [.printed], memoryGB: 24))
            XCTAssertEqual(Array(recs.prefix(2).map(\.model.id)), ["altslate/indic-ocr-0.9b", "ememdev/emem-indic-ocr-v1"], "\(lang)/\(script)")
        }

        let syriac = AtlasLocalModelRouter.recommend(for: .init(languages: ["syc"], scripts: ["Syrc"], kinds: [.printed], memoryGB: 18))
        XCTAssertTrue(syriac.contains { $0.model.id == "zenodo/kraken-qoruyo-syriac" })
        XCTAssertNotEqual(syriac.first?.model.id, "zenodo/kraken-qoruyo-syriac")

        // W46.p30: Zenodo 21788410 is general multilingual PP-OCRv6 (0 Ethiopic pages), not Ethiopic 22757232.
        let ethiopic = AtlasLocalModelRouter.recommend(for: .init(languages: ["gez"], scripts: ["Ethi"], kinds: [.printed], memoryGB: 18))
        XCTAssertFalse(ethiopic.contains { $0.model.id == "zenodo/kraken-ppocrv6-medium" })

        let kurrent = AtlasLocalModelRouter.recommend(for: .init(languages: ["de"], scripts: ["kurrent"], era: "19c", kinds: [.handwritten], memoryGB: 18))
        XCTAssertTrue(kurrent.contains { $0.model.id == "zenodo/kraken-mannheim-german" })

        let medievalHebrewNoNC = AtlasLocalModelRouter.recommend(for: .init(languages: ["he"], scripts: ["hebrew"], era: "medieval", kinds: [.handwritten], memoryGB: 18, allowNonCommercial: false))
        XCTAssertTrue(medievalHebrewNoNC.contains { $0.model.id == "zenodo/kraken-biblia" })
        XCTAssertFalse(medievalHebrewNoNC.contains { $0.model.id == "zenodo/kraken-midrash-geniza" })

        let medievalHebrewNC = AtlasLocalModelRouter.recommend(for: .init(languages: ["he"], scripts: ["hebrew"], era: "medieval", kinds: [.handwritten], memoryGB: 18, allowNonCommercial: true))
        XCTAssertTrue(medievalHebrewNC.contains { $0.model.id == "zenodo/kraken-midrash-geniza" })

        let skoropis = AtlasLocalModelRouter.recommend(for: .init(languages: ["ru"], scripts: ["cyrillic"], era: "earlyModern", kinds: [.handwritten], memoryGB: 18))
        XCTAssertTrue(skoropis.contains { $0.model.id == "zenodo/kraken-skoropis-12" })

        // W52.proc-atlas-failure-routing-upgrades (U1): QARI-OCR v0.3 is demoted out of active Arabic/Persian/Ottoman routing.
        let arabic = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["ar"], scripts: ["arabic"], kinds: [.printed], memoryGB: 18,
                       installedModelIDs: ["NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct"])
        )
        XCTAssertEqual(arabic.first?.model.id, "mlx-community/Qwen3.5-9B-4bit")
        XCTAssertFalse(arabic.contains { $0.model.id == "NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct" })
        XCTAssertFalse(persian.contains { $0.model.id == "NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct" })
        XCTAssertFalse(ottoman.contains { $0.model.id == "NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct" })

        let english = AtlasLocalModelRouter.recommend(for: .init(languages: ["en"], scripts: ["latin"], kinds: [.printed], memoryGB: 18))
        XCTAssertFalse(english.contains { $0.model.id == "BDRC/tibetan-ocr" })
        XCTAssertFalse(english.contains { $0.model.id == "pathnirvana/sinhala-pali-ocr-lightonocr-1b" })
        XCTAssertFalse(english.contains { $0.model.id == "altslate/indic-ocr-0.9b" })
        XCTAssertFalse(english.contains { $0.model.id == "NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct" })
        XCTAssertFalse(english.contains { $0.model.id == "dhchoi/bandit-ocr" })
        XCTAssertFalse(english.contains { $0.model.id == "zenodo/kraken-qoruyo-syriac" })
        XCTAssertFalse(english.contains { $0.model.id == "zenodo/kraken-skoropis-12" })
        XCTAssertFalse(english.contains { $0.model.id == "zenodo/kraken-mannheim-german" })
        XCTAssertFalse(english.contains { $0.model.id == "zenodo/kraken-catmus-medieval" })

        // Modern Hangul must not recommend historical Bandit Hanja; early-modern Korean/Hanja may include it.
        let modernKorean = AtlasLocalModelRouter.recommend(for: .init(languages: ["ko"], scripts: ["korean"], era: "modern", kinds: [.printed], memoryGB: 18))
        XCTAssertFalse(modernKorean.contains { $0.model.id == "dhchoi/bandit-ocr" })
        let historicalHanja = AtlasLocalModelRouter.recommend(for: .init(languages: ["ko"], scripts: ["korean"], era: "earlyModern", kinds: [.printed], memoryGB: 18))
        XCTAssertTrue(historicalHanja.contains { $0.model.id == "dhchoi/bandit-ocr" })

        // Body-only Xiaomi-OCR-0 (omits headers/footers) must not be recommended for newspapers.
        let newspapers = AtlasLocalModelRouter.recommend(for: .init(languages: ["en"], scripts: ["latin"], kinds: [.newspapers], memoryGB: 18))
        XCTAssertFalse(newspapers.contains { $0.model.id == "SeerRay-Lab/Xiaomi-OCR-0" })

        // W52.proc-local-runtime-onnx-honkoku-surya: Honkoku leads early-modern Japanese kuzushiji without
        // hijacking Chinese or modern Japanese; Surya Fidel Ethiopic requires non-commercial consent;
        // manga-ocr is eligible for modern Japanese print without hijacking handwriting.
        let kuzushiji = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["ja"], scripts: ["japanese"], era: "earlyModern", kinds: [.handwritten], memoryGB: 18)
        )
        XCTAssertTrue(kuzushiji.contains { $0.model.id == "yuta1984/honkoku-ocr" })

        let modernJPPrint = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["ja"], scripts: ["japanese"], era: "modern", kinds: [.printed], memoryGB: 18)
        )
        XCTAssertFalse(modernJPPrint.contains { $0.model.id == "yuta1984/honkoku-ocr" })
        XCTAssertTrue(modernJPPrint.contains { $0.model.id == "mayocream/manga-ocr" })
        XCTAssertNotEqual(modernJPPrint.first?.model.id, "mayocream/manga-ocr")

        let earlyModernChinese = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["zh"], scripts: ["chinese"], era: "earlyModern", kinds: [.handwritten], memoryGB: 18)
        )
        XCTAssertFalse(earlyModernChinese.contains { $0.model.id == "yuta1984/honkoku-ocr" })
        XCTAssertFalse(earlyModernChinese.contains { $0.model.id == "mayocream/manga-ocr" })

        let earlyModernKorean = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["ko"], scripts: ["korean"], era: "earlyModern", kinds: [.handwritten], memoryGB: 18)
        )
        XCTAssertFalse(earlyModernKorean.contains { $0.model.id == "yuta1984/honkoku-ocr" })
        XCTAssertFalse(earlyModernKorean.contains { $0.model.id == "mayocream/manga-ocr" })

        // Honkoku must not hijack early-modern Japanese newspapers or non-handwritten print ahead of generalists.
        let earlyModernJPNewspapers = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["ja"], scripts: ["japanese"], era: "earlyModern", kinds: [.newspapers], memoryGB: 18)
        )
        XCTAssertNotEqual(earlyModernJPNewspapers.first?.model.id, "yuta1984/honkoku-ocr")
        let earlyModernJPPrint = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["ja"], scripts: ["japanese"], era: "earlyModern", kinds: [.printed], memoryGB: 18)
        )
        XCTAssertNotEqual(earlyModernJPPrint.first?.model.id, "yuta1984/honkoku-ocr")

        let ethiopicNoNC = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["gez"], scripts: ["Ethi"], era: "medieval", kinds: [.handwritten], memoryGB: 18, allowNonCommercial: false)
        )
        XCTAssertFalse(ethiopicNoNC.contains { $0.model.id == "kiyam/surya-fidel-hhd-ethiopic" })

        let ethiopicNC = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["gez"], scripts: ["Ethi"], era: "medieval", kinds: [.handwritten], memoryGB: 18, allowNonCommercial: true)
        )
        XCTAssertTrue(ethiopicNC.contains { $0.model.id == "kiyam/surya-fidel-hhd-ethiopic" })

        // W52.proc-local-runtime-tesseract-packs: supervised offline Tesseract CPU packs work on 8 GB+ Macs,
        // enforce Calfa Armenian CC BY-NC click-through, guard Hebrew/Yiddish print from hijacking handwriting,
        // surface Javanese jav1 for Javanese print, and scope Latin column control to newspapers.
        let armenianNoNC = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["hy"], scripts: ["Armn"], kinds: [.printed], memoryGB: 8, allowNonCommercial: false)
        )
        XCTAssertFalse(armenianNoNC.contains { $0.model.id == "calfa-ai/hye-tesseract" })
        let armenianNC8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["hy"], scripts: ["Armn"], kinds: [.printed], memoryGB: 8, allowNonCommercial: true)
        )
        XCTAssertEqual(armenianNC8GB.first?.model.id, "calfa-ai/hye-tesseract")

        let hebrewPrint8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["he"], scripts: ["hebrew"], kinds: [.printed], memoryGB: 8)
        )
        XCTAssertEqual(hebrewPrint8GB.first?.model.id, "tesseract/tessdata-best-heb")
        let hebrewPrint8GBNC = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["he"], scripts: ["hebrew"], kinds: [.printed], memoryGB: 8, allowNonCommercial: true)
        )
        XCTAssertEqual(hebrewPrint8GBNC.first?.model.id, "tesseract/tessdata-best-heb")
        let yiddishPrint8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["yi"], scripts: ["hebrew"], kinds: [.printed], memoryGB: 8)
        )
        XCTAssertEqual(yiddishPrint8GB.first?.model.id, "tesseract/tessdata-best-yid")
        let yiddishPrint8GBNC = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["yi"], scripts: ["hebrew"], kinds: [.printed], memoryGB: 8, allowNonCommercial: true)
        )
        XCTAssertEqual(yiddishPrint8GBNC.first?.model.id, "tesseract/tessdata-best-yid")

        // Hebrew/Yiddish print packs must NOT hijack medieval Hebrew handwriting (8 GB or 18 GB)
        // and must NOT hijack Qwen3.5-9B on 18 GB Macs for Hebrew/Yiddish print.
        let hebrewHW8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["he"], scripts: ["hebrew"], era: "medieval", kinds: [.handwritten], memoryGB: 8)
        )
        XCTAssertTrue(hebrewHW8GB.isEmpty)
        let hebrewHW18GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["he"], scripts: ["hebrew"], era: "medieval", kinds: [.handwritten], memoryGB: 18)
        )
        XCTAssertFalse(hebrewHW18GB.contains { $0.model.id == "tesseract/tessdata-best-heb" })
        XCTAssertFalse(hebrewHW18GB.contains { $0.model.id == "tesseract/tessdata-best-yid" })
        let hebrewPrint18GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["he"], scripts: ["hebrew"], kinds: [.printed], memoryGB: 18)
        )
        XCTAssertEqual(hebrewPrint18GB.first?.model.id, "mlx-community/Qwen3.5-9B-4bit")
        XCTAssertTrue(hebrewPrint18GB.contains { $0.model.id == "tesseract/tessdata-best-heb" })

        // Javanese jav1 surfaces for Javanese print on both 8 GB and 18 GB Macs, never for handwriting.
        let javanese8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["jv"], scripts: ["Java"], kinds: [.printed], memoryGB: 8)
        )
        XCTAssertEqual(javanese8GB.first?.model.id, "tesseract/tessdata-jav-java-jav1")
        let javanese18GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["jv"], scripts: ["Java"], kinds: [.printed], memoryGB: 18)
        )
        XCTAssertEqual(javanese18GB.first?.model.id, "tesseract/tessdata-jav-java-jav1")
        let javaneseHW8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["jv"], scripts: ["Java"], kinds: [.handwritten], memoryGB: 8)
        )
        XCTAssertTrue(javaneseHW8GB.isEmpty)

        // Indonesian & Latin newspaper column controls work on 8 GB Macs without hijacking general English print,
        // and Indonesian prefers ind ahead of generic Latin.
        let indoNews8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["id"], scripts: ["latin"], kinds: [.newspapers], memoryGB: 8)
        )
        XCTAssertEqual(indoNews8GB.first?.model.id, "tesseract/tessdata-best-ind")
        let indoNews8GBNC = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["id"], scripts: ["latin"], kinds: [.newspapers], memoryGB: 8, allowNonCommercial: true)
        )
        XCTAssertEqual(indoNews8GBNC.first?.model.id, "datalab-to/indra-ocr")
        let xhosaNews8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["xh"], scripts: ["latin"], kinds: [.newspapers], memoryGB: 8)
        )
        XCTAssertEqual(xhosaNews8GB.first?.model.id, "tesseract/tessdata-best-latin")
        XCTAssertFalse(english.contains { $0.model.id == "tesseract/tessdata-best-latin" })
        XCTAssertFalse(english.contains { $0.model.id == "tesseract/tessdata-best-ind" })

        // W52.proc-local-full-indra-and-script-router: Full Indra 1.2 runs on 8 GB+ Macs,
        // enforces Modified OpenRAIL-M click-through, and never hijacks 16+ GB VLMs.
        let indraNoNC8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["en"], scripts: ["latin"], kinds: [.printed], memoryGB: 8, allowNonCommercial: false)
        )
        XCTAssertFalse(indraNoNC8GB.contains { $0.model.id == "datalab-to/indra-ocr" })
        let indraNC8GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["en"], scripts: ["latin"], kinds: [.printed], memoryGB: 8, allowNonCommercial: true)
        )
        XCTAssertEqual(indraNC8GB.first?.model.id, "datalab-to/indra-ocr")
        let indraNC18GB = AtlasLocalModelRouter.recommend(
            for: .init(languages: ["en"], scripts: ["latin"], kinds: [.printed], memoryGB: 18, allowNonCommercial: true)
        )
        XCTAssertNotEqual(indraNC18GB.first?.model.id, "datalab-to/indra-ocr")
        XCTAssertTrue(indraNC18GB.contains { $0.model.id == "datalab-to/indra-ocr" })

        // W46.p30: Granite drops gu/ar and 12p-pilot NES; Kraken uses archival timings & 0 96-page-benchmark NES;
        // Tesseract caveats include Strict NES alongside word F1 / script purity.
        let granite = catalog.localModel(id: "ibm-granite/granite-docling-v2-2b-mlx")
        XCTAssertEqual(granite?.overallNES, 0)
        XCTAssertNil(granite?.printedNES)
        XCTAssertNil(granite?.typewrittenNES)
        XCTAssertFalse(granite?.strengthLanguages.contains("gu") ?? true)
        XCTAssertFalse(granite?.strengthLanguages.contains("ar") ?? true)

        for entry in catalog.localModels where entry.effectiveRuntimeKind == .krakenCPU {
            XCTAssertEqual(entry.handwrittenNES, 0, "\(entry.id) must not carry non-96-page-benchmark handwrittenNES")
            XCTAssertGreaterThanOrEqual(entry.secondsPerPage, 25.0, "\(entry.id) must use archival scan secondsPerPage")
        }
        XCTAssertEqual(catalog.localModel(id: "zenodo/kraken-ppocrv6-medium")?.secondsPerPage ?? 0, 140.3, accuracy: 0.1)
        XCTAssertTrue(catalog.localModel(id: "calfa-ai/hye-tesseract")?.overlapCaveat?.contains("29.1% Strict NES") ?? false)
        XCTAssertTrue(catalog.localModel(id: "tesseract/tessdata-jav-java-jav1")?.overlapCaveat?.contains("17.2% Strict NES") ?? false)
        XCTAssertTrue(catalog.localModel(id: "tesseract/tessdata-best-ind")?.overlapCaveat?.contains("4.1% Strict NES") ?? false)
    }
}
