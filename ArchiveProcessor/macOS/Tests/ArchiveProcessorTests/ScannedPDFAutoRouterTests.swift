#if DEBUG
import Foundation
import ProcessorCore
import XCTest

/// W50.beta2-proc-r8-flexible-local-atlas (F13 & F29):
/// Verifies mixed-batch item-kind/page-kind auto-routing in Scanned PDFs and checkpoint fingerprinting.
final class ScannedPDFAutoRouterTests: XCTestCase {
    private let qwen9ID = "mlx-community/Qwen3.5-9B-4bit"
    private let lightOnID = "prithivMLmods/LightOnOCR-3-4B-MLX/8bit"
    private let ovisID = "ATH-MaaS/OvisOCR3"
    private let ememID = "ememdev/emem-indic-ocr-v1"

    func testMixedBatchLocalRoutingDistinguishesTypewrittenHandwrittenPrintedAndNewspapers() {
        let installed: Set<String> = [qwen9ID, lightOnID, ovisID]
        let map = AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: true,
            defaultReaderTag: "appleVision",
            defaultReadsOnThisMac: true,
            explicitOverrides: [:],
            installedModelIDs: installed,
            memoryGB: 24,
            pagesStayOnMac: true
        )

        // Typewritten stays on Apple Vision (matches defaultReaderTag, so omitted from overrides map).
        XCTAssertNil(map[.typewritten])
        XCTAssertEqual(
            AtlasLocalModelRouter.scannedPDFReaderTag(
                for: .typewritten,
                defaultReaderTag: "appleVision",
                defaultReadsOnThisMac: true,
                installedModelIDs: installed,
                memoryGB: 24,
                pagesStayOnMac: true
            ),
            "appleVision"
        )

        // Handwritten routes to LightOnOCR-3 4B (strongest local handwriting model).
        XCTAssertEqual(map[.handwritten], "managed|\(lightOnID)")

