import Foundation
import Combine
import ArchiveCoreUI
import SQLite3
import os
import ArchiveCore

/// W40.reader-view-rotate (owner's Reader notes, 2026-11-10, point 7): a page turned in the viewer, remembered in
/// the Reader's own store and never in the file. The Core Directive forbids changing a file's bytes, so a turn is
/// a way of showing the page: `PDFPaneController.show` turns its private copy of the page, and nothing here or
/// there opens the file for writing.
///
/// The turns live in the library index's database (`ArchiveLibrary.defaultLibraryIndexURL`), in a table of their
/// own that no walk reads or rebuilds. Unlike the rest of that file they are the reader's choices, not a cache, so
/// deleting the database forgets them. A turn is kept per file and image page, with the file's size and
/// modification time: a file rewritten since (a Processor re-run) shows upright again, because the turn described
/// the old scan. Turning a page back to upright, or Reset Rotation, deletes its row.
///
/// Each row also records a page the Processor left sideways (`W46.rotation-default`), which is why the rows say how
/// far the reader turned it: `turnedPages()` lists them, so they can later serve as rotation truth.
///
/// Writes go to the database on a private serial queue, so a long index commit never holds the main thread; the
/// rows are read once, at first use. Unit-test hosts use memory and UI-test launches use a scratch database.
@MainActor
final class PageTurnStore: ObservableObject {
    struct ReadingPlace: Codable, Equatable, Sendable {
        var pair = 0
        var image: PDFPaneController.Viewport?
        var text: PDFPaneController.Viewport?
        var extractedText: CGFloat?
        var imageTurns = 0
    }

    struct ReadingRecord: Codable, Equatable, Identifiable, Sendable {
        let path: String
        let stamp: PreviewImagePrefetcher.FileStamp
        var place: ReadingPlace
        var openedAt: Date
        var id: LibraryIndexPath { LibraryIndexPath(path) }
    }

    private static let recentLimit = 20
    static let maxReadingRecords = 1_000
    static let maxTurnRecords = 10_000
    private var reading: [LibraryIndexPath: ReadingRecord] = [:]
    @Published private(set) var recentlyOpened: [ReadingRecord] = []
    private var pendingReading: [LibraryIndexPath: ReadingRecord] = [:]
    private var saveReadingTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// Keys mutated in this session before an async initial load finishes; loaded rows never overwrite them.
    private var dirtyReadingKeys: Set<LibraryIndexPath> = []
    private var dirtyTurnKeys: Set<Key> = []

    func readingPlace(path: String, stamp: PreviewImagePrefetcher.FileStamp) -> ReadingPlace? {
        guard let record = reading[LibraryIndexPath(path)], record.stamp == stamp else { return nil }
        return record.place
    }

    func noteOpened(path: String, stamp: PreviewImagePrefetcher.FileStamp, at date: Date = Date()) {
        let place = readingPlace(path: path, stamp: stamp) ?? ReadingPlace()
        let record = ReadingRecord(path: path, stamp: stamp, place: place, openedAt: date)
        save(record)
        let earlier = recentlyOpened.filter { $0.id != record.id }.prefix(Self.recentLimit - 1)
        recentlyOpened = [record] + Array(earlier)
    }

    func rememberReadingPlace(_ place: ReadingPlace, path: String, stamp: PreviewImagePrefetcher.FileStamp) {
        guard var record = reading[LibraryIndexPath(path)], record.stamp == stamp, record.place != place else { return }
        record.place = place
        save(record)
    }

