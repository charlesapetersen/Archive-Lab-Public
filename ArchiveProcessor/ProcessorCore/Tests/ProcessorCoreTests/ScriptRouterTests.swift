import XCTest
@testable import ProcessorCore

final class ScriptRouterTests: XCTestCase {
    func testScriptGroupAloneDoesNotIdentifyASpecificLanguage() {
        for (group, specialist) in [("rtl", "tesseract/tessdata-best-heb"), ("cjk", "mayocream/manga-ocr")] {
            let evidence = ScriptPrePassEvidence(source: .indraScriptONNX, lineCount: 20,
                                                 scriptProbabilities: [group: 0.99], regionCoverage: [group: 1])
            let decision = ScriptRouter.evaluate(
                evidence: evidence, installedModelIDs: [specialist], runDefaultModelID: "apple-vision",
                memoryGB: 18, automaticRoutingEnabled: true, enabledStrata: [.rtlPrint, .cjkPrint]
            )
            XCTAssertNil(decision.activeModelID, group)
            XCTAssertEqual(decision.reason, .uncorroboratedScript)
        }
    }

    func testMixedCollectionCannotChooseAnUnverifiedLanguageSpecialist() {
        let cases = [
            ("rtl", ["ar", "he"], "tesseract/tessdata-best-heb"),
            ("cjk", ["zh", "ja"], "mayocream/manga-ocr"),
            ("rtl", ["ar", "ja"], "mayocream/manga-ocr"),
            ("world", ["fa"], "NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct"),
        ]
        for (group, languages, specialist) in cases {
            let evidence = ScriptPrePassEvidence(source: .indraScriptONNX, lineCount: 20,
                                                 scriptProbabilities: [group: 0.99], regionCoverage: [group: 1],
                                                 collectionLanguages: languages)
            let decision = ScriptRouter.evaluate(
                evidence: evidence, installedModelIDs: [specialist], runDefaultModelID: "apple-vision",
                memoryGB: 18, automaticRoutingEnabled: true, enabledStrata: [.rtlPrint, .cjkPrint, .worldScript]
            )
            XCTAssertNil(decision.activeModelID, "\(group): \(languages)")
        }
    }

