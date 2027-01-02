import AppKit
import ArchiveCore
import ArchiveNotesCore
import PDFKit
import SwiftUI
import Testing
@testable import ArchiveNotes

@Suite @MainActor
struct NotesExternalBoundaryTests {
    @Test(arguments: ["file:///private/tmp/example.txt", "ftp://example.invalid/document",
                      "zotero://unknown/library/items/ABCD1234", "archivereader://reveal",
                      "archivenotes://open?id=invalid", "relative.pdf"])
    func rejectsUnsupportedDestinations(_ destination: String) throws {
        let url = try #require(URL(string: destination))
        #expect(externalDispatchURL(url) == nil)
    }

    @Test func preservesSupportedDestinations() throws {
        let reader = DurableLink.readerReveal(rootGUID: UUID(), relativePath: "Folder/document.pdf", page: 2).url
        let notes = DurableLink.notesOpen(id: UUID(), block: 1).url
        for url in [reader, notes, URL(string: "https://example.invalid")!,
                    URL(string: "http://example.invalid")!, URL(string: "mailto:editor@example.invalid")!] {
            #expect(externalDispatchURL(url) == url)
        }
        let zotero = try #require(URL(string: "zotero://open/groups/5/items/ABCD1234?page=2"))
        #expect(externalDispatchURL(zotero)?.absoluteString == "zotero://open-pdf/groups/5/items/ABCD1234?page=2")
    }

    @Test func importedMarkdownRetainsLinkTextAndConsumesRejectedClick() throws {
        let markdown = "[Document](file:///private/tmp/example.txt)"
        let storage = MarkdownBridge.parse(markdown: markdown)
        let link = try #require(storage.attribute(.link, at: 0, effectiveRange: nil))
        let editor = MarkdownEditorView(markdown: .constant(markdown), isRaw: .constant(false))
        let coordinator = editor.makeCoordinator()
        #expect(coordinator.textView(EditorTextView(), clickedOnLink: link, at: 0))
        #expect(MarkdownBridge.serialize(storage).trimmingCharacters(in: .newlines) == markdown)
    }

    @Test func zoteroChipRequiresAZoteroItemAndPreservesAttachmentPage() {
        let unrelated = SourceAnchorBox(
            anchor: SourceAnchor(zoteroSelect: "https://example.invalid"), kind: .zoteroItem)
        #expect(unrelated.zoteroOpenURL == nil)

        let attachment = SourceAnchorBox(
            anchor: SourceAnchor(page: 7, zoteroSelect: "zotero://select/library/items/ABCD1234"),
            kind: .zoteroAttachment)
        #expect(attachment.zoteroOpenURL?.absoluteString == "zotero://open-pdf/library/items/ABCD1234?page=7")
    }

    @Test func pdfDelegateHandlesExternalActions() throws {
        let view = PDFView()
        let coordinator = NotesPDFPaneView.Coordinator(controller: NotesPDFPaneController())
        view.delegate = coordinator
        let delegate = try #require(view.delegate)
        #expect(delegate.responds(to: #selector(PDFViewDelegate.pdfViewWillClick(onLink:with:))))
        #expect(delegate.responds(to: #selector(PDFViewDelegate.pdfViewOpenPDF(_:forRemoteGoToAction:))))
        let doc = PDFDocument()
        doc.insert(PDFPage(), at: 0)
        view.document = doc
        let file = URL(fileURLWithPath: "/private/tmp/example.pdf")
        view.perform(PDFActionURL(url: file))
        view.perform(PDFActionRemoteGoTo(pageIndex: 0, at: .zero, fileURL: file))
        #expect(view.document === doc)
    }

    @Test func pasteboardImageLookupOnlyAcceptsFileURLs() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let webURL = try #require(URL(string: "https://example.invalid/picture.png"))
        #expect(pasteboard.writeObjects([webURL as NSURL]))
        #expect(EditorTextView.localImageURL(from: pasteboard) == nil)

        let localURL = URL(fileURLWithPath: "/private/tmp/picture.PNG")
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([localURL as NSURL]))
        #expect(EditorTextView.localImageURL(from: pasteboard) == localURL)
    }
}
