import AppKit
import Testing
@testable import ArchiveNotes

@Suite("Inline note title editing")
@MainActor
struct NoteTitleTextFieldTests {
    private func makeHostWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test("Escape, blank, unchanged, and rejected titles do not leave a draft; Return trims and commits once")
    func commitAndCancel() {
        let window = makeHostWindow(); defer { window.close() }
        let field = NoteTitleTextField(labelWithString: "⧉ Original")
        field.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        window.contentView?.addSubview(field)
        field.noteTitle = "Original"
        var commits: [String] = []
        field.onCommit = { title, completion in commits.append(title); completion(true) }
        let editor = NSTextView()
        field.beginRename()
        #expect(field.isRenaming && field.currentEditor() != nil)
        #expect(field.stringValue == "Original", "display glyph is never part of the title draft")
        field.currentEditor()?.string = "Cancelled"
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(field.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(field.stringValue == "⧉ Original" && commits.isEmpty)
        for title in [" \n ", "Original"] {
            field.beginRename()
            field.currentEditor()?.string = title
            field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            #expect(window.makeFirstResponder(nil))
            #expect(commits.isEmpty)
        }
        field.beginRename()
        field.currentEditor()?.string = "  New Title  "
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        field.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        #expect(commits == ["New Title"])
        #expect(!field.isRenaming && !field.isEditable)

        field.stringValue = "Original"
        field.onCommit = { title, completion in commits.append(title); completion(false) }
        field.beginRename()
        field.currentEditor()?.string = "Cannot Save"
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(window.makeFirstResponder(nil))
        #expect(field.stringValue == "Original")
        #expect(commits == ["New Title", "Cannot Save"])
    }

    @Test("The header's title starts an edit on press; a list cell's does not")
    func headerTitleBeginsOnPress() {
        let window = makeHostWindow(); defer { window.close() }
        let header = NoteTitleTextField(labelWithString: "Original")
        header.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        header.noteTitle = "Original"
        header.beginsOnClick = true
        window.contentView?.addSubview(header)
        #expect(header.accessibilityPerformPress())
        #expect(header.isRenaming && header.isEditable && header.currentEditor() != nil)

        let cell = NoteTitleTextField(labelWithString: "Original")
        cell.frame = NSRect(x: 0, y: 30, width: 200, height: 24)
        window.contentView?.addSubview(cell)
        _ = cell.accessibilityPerformPress()
        #expect(!cell.isRenaming && !cell.isEditable)
    }

    @Test("S-650: beginRename reverts state when no field editor attaches")
    func beginRenameRevertsWhenNoFieldEditorAttaches() {
        let detached = NoteTitleTextField(labelWithString: "⧉ Original")
        detached.noteTitle = "Original"
        var began = 0
        detached.onBegin = { began += 1 }
        detached.beginRename()
        #expect(!detached.isRenaming, "detached field must not stay stuck in isRenaming")
        #expect(!detached.isEditable && !detached.isSelectable)
        #expect(detached.stringValue == "⧉ Original")
        #expect(began == 0)

        final class RefusingWindow: NSWindow {
            override func makeFirstResponder(_ responder: NSResponder?) -> Bool { false }
        }
        let window = RefusingWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
                                    styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let refused = NoteTitleTextField(labelWithString: "⧉ Original")
        refused.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        refused.noteTitle = "Original"
        refused.onBegin = { began += 1 }
        window.contentView?.addSubview(refused)
        refused.beginRename()
        #expect(!refused.isRenaming, "field whose window refuses first responder must not stay stuck in isRenaming")
        #expect(!refused.isEditable && !refused.isSelectable)
        #expect(refused.stringValue == "⧉ Original")
        #expect(began == 0)
    }
}