        // Qwen3.5 9B stays the generalist for printed, forms, and newspapers (OvisOCR3 does not beat it on a 0.12 pp noise gap; F29).
        XCTAssertEqual(map[.printed], "managed|\(qwen9ID)")
        XCTAssertEqual(map[.forms], "managed|\(qwen9ID)")
        XCTAssertEqual(map[.newspapers], "managed|\(qwen9ID)")
    }

    func testNewspapersCanKeepMainReaderWhenPrintedBooksUseAnotherReader() {
        let main = "managed|\(lightOnID)"
        let map = AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: true,
            defaultReaderTag: main,
            defaultReadsOnThisMac: true,
            installedModelIDs: [qwen9ID, lightOnID],
            memoryGB: 24,
            languages: ["sv"]
        )
        XCTAssertEqual(map[.printed], "managed|\(qwen9ID)")
        XCTAssertEqual(map[.newspapers], main)
    }

    func testIndicScriptPrintRoutesToInstalledEmemSpecialist() {
        let installed: Set<String> = [qwen9ID, ememID]
        let printedTag = AtlasLocalModelRouter.scannedPDFReaderTag(
            for: .printed,
            defaultReaderTag: "appleVision",
            defaultReadsOnThisMac: true,
            installedModelIDs: installed,
            memoryGB: 24,
            pagesStayOnMac: true,
            languages: ["kn"],
            scripts: ["Knda"]
        )
        XCTAssertEqual(printedTag, "managed|\(ememID)")

        // Handwritten Kannada must NOT route to emem Indic (print-only specialist).
        let handwrittenTag = AtlasLocalModelRouter.scannedPDFReaderTag(
            for: .handwritten,
            defaultReaderTag: "appleVision",
            defaultReadsOnThisMac: true,
            installedModelIDs: installed,
            memoryGB: 24,
            pagesStayOnMac: true,
            languages: ["kn"],
            scripts: ["Knda"]
        )
        XCTAssertNotEqual(handwrittenTag, "managed|\(ememID)")
    }

    func testExplicitPageKindOverrideTakesPrecedenceOverAutoRouting() {
        let installed: Set<String> = [qwen9ID, lightOnID, ovisID]
        let map = AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: true,
            defaultReaderTag: "appleVision",
            defaultReadsOnThisMac: true,
            explicitOverrides: [.printed: "managed|\(ovisID)"],
            installedModelIDs: installed,
            memoryGB: 24,
            pagesStayOnMac: true
        )

        XCTAssertEqual(map[.printed], "managed|\(ovisID)")
        XCTAssertEqual(map[.handwritten], "managed|\(lightOnID)")
    }

    func testOffMacSubscriptionDefaultOffloadsTypewrittenToAppleVision() {
        let installed: Set<String> = [qwen9ID, lightOnID]
        let map = AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: true,
            defaultReaderTag: "localAgentTool|claude",
            defaultReadsOnThisMac: false,
            explicitOverrides: [:],
            installedModelIDs: installed,
            memoryGB: 24,
            pagesStayOnMac: false
        )

        XCTAssertEqual(map[.typewritten], "appleVision")
        XCTAssertNil(map[.handwritten], "Stronger off-Mac subscription stays active for handwriting")
        XCTAssertNil(map[.newspapers], "Stronger off-Mac subscription stays active for newspapers")
        XCTAssertNil(map[.printed], "Stronger off-Mac subscription stays active for printed books")
    }

    func testAutoRouteDisabledReturnsOnlyExplicitOverrides() {
        let map = AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: false,
            defaultReaderTag: "appleVision",
            defaultReadsOnThisMac: true,
            explicitOverrides: [.handwritten: "managed|\(qwen9ID)"],
            installedModelIDs: [qwen9ID, lightOnID],
            memoryGB: 24,
            pagesStayOnMac: true
        )
        XCTAssertEqual(map, [.handwritten: "managed|\(qwen9ID)"])
    }

    func testAutoRouteChangesCheckpointFingerprintAndMarksBuiltInUsed() {
        var off = ScannedPDFSettings(readerTag: "managed|\(qwen9ID)")
        off.autoRouteByItemKind = false
        XCTAssertFalse(off.readsAnyPageBuiltIn)

        var on = off
        on.autoRouteByItemKind = true
        XCTAssertTrue(on.readsAnyPageBuiltIn)

        let fpOff = ScannedPDFCheckpointKey.fingerprint(
            settings: off, readerName: "Qwen3.5 9B", spreads: nil, rebuild: true
        )
        let fpOn = ScannedPDFCheckpointKey.fingerprint(
            settings: on, readerName: "Qwen3.5 9B", spreads: nil, rebuild: true
        )
        XCTAssertNotEqual(fpOff, fpOn)
    }

    func testFallbackRoutingKindPreservesNewspapersFallbackToPrinted() {
        XCTAssertEqual(AtlasLocalModelRouter.fallbackRoutingKind(for: .newspapers), .printed)
        XCTAssertEqual(AtlasLocalModelRouter.fallbackRoutingKind(for: .clippings), .printed)
        XCTAssertEqual(AtlasLocalModelRouter.fallbackRoutingKind(for: .registers), .forms)
        XCTAssertEqual(AtlasLocalModelRouter.fallbackRoutingKind(for: .mixed), .handwritten)
        XCTAssertEqual(AtlasLocalModelRouter.fallbackRoutingKind(for: .handwritten), .handwritten)
    }

    func testPrintOnlySpecialistAloneNeverHandlesHandwriting() {
        let onlyEmem: Set<String> = [ememID]
        let handwrittenTag = AtlasLocalModelRouter.scannedPDFReaderTag(
            for: .handwritten,
            defaultReaderTag: "appleVision",
            defaultReadsOnThisMac: true,
            installedModelIDs: onlyEmem,
            memoryGB: 24,
            pagesStayOnMac: true,
            languages: ["kn"],
            scripts: ["Knda"]
        )
        XCTAssertEqual(handwrittenTag, "appleVision")
    }

    func testExplicitMainReaderOverrideSurvivesPersistenceWhenAutoRouteEnabled() throws {
        var s = ScannedPDFSettings(readerTag: "appleVision")
        s.autoRouteByItemKind = true
        s.setPageKindReaderTag("appleVision", for: .printed)
        XCTAssertEqual(s.activePageKindReaderTags[.printed], "appleVision")

        let data = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(ScannedPDFSettings.self, from: data)
        XCTAssertTrue(decoded.autoRouteByItemKind)
        XCTAssertEqual(decoded.activePageKindReaderTags[.printed], "appleVision")

        let map = AtlasLocalModelRouter.scannedPDFKindReaderTags(
            autoRoute: true,
            defaultReaderTag: decoded.readerTag,
            defaultReadsOnThisMac: true,
            explicitOverrides: decoded.activePageKindReaderTags,
            installedModelIDs: [qwen9ID, lightOnID],
            memoryGB: 24,
            pagesStayOnMac: true
        )
        // Printed was explicitly pinned to Apple Vision (the default reader), so it is NOT overridden to Qwen.
        XCTAssertNil(map[.printed])
        XCTAssertEqual(map[.handwritten], "managed|\(lightOnID)")
    }

    func testCheckpointFingerprintIgnoresSpellingCorrectionWhenNoResolvedRouteUsesBuiltIn() {
        var s = ScannedPDFSettings(readerTag: "direct|OpenRouter|some/model")
        s.autoRouteByItemKind = true
        s.setPageKindReaderTag("managed|\(qwen9ID)", for: .typewritten)
        XCTAssertFalse(s.readsAnyPageBuiltIn)

        let resolvedReaders = ["typewritten": "managed|\(qwen9ID)|Qwen3.5 9B"]
        s.languageCorrection = true
        let fpTrue = ScannedPDFCheckpointKey.makeFingerprint(
            settings: s, readerName: "OpenRouter", pageKindReaders: resolvedReaders, spreads: nil, rebuild: true
        )
        s.languageCorrection = false
        let fpFalse = ScannedPDFCheckpointKey.makeFingerprint(
            settings: s, readerName: "OpenRouter", pageKindReaders: resolvedReaders, spreads: nil, rebuild: true
        )
        XCTAssertNil(fpTrue.languageCorrection)
        XCTAssertEqual(fpTrue, fpFalse)
    }
}
#endif
