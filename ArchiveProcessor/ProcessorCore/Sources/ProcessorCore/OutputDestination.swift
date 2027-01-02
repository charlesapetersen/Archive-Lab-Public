import Foundation

/// Where the user plans to read processed PDFs (W50.beta2-proc-r8-wizard-reader-output, F23-F24).
/// Raw values are persisted in `UserDefaults` — never rename a case's rawValue.
public enum OutputDestination: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Archive Reader: default output to the Archive Reader library root, two-page PDFs + Reader
    /// `.archivesuite.json` companions, and UUID-keyed `Preservation/` layout with `README.txt`.
    case archiveReader = "archiveReader"
    /// Standalone ("Another app"): user-chosen output folder, choice of single-page embedded-text
    /// (falling back to two-page for handwritten/unaligned pages) or two-page PDFs, no Reader-only
    /// `.archivesuite` catalogue clutter, and mirrored folder/filename layout inside `Preservation/`.
    case anotherApp = "anotherApp"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .archiveReader: "Archive Reader"
        case .anotherApp: "Another app"
        }
    }

    public var summary: String {
        switch self {
        case .archiveReader:
            "Saves to your Archive Reader library with two-page reading PDFs, Archive Reader catalogue records, and verified Preservation originals."
        case .anotherApp:
            "Saves standalone PDFs to any folder with no Archive Reader sidecar files. Optional Preservation originals mirror your folder and file names."
        }
    }

    public var usesArchiveReaderLayout: Bool { self == .archiveReader }
    public var isStandalone: Bool { self == .anotherApp }
}
