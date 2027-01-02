import ArchiveCore
import Darwin
import Foundation

/// Reader's application-support history. A synchronized intention precedes each companion
/// exchange. Only the verified receipts enter Undo or Redo. One pending intention hides older
/// inverses for that occurrence, leaving the other files' history available after relaunch.
struct CatalogueEditJournal: Sendable {
    typealias Occurrence = CatalogueAssociation.Occurrence

    struct Step: Equatable, Sendable {
        let date: Date
        let title: String
    }

    struct Heads: Sendable {
        var undo: Step?
        var redo: Step?
        var uncertainCount = 0
    }

    struct Group: Sendable {
        let operation: Operation
        var inverses: [CatalogueWriter.Inverse] = []
    }

    struct Operation: Codable, Sendable {
        enum Direction: Codable, Sendable {
            case edit
            case undo(UUID)
            case redo(UUID)

            var source: UUID? {
                switch self {
                case .edit: nil
                case .undo(let id), .redo(let id): id
                }
            }

            var isRedoStep: Bool {
                if case .undo = self { return true }
                return false
            }
        }

        var direction: Direction = .edit
        let title: String
        var id = UUID()
        var date = Date()
    }

    enum Outcome: Codable {
        case unchanged
        case changed(CatalogueWriter.Inverse)
        case refused(String)
        case uncertain(String)
    }

    enum Event: Codable {
        case intent(Operation, Occurrence)
        case result(UUID, Occurrence, Outcome)
    }

    struct Replay {
        private struct Pending: Hashable {
            let group: UUID
            let occurrence: Occurrence
        }

        private struct RecordedGroup {
            let operation: Operation
            // Keep receipt order for reversing a group, and locate every receipt for an occurrence
            // without walking the rest of the group on each undo/redo intent.
            var receipts: [CatalogueWriter.Inverse?] = []
            struct Member {
                var positions: [Int] = []
                var latestIntent: Int
            }
            var members: [Occurrence: Member] = [:]

            mutating func append(_ inverse: CatalogueWriter.Inverse, began: Int) {
                var member = members.removeValue(forKey: inverse.occurrence) ?? Member(latestIntent: began)
                member.positions.append(receipts.count)
                member.latestIntent = began
                members[inverse.occurrence] = member
                receipts.append(inverse)
            }

            mutating func consume(_ occurrence: Occurrence) {
                guard let member = members.removeValue(forKey: occurrence) else { return }
                for index in member.positions { receipts[index] = nil }
                if members.isEmpty { receipts.removeAll() }
            }

            mutating func clear() {
                receipts.removeAll()
                members.removeAll()
            }
        }

        private var ordered: [UUID] = []
        private var groups: [UUID: RecordedGroup] = [:]
        private var pending: [Pending: Int] = [:]
        private var activeRedo = Set<UUID>()
        private var at = 0

        mutating func apply(_ event: Event) {
            at += 1
            switch event {
            case let .intent(operation, occurrence):
                if groups[operation.id] == nil {
                    ordered.append(operation.id)
                    groups[operation.id] = RecordedGroup(operation: operation)
                }
                if let source = operation.direction.source {
                    groups[source]?.consume(occurrence)
                    if groups[source]?.members.isEmpty == true { activeRedo.remove(source) }
                }
                pending[Pending(group: operation.id, occurrence: occurrence)] = at

            case let .result(group, occurrence, outcome):
                let member = Pending(group: group, occurrence: occurrence)
                guard let began = pending[member], let operation = groups[group]?.operation else { return }
                if case .uncertain = outcome { return }
                pending[member] = nil
                guard case .changed(let inverse) = outcome, inverse.occurrence == occurrence else { return }
                if case .edit = operation.direction {
                    for id in activeRedo { groups[id]?.clear() }
                    activeRedo.removeAll(keepingCapacity: true)
                } else if operation.direction.isRedoStep {
                    activeRedo.insert(group)
                }
                groups[group]?.append(inverse, began: began)
            }
        }

        func next(redo: Bool) -> Group? {
            var blocked: [Occurrence: Int] = [:]
            for (member, start) in pending {
                blocked[member.occurrence] = max(blocked[member.occurrence] ?? 0, start)
            }
            for id in ordered.reversed() {
                guard let group = groups[id], !group.members.isEmpty,
                      group.operation.direction.isRedoStep == redo else { continue }
                let inverses = group.receipts.compactMap { receipt -> CatalogueWriter.Inverse? in
                    guard let receipt else { return nil }
                    guard let barrier = blocked[receipt.occurrence] else { return receipt }
                    return (group.members[receipt.occurrence]?.latestIntent ?? 0) > barrier ? receipt : nil
                }
                if !inverses.isEmpty { return Group(operation: group.operation, inverses: inverses) }
            }
            return nil
        }

        var heads: Heads {
            let undo = next(redo: false)?.operation
            let redo = next(redo: true)?.operation
            return Heads(undo: undo.map { Step(date: $0.date, title: $0.title) },
                         redo: redo.map { Step(date: $0.date, title: $0.title) },
                         uncertainCount: Set(pending.keys.map(\.occurrence)).count)
        }
    }