    private func save(_ record: ReadingRecord) {
        dirtyReadingKeys.insert(record.id)
        reading[record.id] = record
        pruneReadingInMemoryIfNeeded()
        guard database != nil else { return }
        pendingReading[record.id] = record
        guard saveReadingTask == nil else { return }
        saveReadingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.flushReadingPlaces()
        }
    }

    private func pruneReadingInMemoryIfNeeded() {
        guard reading.count > Self.maxReadingRecords else { return }
        let keep = Set(reading.values.sorted { $0.openedAt > $1.openedAt }.prefix(Self.maxReadingRecords).map(\.id))
        reading = reading.filter { keep.contains($0.key) }
    }

    private func pruneTurnsInMemoryIfNeeded() {
        guard rows.count > Self.maxTurnRecords else { return }
        let sorted = rows.sorted { $0.value.turnedAt > $1.value.turnedAt }
        rows = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.maxTurnRecords).map { ($0.key, $0.value) })
    }

    func flushReadingPlaces() {
        saveReadingTask?.cancel()
        saveReadingTask = nil
        guard !pendingReading.isEmpty else { return }
        database?.saveReading(Array(pendingReading.values), maxRecords: Self.maxReadingRecords)
        pendingReading.removeAll()
    }

    /// One turned page. `turns` is quarter turns clockwise, 1…3.
    struct Turn: Equatable, Sendable {
        let path: String
        let page: Int
        let turns: Int
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let turnedAt: Date
    }

    static let shared: PageTurnStore = {
        let args = ProcessInfo.processInfo.arguments
        if ArchiveTestHost.isUnitTestHost { return PageTurnStore(url: nil) }
        if args.contains("-ARUITestRootPath") {
            return PageTurnStore(url: AuditLedger.defaultFileURL().deletingLastPathComponent()
                .appendingPathComponent("viewer.sqlite"), loadAsynchronously: true)
        }
        return PageTurnStore(url: ArchiveLibrary.defaultLibraryIndexURL, loadAsynchronously: true)
    }()

    private struct Key: Hashable {
        let path: LibraryIndexPath
        let page: Int
    }

    private var rows: [Key: Turn] = [:]
    private let database: PageTurnDatabase?

    /// `url` nil keeps viewer state in memory only.
    /// `loadAsynchronously` avoids blocking `@MainActor` on SQLite open/busy-timeout at app launch.
    init(url: URL?, loadAsynchronously: Bool = false) {
        database = url.map(PageTurnDatabase.init(url:))
        guard let database else { return }
        if loadAsynchronously {
            loadTask = Task { [weak self] in
                let (records, turns) = await database.loadAsync(
                    maxReading: Self.maxReadingRecords, maxTurns: Self.maxTurnRecords
                )
                guard let self, !Task.isCancelled else { return }
                self.applyLoaded(records: records, turns: turns)
            }
        } else {
            let records = database.loadReading(limit: Self.maxReadingRecords)
            let turns = database.loadAll(limit: Self.maxTurnRecords)
            applyLoaded(records: records, turns: turns)
        }
    }

    func waitForInitialLoad() async {
        await loadTask?.value
    }

    private func applyLoaded(records: [ReadingRecord], turns: [Turn]) {
        for record in records where !dirtyReadingKeys.contains(record.id) {
            reading[record.id] = record
        }
        pruneReadingInMemoryIfNeeded()
        recentlyOpened = Array(reading.values.sorted { $0.openedAt > $1.openedAt }.prefix(Self.recentLimit))
        for turn in turns {
            let key = Key(path: LibraryIndexPath(turn.path), page: turn.page)
            if !dirtyTurnKeys.contains(key) {
                rows[key] = turn
            }
        }
        pruneTurnsInMemoryIfNeeded()
    }

    var readingRecordCount: Int { reading.count }

    /// Quarter turns clockwise for this page, 0…3: 0 when it was never turned, or when the file has changed since.
    func turns(path: String, page: Int) -> Int {
        guard let turn = rows[Key(path: LibraryIndexPath(path), page: page)],
              let stamp = Self.stamp(path), stamp == (turn.size, turn.modifiedSeconds, turn.modifiedNanoseconds)
        else { return 0 }
        return turn.turns
    }

    /// Remember `turns` (any integer; taken modulo 4) for the page. Upright deletes the row. A file that cannot be
    /// read for its size and date is not remembered, since the turn could never be matched to it again.
    func set(_ turns: Int, path: String, page: Int) {
        let key = Key(path: LibraryIndexPath(path), page: page)
        dirtyTurnKeys.insert(key)
        let quarter = ((turns % 4) + 4) % 4
        guard quarter != 0, let stamp = Self.stamp(path) else {
            if rows.removeValue(forKey: key) != nil { database?.delete(path: path, page: page) }
            return
        }
        let turn = Turn(path: path, page: page, turns: quarter, size: stamp.size, modifiedSeconds: stamp.seconds,
                        modifiedNanoseconds: stamp.nanoseconds, turnedAt: Date())
        rows[key] = turn
        pruneTurnsInMemoryIfNeeded()
        database?.upsert(turn, maxRecords: Self.maxTurnRecords)
    }

    /// Every page the reader has turned, whether or not its file has changed since, in path and page order.
    func turnedPages() -> [Turn] {
        rows.values.sorted { ($0.path, $0.page) < ($1.path, $1.page) }
    }

    /// How many pages are turned: the count of rotation-truth candidates.
    var turnedPageCount: Int { rows.count }

    /// Wait for queued writes at app termination and in tests.
    func flush() {
        flushReadingPlaces()
        database?.flush()
    }

    /// `stat(2)`, not `URLResourceValues`: a reused `URL` answers from its resource-value cache.
    private static func stamp(_ path: String) -> (size: Int64, seconds: Int, nanoseconds: Int)? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return (Int64(st.st_size), st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec)
    }
}

