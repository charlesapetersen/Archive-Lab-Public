import AppKit
import Combine
import ArchiveCore

/// Validate URLs from note text, source chips, and PDF annotations before passing them to macOS.
func externalDispatchURL(_ url: URL) -> URL? {
    switch url.scheme?.lowercased() {
    case "http", "https":
        guard let host = url.host, !host.isEmpty else { return nil }
        return url
    case "mailto":
        return url.path.isEmpty ? nil : url
    case DurableLink.readerScheme, DurableLink.notesScheme:
        return DurableLink(url: url)?.url
    case "zotero":
        return ZoteroSelectLink.dispatchURL(url.absoluteString)
    default:
        return nil
    }
}

/// Central dispatch for links opened outside Notes. The DEBUG harness records approved destinations.
@MainActor
func openExternalURL(_ url: URL) {
    guard let url = externalDispatchURL(url) else { return }
    #if DEBUG
    if WorkspaceOpenSpy.shared.isActive {
        WorkspaceOpenSpy.shared.record(url)
        return
    }
    #endif
    NSWorkspace.shared.open(url)
}

#if DEBUG
/// DEBUG-only recorder for external `NSWorkspace.open(_:)` dispatches, so the G6/G11 GUI checks can
/// assert the dispatched `archivereader://reveal?…` / `zotero://select/…` URL. Active ONLY under a
/// UITest launch (`-ANUITestStorePath`, mirroring the `RootFolderStore` / `NoteEditorPane` gate); a
/// normal DEBUG run leaves `isActive` false so `openExternalURL` opens for real. Compiled out of Release.
@MainActor
final class WorkspaceOpenSpy: ObservableObject {
    static let shared = WorkspaceOpenSpy()
    private init() {}

    /// The `absoluteString` of the most recently dispatched external URL (nil until the first open).
    @Published private(set) var lastOpenedURL: String?

    /// True only in a UITest harness launch. Same gate as `NoteEditorPane.isUITestHarness`.
    /// `-ANUITestRealWorkspaceOpen YES` turns the recorder off for a harness launch, so the integration
    /// journey (W40.d10) can hand its links to the real Reader and Zotero installed in the VM.
    var isActive: Bool {
        if UserDefaults.standard.bool(forKey: "ANUITestRealWorkspaceOpen") { return false }
        if let p = UserDefaults.standard.string(forKey: "ANUITestStorePath"), !p.isEmpty { return true }
        return false
    }

    func record(_ url: URL) { lastOpenedURL = url.absoluteString }
}
#endif
