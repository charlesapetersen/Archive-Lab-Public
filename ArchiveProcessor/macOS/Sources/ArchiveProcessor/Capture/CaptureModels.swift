import Foundation
import ArchiveCore

/// The kind of thing a captured photo (and its group) represents. Mirrors the on-phone
/// grouping controls and the app's existing box/folder classification.
enum CaptureGroupType: String, Codable, CaseIterable {
    case document
    case box
    case folder

    /// The item type a box/folder group's outputs carry (nil for ordinary documents).
    var itemType: ItemType? {
        switch self {
        case .box: return .box
        case .folder: return .folder
        case .document: return nil
        }
    }


    /// The settled class of a page the phone grouped: a box or folder photo is its label, a document's first
    /// page starts it and the rest continue it. Process Files (`applyPreGroupedClassifications`) and Live
    /// Capture (`writeSegmentFiles`) both use it, so the two write the same Classification line on page 2.
    func classification(isStart: Bool) -> DocumentClassification {
        switch self {
        case .box: .boxLabel
        case .folder: .folderLabel
        case .document: isStart ? .documentStart : .documentContinuation
        }
    }
}

/// One photo received from the phone during a live-capture session, already written to the
/// session's incoming folder.
struct CapturedPhoto: Identifiable, Equatable {
    let id = UUID()
    let url: URL              // local file in the session folder
    let groupId: String      // phone-assigned group identifier
    let seq: Int             // phone capture sequence (global order)
    let type: CaptureGroupType
    /// Minimal on-phone tagging. Quality is per-photo ("Q1"…"Q3"; a page can override its
    /// group's default). Year/month are the group's date, repeated on each of its photos. Mutable:
    /// pages stream in as shot (before tagging), then `markSegmentComplete` attaches the segment's
    /// tags when the phone ends the segment.
    var quality: String?
    var year: Int?
    var month: Int?
    var preservationFingerprint: PreservationCopy.Fingerprint? = nil

    static func == (lhs: CapturedPhoto, rhs: CapturedPhoto) -> Bool { lhs.id == rhs.id }
}

/// The phone wire carries a bare 3–4 digit year and a month, or a month alone as a dating hint.
struct PhoneCaptureDate {
    let year: Int?
    let month: Int?

    init(year: Int?, month: Int?) {
        if let year, !(100...9999).contains(year) {
            self.year = nil
            self.month = nil
        } else {
            self.year = year
            self.month = month.flatMap { (1...12).contains($0) ? $0 : nil }
        }
    }
}

/// A contiguous group of captured photos (a document / box / folder), as grouped on the phone.
struct CaptureGroup: Identifiable {
    let id: String           // groupId
    var type: CaptureGroupType
    var photos: [CapturedPhoto]
    /// Ordering key = the smallest seq among its photos (first-captured wins).
    var order: Int { photos.map { $0.seq }.min() ?? .max }
    /// Use a single page's date so a month from another page cannot change its precision.
    private var phoneDate: PhoneCaptureDate {
        let dates = photos.map { PhoneCaptureDate(year: $0.year, month: $0.month) }
        return dates.first { $0.year != nil } ?? dates.first { $0.month != nil }
            ?? PhoneCaptureDate(year: nil, month: nil)
    }

    func date(overriddenBy mac: MacSegmentTags?) -> (year: Int?, month: Int?, historical: ArchiveDate?) {
        // Saving a card replaces the entire phone date, including an explicit clear.
        if let mac { return (mac.year, mac.month, mac.historicalDate) }
        let date = phoneDate
        return (date.year, date.month, nil)
    }
    /// The group's quality default (first page's; per-page Q3 overrides live on the photos).
    var quality: String? { photos.first?.quality }
}

/// Tags the Mac operator enters for a segment during Live Capture. Subjects are the piece the phone
/// doesn't capture; year/month and the human 0...3 Quality rating can be adjusted here.
struct MacSegmentTags: Equatable, Codable {
    var subjects: [String] = []
    var quality: Int = 0
    var year: Int? = nil
    var month: Int? = nil
    /// A date entered on the Mac whose precision cannot travel in the phone's year and month.
    var historicalDate: ArchiveDate? = nil
}
