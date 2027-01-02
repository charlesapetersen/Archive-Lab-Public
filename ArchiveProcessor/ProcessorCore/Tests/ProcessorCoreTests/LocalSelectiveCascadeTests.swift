import Foundation
import XCTest
@testable import ProcessorCore

final class LocalSelectiveCascadeTests: XCTestCase {

    func testWhitespaceWordCoverageDoesNotTreatCJKAsMissingText() {
        let text = "檔案館保存歷史文獻與研究資料\n地方史紀錄包含街道地圖與通信"
        let decision = LocalSelectiveCascade.evaluate(signals: .init(
            firstModelID: "vision", firstOutcome: .usable, firstText: text, expectedWordCount: 160,
            installedLocalModelIDs: ["ovisocr3"], candidateOrder: ["ovisocr3"]
        ), mode: .active)
        XCTAssertEqual(decision.trigger, .none)
    }

    func testVerticalPageDoesNotUseGeneralFallbackOrShadowProposalInActiveMode() {
        let evidence = ScriptPrePassEvidence(
            source: .combined, lineCount: 18, scriptProbabilities: ["cjk": 0.96],
            regionCoverage: ["cjk": 0.96], verticalProbability: 0.92, verticalGeometryWarning: true,
            collectionLanguages: ["ja"], collectionScripts: ["japanese"]
        )
        let honkoku = "yuta1984/honkoku-ocr"
        let ovis = "ATH-MaaS/OvisOCR3"
        let installed: Set<String> = [honkoku, ovis]
        let script = ScriptRouter.evaluate(
            evidence: evidence, installedModelIDs: installed, runDefaultModelID: "vision",
            memoryGB: 18, automaticRoutingEnabled: false
        )
        XCTAssertEqual(script.shadowProposedModelID, honkoku)

        let signals = LocalSelectiveCascade.PageSignals(
            firstModelID: "vision", firstOutcome: .usable, firstText: "檔案館保存歷史文獻",
            visionLineConfidence: 0.96, isPrintedTypedPhoto: true, scriptDecision: script,
            layoutDisorderScore: 0.90, installedLocalModelIDs: installed, candidateOrder: [ovis]
        )
        let shadow = LocalSelectiveCascade.evaluate(signals: signals, mode: .shadow)
        XCTAssertEqual(shadow.candidateSpecialistID, honkoku)
        XCTAssertFalse(shadow.willExecute)

        let active = LocalSelectiveCascade.evaluate(signals: signals, mode: .active)
        XCTAssertNil(active.candidateSpecialistID)
        XCTAssertFalse(active.willExecute)

        let failed = LocalSelectiveCascade.evaluate(signals: .init(
            firstModelID: "vision", firstOutcome: .timeout, scriptDecision: script,
            installedLocalModelIDs: installed, candidateOrder: [ovis]
        ), mode: .active)
        XCTAssertFalse(failed.willExecute)
    }

    func testReducedConsecutiveRepetitionCanImproveTiedScore() {
        let unique = (1...12).map { "entry\($0)" }
        let first = (Array(repeating: "repeat", count: 4) + unique).joined(separator: "\n")
        let candidate = (unique.prefix(4).flatMap { ["repeat", $0] } + unique.dropFirst(4)).joined(separator: "\n")
        XCTAssertTrue(LocalSelectiveCascade.evaluateAcceptance(
            trigger: .repetitionLoop, firstText: first, firstOutcome: .usable,
            candidateText: candidate, candidateOutcome: .usable
        ).accepted)
    }

    func testShadowModeDefaultEvaluatesWithoutExecuting() {
        let signals = LocalSelectiveCascade.PageSignals(
            firstModelID: "apple-vision",
            firstOutcome: .usable,
            firstText: "The quick brown fox jumps over the lazy dog in archival print.",
            visionLineConfidence: 0.96,
            isPrintedTypedPhoto: true,
            installedLocalModelIDs: ["ovisocr3"],
            candidateOrder: ["ovisocr3"]
        )
        let decision = LocalSelectiveCascade.evaluate(signals: signals, mode: .shadow)
        XCTAssertEqual(decision.mode, .shadow)
        XCTAssertTrue(decision.shouldTrigger)
        XCTAssertFalse(decision.willExecute, "Shadow mode must never execute a second read")
        XCTAssertEqual(decision.trigger, .lowCalibratedConfidence)
        XCTAssertEqual(decision.candidateSpecialistID, "ovisocr3")
        XCTAssertTrue(decision.preservesFirstOnFailure)
    }

    func testUserOverrideIsUnconditionallyAuthoritative() {
        let signals = LocalSelectiveCascade.PageSignals(
            firstModelID: "apple-vision",
            firstOutcome: .empty,
            userOverrideModelID: "apple-vision",
            installedLocalModelIDs: ["ovisocr3", "qwen3.5-9b"],
            candidateOrder: ["ovisocr3"]
        )
        let decision = LocalSelectiveCascade.evaluate(signals: signals, mode: .active)
        XCTAssertFalse(decision.shouldTrigger)
        XCTAssertFalse(decision.willExecute)
        XCTAssertEqual(decision.trigger, .none)
    }