    func testShadowModeLogsProposalWithoutChangingActiveReader() {
        let evidence = ScriptPrePassEvidence(
            source: .indraScriptONNX,
            lineCount: 18,
            scriptProbabilities: ["base": 0.01, "cjk": 0.01, "rtl": 0.97, "world": 0.01],
            regionCoverage: ["base": 0.05, "cjk": 0.0, "rtl": 0.95, "world": 0.0],
            pageKindHint: .printed,
            pageKindConfidence: 0.94,
            collectionLanguages: ["ar"],
            collectionScripts: ["arabic"]
        )
        let decision = ScriptRouter.evaluate(
            evidence: evidence,
            installedModelIDs: ["mlx-community/Qwen3.5-9B-4bit"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: false
        )
        XCTAssertEqual(decision.mode, .shadow)
        XCTAssertNil(decision.activeModelID)
        XCTAssertEqual(decision.shadowProposedModelID, "mlx-community/Qwen3.5-9B-4bit")
        XCTAssertEqual(decision.matchedStratum, .rtlPrint)
        XCTAssertEqual(decision.reason, .shadowOnly)
        XCTAssertTrue(decision.logSummary.contains("script-router[shadow]"))
        XCTAssertTrue(decision.logSummary.contains("rtl=0.97"))

        // U1: Demoted QARI-OCR v0.3 is never proposed for Arabic even when it is the only installed model.
        let demotedQari = ScriptRouter.evaluate(
            evidence: evidence,
            installedModelIDs: ["NAMAA-Space/Qari-OCR-v0.3-VL-2B-Instruct"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: true
        )
        XCTAssertNil(demotedQari.activeModelID)
        XCTAssertNil(demotedQari.shadowProposedModelID)
        XCTAssertEqual(demotedQari.reason, .noInstalledSpecialist)
    }

    func testExplicitUserOverrideAlwaysWinsOverAutomaticScriptRouting() {
        let evidence = ScriptPrePassEvidence(
            source: .indraScriptONNX,
            lineCount: 24,
            scriptProbabilities: ["base": 0.0, "cjk": 0.0, "rtl": 0.99, "world": 0.01],
            regionCoverage: ["base": 0.0, "cjk": 0.0, "rtl": 1.0, "world": 0.0],
            collectionLanguages: ["ar"],
            collectionScripts: ["arabic"]
        )
        let decision = ScriptRouter.evaluate(
            evidence: evidence,
            installedModelIDs: ["mlx-community/Qwen3-VL-8B-Instruct-4bit"],
            runDefaultModelID: "apple-vision",
            userOverrideModelID: "mlx-community/Qwen3.5-9B-4bit",
            memoryGB: 18,
            automaticRoutingEnabled: true
        )
        XCTAssertEqual(decision.activeModelID, "mlx-community/Qwen3.5-9B-4bit")
        XCTAssertEqual(decision.reason, .userOverride)
    }

    func testLatinTitleOnJapanesePageDoesNotSendPageToLatinReader() {
        // 12% Latin title, 88% CJK body -> dominantGroup must be CJK, not base.
        let evidence = ScriptPrePassEvidence(
            source: .indraScriptONNX,
            lineCount: 15,
            scriptProbabilities: ["base": 0.08, "cjk": 0.91, "rtl": 0.0, "world": 0.01],
            regionCoverage: ["base": 0.12, "cjk": 0.88, "rtl": 0.0, "world": 0.0],
            collectionLanguages: ["ja"],
            collectionScripts: ["japanese"]
        )
        XCTAssertEqual(evidence.dominantGroup, .cjk)
        let decision = ScriptRouter.evaluate(
            evidence: evidence,
            installedModelIDs: ["mlx-community/Qwen3-VL-8B-Instruct-4bit"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: true,
            enabledStrata: [.cjkPrint]
        )
        XCTAssertEqual(decision.activeModelID, "mlx-community/Qwen3-VL-8B-Instruct-4bit")
        XCTAssertEqual(decision.matchedStratum, .cjkPrint)
        XCTAssertEqual(decision.reason, .routedDemonstratedStratum)
    }

    func testVerticalCJKWarningRoutesToInstalledVerticalReaderWhenEnabled() {
        let jpEvidence = ScriptPrePassEvidence(
            source: .combined,
            lineCount: 12,
            scriptProbabilities: ["base": 0.45, "cjk": 0.50, "rtl": 0.02, "world": 0.03],
            regionCoverage: ["base": 0.40, "cjk": 0.60, "rtl": 0.0, "world": 0.0],
            verticalProbability: 0.92,
            verticalGeometryWarning: true,
            collectionLanguages: ["ja"],
            collectionScripts: ["japanese"]
        )
        let shadow = ScriptRouter.evaluate(
            evidence: jpEvidence,
            installedModelIDs: ["yuta1984/honkoku-ocr"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: false
        )
        XCTAssertNil(shadow.activeModelID)
        XCTAssertEqual(shadow.shadowProposedModelID, "yuta1984/honkoku-ocr")
        XCTAssertEqual(shadow.reason, .shadowOnly)

        let active = ScriptRouter.evaluate(
            evidence: jpEvidence,
            installedModelIDs: ["yuta1984/honkoku-ocr"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: true,
            enabledStrata: [.verticalCJK]
        )
        XCTAssertEqual(active.activeModelID, "yuta1984/honkoku-ocr")
        XCTAssertEqual(active.matchedStratum, .verticalCJK)
        XCTAssertEqual(active.reason, .routedDemonstratedStratum)

        // Vertical Chinese must NEVER route to Japanese-only Honkoku even if installed.
        let zhEvidence = ScriptPrePassEvidence(
            source: .combined,
            lineCount: 12,
            scriptProbabilities: ["base": 0.10, "cjk": 0.88, "rtl": 0.01, "world": 0.01],
            regionCoverage: ["base": 0.10, "cjk": 0.90, "rtl": 0.0, "world": 0.0],
            verticalProbability: 0.92,
            verticalGeometryWarning: true,
            collectionLanguages: ["zh"],
            collectionScripts: ["chinese"]
        )
        let zhDecision = ScriptRouter.evaluate(
            evidence: zhEvidence,
            installedModelIDs: ["yuta1984/honkoku-ocr", "mayocream/manga-ocr"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: true,
            enabledStrata: [.verticalCJK]
        )
        XCTAssertNil(zhDecision.activeModelID)
        XCTAssertEqual(zhDecision.reason, .noInstalledSpecialist)
    }

    func testWeakMixedUnknownOrUninstalledRetainsDefault() {
        // Mixed 55/45 page retains default.
        let mixed = ScriptPrePassEvidence(
            source: .indraScriptONNX,
            lineCount: 10,
            scriptProbabilities: ["base": 0.45, "cjk": 0.55, "rtl": 0.0, "world": 0.0],
            regionCoverage: ["base": 0.45, "cjk": 0.55, "rtl": 0.0, "world": 0.0]
        )
        let mixedDecision = ScriptRouter.evaluate(
            evidence: mixed,
            installedModelIDs: ["mlx-community/Qwen3-VL-8B-Instruct-4bit"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: true
        )
        XCTAssertNil(mixedDecision.activeModelID)
        XCTAssertEqual(mixedDecision.reason, .weakOrMixedScript)

        // World script without corroborating collection script retains default.
        let uncorroboratedWorld = ScriptPrePassEvidence(
            source: .indraScriptONNX,
            lineCount: 10,
            scriptProbabilities: ["base": 0.01, "cjk": 0.01, "rtl": 0.01, "world": 0.97],
            regionCoverage: ["base": 0.0, "cjk": 0.0, "rtl": 0.0, "world": 1.0]
        )
        let worldDecision = ScriptRouter.evaluate(
            evidence: uncorroboratedWorld,
            installedModelIDs: ["altslate/indic-ocr-0.9b"],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: true,
            enabledStrata: [.worldScript]
        )
        XCTAssertNil(worldDecision.activeModelID)
        XCTAssertEqual(worldDecision.reason, .uncorroboratedScript)

        // RTL with no installed specialist retains default.
        let rtlNoPack = ScriptPrePassEvidence(
            source: .indraScriptONNX,
            lineCount: 10,
            scriptProbabilities: ["base": 0.0, "cjk": 0.0, "rtl": 0.99, "world": 0.01],
            regionCoverage: ["base": 0.0, "cjk": 0.0, "rtl": 1.0, "world": 0.0],
            collectionLanguages: ["he"],
            collectionScripts: ["hebrew"]
        )
        let noPackDecision = ScriptRouter.evaluate(
            evidence: rtlNoPack,
            installedModelIDs: [],
            runDefaultModelID: "apple-vision",
            memoryGB: 18,
            automaticRoutingEnabled: true
        )
        XCTAssertNil(noPackDecision.activeModelID)
        XCTAssertEqual(noPackDecision.reason, .noInstalledSpecialist)
    }

    func testIndraProbeJSONAndGeometryControlParsing() {
        let json = """
        {
          "line_count": 8,
          "script_probabilities": {"base": 0.01, "cjk": 0.01, "rtl": 0.97, "world": 0.01},
          "region_coverage": {"base": 0.0, "cjk": 0.0, "rtl": 1.0, "world": 0.0},
          "vertical_probability": 0.02,
          "rtl_probability": 0.97,
          "rtl_coverage": 1.0,
          "handwriting_line_fraction": 0.125
        }
        """.data(using: .utf8)!
        let ev = ScriptPrePassEvidence.fromIndraProbeJSON(json, pageKindHint: .printed, pageKindConfidence: 0.92)
        XCTAssertNotNil(ev)
        XCTAssertEqual(ev?.dominantGroup, .rtl)
        XCTAssertEqual(ev?.lineCount, 8)
        XCTAssertEqual(ev?.handwritingLineFraction ?? -1, 0.125, accuracy: 1e-6)

        let control = ScriptPrePassEvidence.fromGeometryControl(
            text: "歴史的文書のデジタルアーカイブ\n東京大学史料編纂所所蔵文書\n明治三十五年十二月二十八日",
            verticalGeometryWarning: false
        )
        XCTAssertEqual(control.source, .geometryAndTextControl)
        XCTAssertEqual(control.dominantGroup, .cjk)
        XCTAssertEqual(control.lineCount, 3)
        XCTAssertGreaterThan(control.dominantProbability, 0.95)
    }
}
