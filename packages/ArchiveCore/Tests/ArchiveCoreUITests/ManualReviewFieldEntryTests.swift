import ArchiveCore
import Foundation
import Testing
@testable import ArchiveCoreUI

struct ManualReviewFieldEntryTests {
    @Test func unchangedTextPreservesUntouchedFieldsAndEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("scratch review input".utf8).write(to: root.appendingPathComponent("source.pdf"))
        let source = try ManualReviewSource(root: root, relativePath: "source.pdf")
        let first = ManualReviewDraft.Page(sourceID: source.id, physicalIndices: [0])
        let second = ManualReviewDraft.Page(sourceID: source.id, physicalIndices: [1])
        var draft = ManualReviewDraft(kind: .pdfs, root: root, sources: [source], pages: [first, second])
        try draft.apply(.start(first.id))
        try draft.apply(.continueDocument(second.id))
        try draft.apply(.endDocument)
        let original = draft.state.card?.evidencePage == first.id ? second.id : first.id
        draft.editCard {
            $0.fields.entries[.title] = .init(value: "Existing title", evidencePage: original)
            $0.fields.entries[.date] = .init(value: "1958", evidencePage: original)
        }
        let before = draft.revision
        draft.editCard {
            for field in ManualReviewDraft.Field.allCases {
                $0.setFieldText($0.fieldText(field), for: field)
            }
        }
        #expect(draft.revision == before)
        try draft.apply(.saveCard)
        let fields = try #require(draft.state.orderedDocuments.first?.fields)
        #expect(fields.entries[.author] == nil)
        #expect(fields.entries[.sentWith] == nil)
        #expect(fields.entries[.title]?.evidencePage == original)
        #expect(fields.entries[.date]?.evidencePage == original)

        let document = try #require(draft.state.orderedDocuments.first)
        try draft.apply(.reopen(document.id))
        draft.editCard {
            $0.setFieldText("", for: .title)
            $0.setFieldText("", for: .date)
        }
        try draft.apply(.saveCard)
        #expect(draft.state.documents[document.id]?.fields.entries[.title]?.value == "")
        #expect(draft.state.documents[document.id]?.fields.entries[.date]?.value == "")
    }
}