    func testDeliberateSparseAbstentionNeverTriggersReread() {
        let signals = LocalSelectiveCascade.PageSignals(
            firstModelID: "paddleocr-vl-1.8-8bit",
            firstOutcome: .deliberateSparseAbstention,
            firstText: "",
            installedLocalModelIDs: ["ovisocr3"],
            candidateOrder: ["ovisocr3"]
        )
        let decision = LocalSelectiveCascade.evaluate(signals: signals, mode: .active)
        XCTAssertFalse(decision.shouldTrigger)
        XCTAssertFalse(decision.willExecute)
        XCTAssertEqual(decision.trigger, .none)
    }

    func testFailureTriggersInstalledSpecialistInActiveMode() {
        let signals = LocalSelectiveCascade.PageSignals(
            firstModelID: "lightonocr-3-4b",
            firstOutcome: .cappedOrCutOff,
            firstErrorCode: "length",
            installedLocalModelIDs: ["lightonocr-3-4b", "ovisocr3"],
            candidateOrder: ["lightonocr-3-4b", "ovisocr3"]
        )
        let decision = LocalSelectiveCascade.evaluate(signals: signals, mode: .active)
        XCTAssertTrue(decision.shouldTrigger)
        XCTAssertTrue(decision.willExecute)
        XCTAssertEqual(decision.trigger, .failure)
        XCTAssertEqual(decision.candidateSpecialistID, "ovisocr3")
        XCTAssertTrue(decision.failureOnlyWouldTrigger)
    }

    func testRepetitionLoopTriggersAndAcceptanceRequiresReduction() {
        let loopingText = Array(repeating: "The archival record continues without change on line one.", count: 6).joined(separator: "\n")
        let signals = LocalSelectiveCascade.PageSignals(
            firstModelID: "ovisocr2",
            firstOutcome: .usable,
            firstText: loopingText,
            installedLocalModelIDs: ["ovisocr2", "ovisocr3"],
            candidateOrder: ["ovisocr3"]
        )
        let decision = LocalSelectiveCascade.evaluate(signals: signals, mode: .active)
        XCTAssertTrue(decision.shouldTrigger)
        XCTAssertEqual(decision.trigger, .repetitionLoop)
        XCTAssertEqual(decision.candidateSpecialistID, "ovisocr3")

        let cleanCandidate = "Line one of the archival letter.\nLine two with distinct historical details.\nLine three signed in Boston."
        let accepted = LocalSelectiveCascade.evaluateAcceptance(
            trigger: .repetitionLoop,
            firstText: loopingText,
            firstOutcome: .usable,
            candidateText: cleanCandidate,
            candidateOutcome: .usable
        )
        XCTAssertTrue(accepted.accepted)

        // A tiny 2-word fragment must NOT replace a looping transcript with >= 8 unique words.
        let fragment = LocalSelectiveCascade.evaluateAcceptance(
            trigger: .repetitionLoop,
            firstText: loopingText,
            firstOutcome: .usable,
            candidateText: "Two words",
            candidateOutcome: .usable
        )
        XCTAssertFalse(fragment.accepted, "Must reject fragment that loses non-repeated evidence")

        // Even when primary failed, a looping candidate must be rejected.
        let loopingRecovery = LocalSelectiveCascade.evaluateAcceptance(
            trigger: .failure,
            firstText: nil,
            firstOutcome: .timeout,
            candidateText: loopingText,
            candidateOutcome: .usable
        )
        XCTAssertFalse(loopingRecovery.accepted, "Must reject looping candidate even on failure recovery")

        let failedCandidate = LocalSelectiveCascade.evaluateAcceptance(
            trigger: .repetitionLoop,
            firstText: loopingText,
            firstOutcome: .usable,
            candidateText: nil,
            candidateOutcome: .timeout
        )
        XCTAssertFalse(failedCandidate.accepted, "Must preserve usable first text when candidate fails")
    }

    func testCoverageShortfallTriggersOnlyBelowCalibratedRatio() {
        let shortText = "Header only"
        let shortfall = LocalSelectiveCascade.PageSignals(
            firstModelID: "indra-tiny",
            firstOutcome: .usable,
            firstText: shortText,
            expectedWordCount: 40,
            installedLocalModelIDs: ["qwen3.5-9b"],
            candidateOrder: ["qwen3.5-9b"]
        )
        let decision = LocalSelectiveCascade.evaluate(signals: shortfall, mode: .active)
        XCTAssertTrue(decision.shouldTrigger)
        XCTAssertEqual(decision.trigger, .coverageShortfall)

        // Healthy reading with 30/40 words (0.75 >= 0.45) must NOT trigger.
        let healthyText = (1...30).map { "word\($0)" }.joined(separator: " ")
        let healthy = LocalSelectiveCascade.PageSignals(
            firstModelID: "lightonocr-3-4b",
            firstOutcome: .usable,
            firstText: healthyText,
            expectedWordCount: 40,
            installedLocalModelIDs: ["ovisocr3"],
            candidateOrder: ["ovisocr3"]
        )
        let noTrigger = LocalSelectiveCascade.evaluate(signals: healthy, mode: .active)
        XCTAssertFalse(noTrigger.shouldTrigger)
        XCTAssertEqual(noTrigger.trigger, .none)
    }