/// The SQLite side of `PageTurnStore`. Its handle is used only on `queue`, which is what makes it safe to send.
private final class PageTurnDatabase: @unchecked Sendable {
    private static let log = Logger(subsystem: "com.archivelabapp.reader", category: "PageTurnStore")
    private let url: URL
    private let queue = DispatchQueue(label: "ArchiveReader.pageTurns", qos: .utility)
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) { self.url = url }

    deinit { if db != nil { sqlite3_close_v2(db) } }

    func loadAsync(maxReading: Int, maxTurns: Int) async -> ([PageTurnStore.ReadingRecord], [PageTurnStore.Turn]) {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let records = loadReadingOnQueue(limit: maxReading)
                let turns = loadAllOnQueue(limit: maxTurns)
                continuation.resume(returning: (records, turns))
            }
        }
    }

    func loadReading(limit: Int) -> [PageTurnStore.ReadingRecord] {
        queue.sync { loadReadingOnQueue(limit: limit) }
    }

    private func loadReadingOnQueue(limit: Int) -> [PageTurnStore.ReadingRecord] {
        guard open(), let stmt = prepare("SELECT state FROM viewer_reading;") else { return [] }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        var rows: [PageTurnStore.ReadingRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            if let row = try? decoder.decode(PageTurnStore.ReadingRecord.self, from: data) { rows.append(row) }
        }
        if rows.count > limit {
            rows.sort { $0.openedAt > $1.openedAt }
            let dropped = rows.dropFirst(limit).map(\.path)
            deleteReadingPathsOnQueue(dropped)
            rows = Array(rows.prefix(limit))
        }
        return rows
    }

    private func deleteReadingPathsOnQueue(_ paths: [String]) {
        guard !paths.isEmpty, let stmt = prepare("DELETE FROM viewer_reading WHERE path = ?;") else { return }
        defer { sqlite3_finalize(stmt) }
        for path in paths {
            sqlite3_bind_text(stmt, 1, path, -1, transient)
            step(stmt, "prune reading place")
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    func saveReading(_ records: [PageTurnStore.ReadingRecord], maxRecords: Int) {
        queue.async { [self] in
            guard open(), let stmt = prepare("""
                INSERT INTO viewer_reading (path, state) VALUES (?, ?)
                ON CONFLICT(path) DO UPDATE SET state = excluded.state;
                """) else { return }
            defer { sqlite3_finalize(stmt) }
            let encoder = JSONEncoder()
            for row in records {
                guard let data = try? encoder.encode(row) else { continue }
                sqlite3_bind_text(stmt, 1, row.path, -1, transient)
                _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), transient) }
                step(stmt, "remember a reading place")
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
            }
            if rowCountOnQueue("viewer_reading") > maxRecords {
                _ = loadReadingOnQueue(limit: maxRecords)
            }
        }
    }

    func loadAll(limit: Int) -> [PageTurnStore.Turn] {
        queue.sync { loadAllOnQueue(limit: limit) }
    }

    private func loadAllOnQueue(limit: Int) -> [PageTurnStore.Turn] {
        guard open(), let stmt = prepare("""
            SELECT path, page, turns, size, mtime_s, mtime_ns, turned_at
            FROM page_turn ORDER BY turned_at DESC LIMIT ?;
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(limit))
        var turns: [PageTurnStore.Turn] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let path = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
            let quarter = Int(sqlite3_column_int64(stmt, 2))
            guard (1...3).contains(quarter) else { continue }
            turns.append(PageTurnStore.Turn(
                path: path, page: Int(sqlite3_column_int64(stmt, 1)), turns: quarter,
                size: sqlite3_column_int64(stmt, 3), modifiedSeconds: Int(sqlite3_column_int64(stmt, 4)),
                modifiedNanoseconds: Int(sqlite3_column_int64(stmt, 5)),
                turnedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))))
        }
        return turns
    }

    func upsert(_ turn: PageTurnStore.Turn, maxRecords: Int) {
        queue.async { [self] in
            guard open(), let stmt = prepare("""
                INSERT INTO page_turn (path, page, turns, size, mtime_s, mtime_ns, turned_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(path, page) DO UPDATE SET turns = excluded.turns, size = excluded.size,
                  mtime_s = excluded.mtime_s, mtime_ns = excluded.mtime_ns, turned_at = excluded.turned_at;
                """) else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, turn.path, -1, transient)
            sqlite3_bind_int64(stmt, 2, Int64(turn.page))
            sqlite3_bind_int64(stmt, 3, Int64(turn.turns))
            sqlite3_bind_int64(stmt, 4, turn.size)
            sqlite3_bind_int64(stmt, 5, Int64(turn.modifiedSeconds))
            sqlite3_bind_int64(stmt, 6, Int64(turn.modifiedNanoseconds))
            sqlite3_bind_double(stmt, 7, turn.turnedAt.timeIntervalSince1970)
            step(stmt, "remember a turn")
            if rowCountOnQueue("page_turn") > maxRecords {
                pruneTurnsOnQueue(limit: maxRecords)
            }
        }
    }

    private func rowCountOnQueue(_ table: String) -> Int {
        guard let stmt = prepare("SELECT COUNT(*) FROM \(table);") else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func pruneTurnsOnQueue(limit: Int) {
        guard let stmt = prepare("""
            DELETE FROM page_turn WHERE rowid NOT IN (
                SELECT rowid FROM page_turn ORDER BY turned_at DESC LIMIT ?
            );
            """) else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(limit))
        step(stmt, "prune old turns")
    }

    func delete(path: String, page: Int) {
        queue.async { [self] in
            guard open(), let stmt = prepare("DELETE FROM page_turn WHERE path = ? AND page = ?;") else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, transient)
            sqlite3_bind_int64(stmt, 2, Int64(page))
            step(stmt, "forget a turn")
        }
    }

    func flush() { queue.sync {} }

    /// A refused write (the library index holding the lock past the busy timeout) loses that one turn on disk; it
    /// is still shown this session. Logged, since nothing else would say so.
    private func step(_ stmt: OpaquePointer, _ what: String) {
        let result = sqlite3_step(stmt)
        guard result != SQLITE_DONE else { return }
        Self.log.error("could not \(what, privacy: .public): SQLite \(result)")
    }

    /// Open the database and make the table, once. The library index opens the same file on its own connection;
    /// WAL lets the two read side by side, and the busy timeout waits out one of its batch commits.
    private func open() -> Bool {
        if db != nil { return true }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close_v2(db); db = nil }
            Self.log.error("the page-turn database is unavailable")
            return false
        }
        sqlite3_busy_timeout(db, 3000)
        let schema = """
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS page_turn (
              path      TEXT COLLATE BINARY NOT NULL,
              page      INTEGER NOT NULL,
              turns     INTEGER NOT NULL,
              size      INTEGER NOT NULL,
              mtime_s   INTEGER NOT NULL,
              mtime_ns  INTEGER NOT NULL,
              turned_at REAL NOT NULL,
              PRIMARY KEY(path, page)
            );
            CREATE TABLE IF NOT EXISTS viewer_reading (
              path  TEXT COLLATE BINARY PRIMARY KEY NOT NULL,
              state BLOB NOT NULL
            );
            """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            Self.log.error("could not make the page-turn table")
            sqlite3_close_v2(db); db = nil
            return false
        }
        return true
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        return sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK ? stmt : nil
    }
}
