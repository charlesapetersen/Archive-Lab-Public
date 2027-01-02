import XCTest

final class ContainerDetectionInputsTests: XCTestCase {
    /// W50.beta2-proc-r5-gaps-before-r6: an OCR-failed sparse label photo still reaches container detection.
    func testOCRFailedPhotoStillReachesContainerDetection() {
        XCTAssertTrue(ContainerDetectionInputs.isOffered(ocrSucceededWithResult: false, ocrFailed: true))
        XCTAssertTrue(ContainerDetectionInputs.isOffered(ocrSucceededWithResult: true, ocrFailed: false))
    }

    func testPendingOrRemovedOrResultlessPhotosAreNotOffered() {
        XCTAssertFalse(ContainerDetectionInputs.isOffered(ocrSucceededWithResult: false, ocrFailed: false))
    }

    /// W49.proc-s302-verify (S-303): a failed stage or unavailable reader must not persist empty readings.
    func testStageOutcomeRefusesPersistAndWarnsWhenStageThrowsOrReaderUnavailableOrFails() {
        let threw = ContainerDetectionInputs.StageOutcome.evaluate(
            candidateCount: 2, stageThrew: true, readerUnavailableCount: 0, failedReadCount: 0)
        XCTAssertFalse(threw.shouldPersistReadings)
        XCTAssertNotNil(threw.warningMessage)

        let unavailable = ContainerDetectionInputs.StageOutcome.evaluate(
            candidateCount: 2, stageThrew: false, readerUnavailableCount: 2, failedReadCount: 0)
        XCTAssertFalse(unavailable.shouldPersistReadings)
        XCTAssertNotNil(unavailable.warningMessage)

        let failed = ContainerDetectionInputs.StageOutcome.evaluate(
            candidateCount: 2, stageThrew: false, readerUnavailableCount: 0, failedReadCount: 1)
        XCTAssertFalse(failed.shouldPersistReadings)
        XCTAssertNotNil(failed.warningMessage)

        let cleanZero = ContainerDetectionInputs.StageOutcome.evaluate(
            candidateCount: 0, stageThrew: false, readerUnavailableCount: 0, failedReadCount: 0)
        XCTAssertTrue(cleanZero.shouldPersistReadings)
        XCTAssertNil(cleanZero.warningMessage)

        let cleanRead = ContainerDetectionInputs.StageOutcome.evaluate(
            candidateCount: 2, stageThrew: false, readerUnavailableCount: 0, failedReadCount: 0)
        XCTAssertTrue(cleanRead.shouldPersistReadings)
        XCTAssertNil(cleanRead.warningMessage)
    }

    /// W52.proc-box-folder-gemma-ocr: prefer Gemma 3 12B verbatim `label_text` over Apple Vision when present,
    /// falling back to Apple Vision -> formatted Gemma fields -> empty string.
    func testContainerLabelTextPrefersGemmaVerbatimThenVisionThenFields() {
        let gemmaFirst = ContainerDetectionInputs.containerLabelText(
            gemmaLabelText: "  HARVARD UNIVERSITY ARCHIVES\nBox 8 of 14  ",
            visionText: "GARBLED VISION",
            fields: [.repository: "Harvard University Archives"])
        XCTAssertEqual(gemmaFirst.text, "HARVARD UNIVERSITY ARCHIVES\nBox 8 of 14")
        XCTAssertTrue(gemmaFirst.usedGemma)

        let visionFallback = ContainerDetectionInputs.containerLabelText(
            gemmaLabelText: "   \n ",
            visionText: "BOX 14\nJoel Dean Papers",
            fields: [.collectionTitle: "Joel Dean Papers"])
        XCTAssertEqual(visionFallback.text, "BOX 14\nJoel Dean Papers")
        XCTAssertFalse(visionFallback.usedGemma)

        let fieldsFallback = ContainerDetectionInputs.containerLabelText(
            gemmaLabelText: nil,
            visionText: "  ",
            fields: [.repository: "Hoover Institution", .folder: "Folder 3"])
        XCTAssertEqual(fieldsFallback.text, "Hoover Institution\nFolder 3")
        XCTAssertTrue(fieldsFallback.usedGemma)

        let blank = ContainerDetectionInputs.containerLabelText(
            gemmaLabelText: nil, visionText: "", fields: [:])
        XCTAssertEqual(blank.text, "")
        XCTAssertFalse(blank.usedGemma)
    }
}