    final class Session {
        static let defaultFlushBatchSize = 64

        private let handle: FileHandle
        private let encoder = JSONEncoder()
        private var needsFlush = false
        private(set) var flushCount = 0
        private(set) var history: Replay

        fileprivate init(handle: FileHandle, history: Replay) {
            self.handle = handle
            self.history = history
        }

        func record(_ event: Event) throws {
            try record([event])
        }

        func record(_ events: [Event]) throws {
            guard !events.isEmpty else { return }
            var buffer = Data()
            for event in events {
                buffer.append(0x1E)
                buffer.append(try encoder.encode(event))
                buffer.append(0x0A)
            }
            try handle.write(contentsOf: buffer)
            needsFlush = true
            try flush()
            for event in events {
                history.apply(event)
            }
        }

        /// Appends an event without an immediate storage flush. Callers must flush before the
        /// session closes; `withSession` also flushes before returning.
        func recordBuffered(_ event: Event) throws {
            var line = Data([0x1E])
            line.append(try encoder.encode(event))
            line.append(0x0A)
            try handle.write(contentsOf: line)
            needsFlush = true
            history.apply(event)
        }

        func flush() throws {
            guard needsFlush else { return }
            try AuditLedger.flushToStorage(handle)
            flushCount += 1
            needsFlush = false
        }

        /// Records intents in durable chunks of `batchSize` distinct occurrences so every file's
        /// intention is flushed to storage before its write begins, while amortizing `F_FULLFSYNC`
        /// across the chunk. Each file's result is appended immediately and flushed together with
        /// the next chunk's intents and at the end of the batch.
        func runBatch<Item>(
            _ operation: Operation,
            items: [Item],
            batchSize: Int = defaultFlushBatchSize,
            occurrence: (Item) -> Occurrence,
            body: (Item) throws -> Outcome
        ) throws {
            let limit = max(1, batchSize)
            var index = 0
            while index < items.count {
                var chunk: [(item: Item, occurrence: Occurrence)] = []
                chunk.reserveCapacity(min(limit, items.count - index))
                var seen = Set<Occurrence>()
                while index < items.count && chunk.count < limit {
                    let item = items[index]
                    let occ = occurrence(item)
                    if !seen.insert(occ).inserted { break }
                    chunk.append((item, occ))
                    index += 1
                }
                // One durable write+flush for this chunk's intents (and the prior chunk's results).
                try record(chunk.map { .intent(operation, $0.occurrence) })
                for entry in chunk {
                    let outcome = try body(entry.item)
                    try recordBuffered(.result(operation.id, entry.occurrence, outcome))
                }
            }
            try flush()
        }
    }

    struct InterruptedFlushError: Error {
        let underlying: Error
        let flush: Error
    }

    let url: URL

    init(rootID: UUID) {
        url = AuditLedger.defaultFileURL().deletingLastPathComponent()
            .appendingPathComponent("catalogue-edits-\(rootID.uuidString).jsonseq")
    }

    init(url: URL) { self.url = url }

    func read() throws -> Heads {
        try Self.replay(at: url).heads
    }

    func withSession<T>(_ body: (Session) throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let handle = try AuditLedger.appendHandle(url, creating: true)
        defer { try? handle.close() }
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = flock(handle.fileDescriptor, LOCK_UN) }
        // Flush the name as well as each subsequent entry; an intention cannot precede the
        // companion write in memory alone, including the first write after installation.
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(folder) }
        guard fsync(folder) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let session = Session(handle: handle, history: try Self.replay(at: url))
        let output: T
        do {
            output = try body(session)
        } catch {
            do {
                try session.flush()
            } catch let flushError {
                throw InterruptedFlushError(underlying: error, flush: flushError)
            }
            throw error
        }
        try session.flush()
        return output
    }

    private static func replay(at url: URL) throws -> Replay {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile { return Replay() }
        defer { try? handle.close() }
        // Read a fixed prefix even if a separate process appends while read() is inspecting history.
        var remaining = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let decoder = JSONDecoder()
        var replay = Replay()
        var fragment = Data()
        var started = false

        func finishFragment() throws {
            // A torn record loses only its fragment. A complete malformed one could be an intent
            // for a write, so it must stop replay, even when crossed by a read boundary.
            if fragment.last == 0x0A {
                replay.apply(try decoder.decode(Event.self, from: fragment.dropLast()))
            }
            fragment.removeAll(keepingCapacity: true)
        }

        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: Int(min(remaining, 64 * 1024))), !chunk.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            remaining -= UInt64(chunk.count)
            var bytes = chunk[...]
            if !started {
                guard bytes.first == 0x1E else { throw CocoaError(.fileReadCorruptFile) }
                bytes = bytes.dropFirst()
                started = true
            }
            while let marker = bytes.firstIndex(of: 0x1E) {
                fragment.append(contentsOf: bytes[..<marker])
                try finishFragment()
                bytes = bytes[bytes.index(after: marker)...]
            }
            fragment.append(contentsOf: bytes)
        }
        try finishFragment()
        return replay
    }
}