    func testCorroboratedScriptSpecialistTriggersAndProtectsAgainstTruncation() {
        let evidence = ScriptPrePassEvidence(
            source: .indraScriptONNX,
            lineCount: 18,
            scriptProbabilities: ["base": 0.02, "cjk": 0.96, "rtl": 0.01, "world": 0.01],
            regionCoverage: ["base": 0.04, "cjk": 0.96, "rtl": 0.0, "world": 0.0],
            verticalProbability: 0.92,
            verticalGeometryWarning: true,
            collectionLanguages: ["ja"],
            collectionScripts: ["japanese"]
        )
        let scriptDecision = ScriptRouter.evaluate(
            evidence: evidence,
            installedModelIDs: ["lightonocr-3-4b", "yuta1984/honkoku-ocr"],
            runDefaultModelID: "lightonocr-3-4b",
            memoryGB: 18,
            automaticRoutingEnabled: true
        )
        let recommended = scriptDecision.activeModelID ?? scriptDecision.shadowProposedModelID
        XCTAssertEqual(recommended, "yuta1984/honkoku-ocr")

        let firstText = (1...30).map { "garbled\($0)" }.joined(separator: " ")
        let signals = LocalSelectiveCascade.PageSignals(
            firstModelID: "lightonocr-3-4b",
            firstOutcome: .usable,
            firstText: firstText,
            scriptDecision: scriptDecision,
            installedLocalModelIDs: ["lightonocr-3-4b", "yuta1984/honkoku-ocr"],
            candidateOrder: ["yuta1984/honkoku-ocr"]
        )
        let decision = LocalSelectiveCascade.evaluate(signals: signals, mode: .active)
        XCTAssertTrue(decision.shouldTrigger)
        XCTAssertEqual(decision.trigger, .scriptSpecialist)
        XCTAssertEqual(decision.candidateSpecialistID, "yuta1984/honkoku-ocr")

        // Truncated specialist reply (3 words vs 30) must be rejected to keep usable first text.
        let truncated = LocalSelectiveCascade.evaluateAcceptance(
            trigger: .scriptSpecialist,
            firstText: firstText,
            firstOutcome: .usable,
            candidateText: "only three words",
            candidateOutcome: .usable
        )
        XCTAssertFalse(truncated.accepted)
    }

    func testCircuitBreakerCapsOptionalShare() {
        let breaker = LocalSelectiveCascade.CircuitBreaker(
            calibration: LocalSelectiveCascade.Calibration(maxOptionalShare: 0.25, freeOptionalEscalations: 2)
        )
        for i in 1...8 { breaker.notePage("p\(i)") }
        XCTAssertTrue(breaker.admitOptional().allowed)
        XCTAssertTrue(breaker.admitOptional().allowed)
        // 2/8 = 25% reached -> 3rd optional escalation denied.
        XCTAssertFalse(breaker.admitOptional().allowed)
    }

    func testResumeStartsWithPriorOptionalAdmissions() {
        let breaker = LocalSelectiveCascade.CircuitBreaker(
            calibration: .init(maxOptionalShare: 0.25, freeOptionalEscalations: 2),
            seenPages: Set((1...8).map { "page-\($0)" }), optionalEscalations: 2
        )
        XCTAssertFalse(breaker.admitOptional().allowed)
        breaker.notePage("page-9")
        XCTAssertTrue(breaker.admitOptional().allowed)
    }

    func testBaselineCountersTrackShadowAndActiveMetrics() {
        var counters = LocalSelectiveCascade.BaselineCounters()
        let shadowSignals = LocalSelectiveCascade.PageSignals(
            firstModelID: "apple-vision",
            firstOutcome: .usable,
            firstText: "Some archival text.",
            visionLineConfidence: 0.97,
            isPrintedTypedPhoto: true,
            installedLocalModelIDs: ["ovisocr3"],
            candidateOrder: ["ovisocr3"]
        )
        let shadowDecision = LocalSelectiveCascade.evaluate(signals: shadowSignals, mode: .shadow)
        counters.record(decision: shadowDecision)
        XCTAssertEqual(counters.totalPages, 1)
        XCTAssertEqual(counters.selectiveCascadeTriggers, 1)
        XCTAssertEqual(counters.failureOnlyTriggers, 0)
        XCTAssertEqual(counters.executedRereads, 0)
    }
}
