import Foundation
import SQLite3

/// One database per Emby server and user. Only cacheable catalog rows live here.
/// Account credentials, pending edits and personal collections stay outside it.
final class EmbyIndex {
    struct Snapshot {
        let updated: Date
        let reconciled: Date?
    }

    private let db: OpaquePointer
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var connection: OpaquePointer?
        guard sqlite3_open(file.path, &connection) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw BeachError("无法打开本机影片索引。")
        }
        db = connection
        sqlite3_busy_timeout(db, 1500)
        try run("""
            CREATE TABLE IF NOT EXISTS movies (
              library TEXT NOT NULL, item TEXT NOT NULL, name TEXT NOT NULL,
              library_name TEXT NOT NULL, payload BLOB NOT NULL,
              PRIMARY KEY (library, item)
            )
            """)
        try run("CREATE TABLE IF NOT EXISTS snapshot (id INTEGER PRIMARY KEY, updated REAL, reconciled REAL)")
    }

    deinit { sqlite3_close(db) }

    private func prepared<T>(_ sql: String, _ action: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &handle, nil))
        guard let handle else { throw BeachError("无法读取本机影片索引。") }
        defer { sqlite3_finalize(handle) }
        return try action(handle)
    }

    private func check(_ code: Int32, expected: Int32 = SQLITE_OK) throws {
        if code != expected { throw BeachError("无法更新本机影片索引（SQLite \(code)）。") }
    }

    private func run(_ sql: String) throws {
        try prepared(sql) { try check(sqlite3_step($0), expected: SQLITE_DONE) }
    }

    private func walk(_ sql: String, _ row: (OpaquePointer) throws -> Void) throws {
        try prepared(sql) { statement in
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                try check(code, expected: SQLITE_ROW)
                try row(statement)
            }
        }
    }

    func snapshot() throws -> Snapshot? {
        var result: Snapshot?
        try walk("SELECT updated, reconciled FROM snapshot WHERE id=1") { row in
            let full = sqlite3_column_double(row, 1)
            result = Snapshot(updated: Date(timeIntervalSince1970: sqlite3_column_double(row, 0)),
                              reconciled: full > 0 ? Date(timeIntervalSince1970: full) : nil)
        }
        return result
    }

    func load() throws -> [IndexedMovie] {
        var rows = [IndexedMovie]()
        try walk("SELECT payload FROM movies ORDER BY rowid") { statement in
            try Task.checkCancellation()
            guard let bytes = sqlite3_column_blob(statement, 0) else { throw BeachError("本机影片索引已损坏。") }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            rows.append(try decoder.decode(IndexedMovie.self, from: data))
        }
        return rows
    }

    func entries() throws -> [CacheSection.Entry] {
        var entries: [CacheSection.Entry] = []
        try walk("SELECT name, library_name FROM movies ORDER BY name") { statement in
            guard let name = sqlite3_column_text(statement, 0),
                  let library = sqlite3_column_text(statement, 1) else { return }
            entries.append(.init(id: String(entries.count), title: String(cString: name), subtitle: String(cString: library)))
        }
        return entries
    }

    // The watermark advances only after the final page has been validated.
    func write(_ rows: [IndexedMovie], replacing: Bool, snapshot: Snapshot? = nil) throws {
        try run("BEGIN IMMEDIATE")
        do {
            if replacing { try run("DELETE FROM movies") }
            let sql = """
                INSERT INTO movies(library, item, name, library_name, payload) VALUES(?,?,?,?,?)
                ON CONFLICT(library, item) DO UPDATE SET
                    name=excluded.name, library_name=excluded.library_name, payload=excluded.payload
                """
            try prepared(sql) { statement in
                for row in rows {
                    try Task.checkCancellation()
                    try check(sqlite3_reset(statement))
                    try check(sqlite3_bind_text(statement, 1, row.library.id, -1, transient))
                    try check(sqlite3_bind_text(statement, 2, row.movie.id, -1, transient))
                    try check(sqlite3_bind_text(statement, 3, row.movie.name, -1, transient))
                    try check(sqlite3_bind_text(statement, 4, row.library.name, -1, transient))
                    let payload = try encoder.encode(row)
                    try payload.withUnsafeBytes { bytes in
                        try check(sqlite3_bind_blob(statement, 5, bytes.baseAddress, Int32(bytes.count), transient))
                    }
                    try check(sqlite3_step(statement), expected: SQLITE_DONE)
                }
            }
            if let snapshot {
                try prepared("INSERT OR REPLACE INTO snapshot(id, updated, reconciled) VALUES(1,?,?)") {
                    try check(sqlite3_bind_double($0, 1, snapshot.updated.timeIntervalSince1970))
                    try check(sqlite3_bind_double($0, 2, snapshot.reconciled?.timeIntervalSince1970 ?? 0))
                    try check(sqlite3_step($0), expected: SQLITE_DONE)
                }
            }
            try Task.checkCancellation()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }
}
