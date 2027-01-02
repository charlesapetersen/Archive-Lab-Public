import Foundation
import ArchiveCore

/// Which job states can take an early box or folder classification after page OCR completes.
/// A sparse marker can retain its classification even if its page transcription failed.
enum ContainerDetectionInputs {
    /// Format Gemma 3 12B's structured container label fields into readable plain text when Apple Vision
    /// returned no text (for example, a faint or handwritten box/folder label).
    static func formattedLabelText(from fields: [ContainerField: String]) -> String? {
        var lines: [String] = []
        var seen = Set<String>()
        for field in ContainerField.allCases {
            guard let raw = fields[field]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if seen.insert(raw).inserted {
                lines.append(raw)
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Resolve non-nil plain-text OCR for a confirmed box or folder photo:
    /// 1. Gemma 3 12B's verbatim `label_text` whenever Gemma ran and returned text (W52.proc-box-folder-gemma-ocr);
    /// 2. Apple Vision's reading as fallback when Gemma did not return verbatim text;
    /// 3. Gemma 3 12B's formatted structured fields if both verbatim text and Apple Vision are empty;
    /// 4. `""` so a blank/unreadable label marker never fails and forces retries.
    static func containerLabelText(
        gemmaLabelText: String? = nil,
        visionText: String?,
        fields: [ContainerField: String]
    ) -> (text: String, usedGemma: Bool) {
        if let gemmaLabelText {
            let trimmed = gemmaLabelText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return (trimmed, true)
            }
        }
        if let visionText, !visionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (visionText, false)
        }
        if let formatted = formattedLabelText(from: fields) {
            return (formatted, true)
        }
        return ("", false)
    }

    static func isOffered(ocrSucceededWithResult: Bool, ocrFailed: Bool) -> Bool {
        ocrSucceededWithResult || ocrFailed
    }

    /// Decision record for `OCRProcessor.prepareLocalContainerLabels` (W49.proc-s302-verify / S-303).
    /// When the Gemma stage throws, has no available reader, or fails to read any uncached candidate,
    /// `shouldPersistReadings` is false so `savedPostOCRProgress.detectedContainerLabels` stays `nil`
    /// (allowing resume to retry and filing to use its normal label-read fallback) and `warningMessage`
    /// explains why labels were not pre-read.
    struct StageOutcome: Equatable, Sendable {
        let shouldPersistReadings: Bool
        let warningMessage: String?

        static func evaluate(
            candidateCount: Int,
            stageThrew: Bool,
            readerUnavailableCount: Int,
            failedReadCount: Int
        ) -> StageOutcome {
            if stageThrew {
                return StageOutcome(
                    shouldPersistReadings: false,
                    warningMessage: "The box and folder label reader could not start; labels were not pre-read."
                )
            }
            if candidateCount == 0 {
                return StageOutcome(shouldPersistReadings: true, warningMessage: nil)
            }
            if readerUnavailableCount > 0 {
                return StageOutcome(
                    shouldPersistReadings: false,
                    warningMessage: "The local box and folder label reader is not available; labels were not pre-read."
                )
            }
            if failedReadCount > 0 {
                return StageOutcome(
                    shouldPersistReadings: false,
                    warningMessage: "The box and folder label reader could not read \(failedReadCount) photo\(failedReadCount == 1 ? "" : "s"); labels were not finalized."
                )
            }
            return StageOutcome(shouldPersistReadings: true, warningMessage: nil)
        }
    }
}
