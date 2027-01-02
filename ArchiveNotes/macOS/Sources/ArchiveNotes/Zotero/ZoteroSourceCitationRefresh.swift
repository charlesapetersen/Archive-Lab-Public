import Foundation
import ArchiveNotesCore

/// Recognizes the body-only delta produced by a citation refresh. Anything else still takes the
/// regular checked-save conflict path. Match the old source (including its page and display) so a
/// draft can replace or remove the source, or change its display itself.
struct ZoteroSourceCitationRefresh: Sendable {
    private struct Change: Sendable {
        let id: UUID?
        let kind: Block.Kind
        let source: SourceAnchor
        let display: String
    }

    private let changes: [Change]

    init?(from previous: String, to current: String) {
        let prior = BlockParser.parse(previous)
        let latest = BlockParser.parse(current)
        guard prior.leadingText == latest.leadingText, prior.blocks.count == latest.blocks.count else { return nil }

        var changes: [Change] = []
        for (old, new) in zip(prior.blocks, latest.blocks) where old != new {
            guard let source = old.source, let selectLink = source.zoteroSelect,
                  ZoteroSelectLink.parse(selectLink) != nil,
                  let display = new.source?.display, !display.isEmpty else { return nil }
            var refreshed = old
            refreshed.source?.display = display
            guard refreshed == new else { return nil }
            if let existing = changes.first(where: { $0.id == old.blockId && $0.kind == old.kind && $0.source == source }) {
                guard existing.display == display else { return nil }
            } else {
                changes.append(Change(id: old.blockId, kind: old.kind, source: source, display: display))
            }
        }
        guard !changes.isEmpty else { return nil }
        self.changes = changes
        // Prove that the same change applied to the original produces the complete saved body.
        // Two indistinguishable old blocks can have different outcomes, so only accept a uniform update.
        guard applying(to: previous) == current else { return nil }
    }

    func display(for source: SourceAnchor?, kind: Block.Kind, blockID: UUID?) -> String? {
        changes.first { $0.id == blockID && $0.kind == kind && $0.source == source }?.display
    }

    func applying(to body: String) -> String {
        let parsed = BlockParser.parse(body)
        var blocks = parsed.blocks
        for i in blocks.indices {
            let block = blocks[i]
            guard let display = display(for: block.source, kind: block.kind, blockID: block.blockId) else { continue }
            blocks[i].source?.display = display
        }
        guard blocks != parsed.blocks else { return body }
        return BlockParser.serialize(leadingText: parsed.leadingText, blocks: blocks)
    }
}
