import SQLite3

/// Owns a cache connection whose handle is accessed only by the index actor.
final class ReaderSQLiteConnection {
    var handle: OpaquePointer?

    deinit { close() }

    func close() {
        // SQLite completes the close after any remaining statements are finalized.
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }
}
