import Foundation
import SQLite3

struct ViewingMark: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let filmID: Int
    let sourceID: String
    let title: String
    let position: Double
}

struct ViewingMoment: Identifiable, Equatable, Sendable {
    let mark: ViewingMark
    let note: String
    let collection: String
    var id: UUID { mark.id }

    func matches(_ query: String, collection selected: String?) -> Bool {
        if let selected, collection != selected { return false }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return search.isEmpty || [mark.title, note, collection].contains { $0.localizedStandardContains(search) }
    }
}

struct ViewingHour: Sendable {
    let date: Date
    let filmID: Int
    let title: String
    let tags: [String]
    let seconds: Double
}

struct ViewingSnapshot: Sendable {
    var hours: [ViewingHour] = []
    var marks: [ViewingMark] = []
}

/// Personal events are not part of the media index, exported profile or Emby sync.
actor ViewingStore {
    private let folder: URL
    private var erased = false
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(namespace: String, directory: URL? = nil) {
        let parent = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        folder = parent.appendingPathComponent("BeachEmby").appendingPathComponent(namespace)
            .appendingPathComponent("Viewing", isDirectory: true)
    }

    private func database<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        guard !erased else { throw CancellationError() }
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #if os(iOS)
            var location = folder
            var options = URLResourceValues()
            options.isExcludedFromBackup = true
            try location.setResourceValues(options)
            #endif
        }
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open(folder.appendingPathComponent("viewing.sqlite").path, &connection) == SQLITE_OK,
              let db = connection else { throw BeachError("无法打开观影记录。") }
        sqlite3_busy_timeout(db, 1500)
        try check(sqlite3_exec(db, """
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS hours (
                hour REAL, film INTEGER, title TEXT, tags BLOB, seconds REAL, PRIMARY KEY(hour, film));
            CREATE TABLE IF NOT EXISTS marks (
                id TEXT PRIMARY KEY, film INTEGER, source TEXT, created REAL, payload BLOB);
            CREATE INDEX IF NOT EXISTS by_source ON marks(film,source);
            CREATE INDEX IF NOT EXISTS by_date ON marks(created);
            CREATE TABLE IF NOT EXISTS moments (
                id TEXT PRIMARY KEY, film INTEGER, source TEXT, created REAL, payload BLOB,
                note TEXT NOT NULL DEFAULT '', collection TEXT NOT NULL DEFAULT '', jpeg BLOB);
            CREATE INDEX IF NOT EXISTS moments_by_source ON moments(film, source);
            CREATE INDEX IF NOT EXISTS moments_by_date ON moments(created);
            """, nil, nil, nil))
        return try body(db)
    }

    private func check(_ code: Int32, _ expected: Int32 = SQLITE_OK) throws {
        guard code == expected else { throw BeachError("读写观影记录失败（SQLite \(code)）。") }
    }

    private func query<T>(_ db: OpaquePointer, _ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
        guard let stmt else { throw BeachError("无法读取观影记录。") }
        return try body(stmt)
    }

    private func bind(_ data: Data, _ stmt: OpaquePointer, _ index: Int32) throws {
        try data.withUnsafeBytes { raw in
            try check(sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), transient))
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ stmt: OpaquePointer, _ index: Int32) throws -> T {
        guard let ptr = sqlite3_column_blob(stmt, index) else { throw BeachError("观影记录已损坏。") }
        let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, index)))
        return try JSONDecoder().decode(type, from: data)
    }

    func record(filmID: Int, title: String, tags: [String], hours: [Date: Double]) throws {
        guard !hours.isEmpty else { return }
        let encoded = try JSONEncoder().encode(tags)
        try database { db in
            try check(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil))
            try query(db, """
                INSERT INTO hours VALUES (?,?,?,?,?) ON CONFLICT(hour,film) DO UPDATE SET
                    seconds=seconds+excluded.seconds,title=excluded.title,tags=excluded.tags
                """) { stmt in
                for (date, seconds) in hours where seconds.isFinite && seconds > 0 {
                    try check(sqlite3_reset(stmt))
                    try check(sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970))
                    try check(sqlite3_bind_int64(stmt, 2, Int64(filmID)))
                    try check(sqlite3_bind_text(stmt, 3, title, -1, transient))
                    try bind(encoded, stmt, 4)
                    try check(sqlite3_bind_double(stmt, 5, seconds))
                    try check(sqlite3_step(stmt), SQLITE_DONE)
                }
            }
            try check(sqlite3_exec(db, "COMMIT", nil, nil, nil))
        }
    }

    func add(_ mark: ViewingMark) throws {
        guard mark.position.isFinite, mark.position >= 0 else { throw BeachError("播放位置无效。") }
        try database { db in
            try query(db, "INSERT INTO marks VALUES (?,?,?,?,?)") { stmt in
                try check(sqlite3_bind_text(stmt, 1, mark.id.uuidString, -1, transient))
                try check(sqlite3_bind_int64(stmt, 2, Int64(mark.filmID)))
                try check(sqlite3_bind_text(stmt, 3, mark.sourceID, -1, transient))
                try check(sqlite3_bind_double(stmt, 4, mark.date.timeIntervalSince1970))
                try bind(JSONEncoder().encode(mark), stmt, 5)
                try check(sqlite3_step(stmt), SQLITE_DONE)
            }
        }
    }

    func remove(_ id: UUID) throws {
        try database { db in
            try query(db, "DELETE FROM marks WHERE id=?") { stmt in
                try check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient))
                try check(sqlite3_step(stmt), SQLITE_DONE)
            }
        }
    }

    // Moments share the exact-source playback address with marks, but never count as personal events.
    func addMoment(_ mark: ViewingMark, jpeg: Data?) throws {
        guard mark.position.isFinite, mark.position >= 0, !mark.sourceID.isEmpty else {
            throw BeachError("精彩时刻的片源或播放位置无效。")
        }
        try database { db in
            try query(db, "INSERT INTO moments(id,film,source,created,payload,jpeg) VALUES (?,?,?,?,?,?)") { stmt in
                try check(sqlite3_bind_text(stmt, 1, mark.id.uuidString, -1, transient))
                try check(sqlite3_bind_int64(stmt, 2, Int64(mark.filmID)))
                try check(sqlite3_bind_text(stmt, 3, mark.sourceID, -1, transient))
                try check(sqlite3_bind_double(stmt, 4, mark.date.timeIntervalSince1970))
                try bind(JSONEncoder().encode(mark), stmt, 5)
                if let jpeg, !jpeg.isEmpty, jpeg.count <= 256 * 1024 { try bind(jpeg, stmt, 6) }
                try check(sqlite3_step(stmt), SQLITE_DONE)
            }
        }
    }

    func moments(filmID: Int? = nil, sourceID: String? = nil) throws -> [ViewingMoment] {
        try database { db in
            var sql = "SELECT payload,note,collection FROM moments WHERE 1"
            if filmID != nil { sql += " AND film=?1" }
            if sourceID != nil { sql += " AND source=?2" }
            return try query(db, sql + " ORDER BY created DESC") { stmt in
                if let filmID { try check(sqlite3_bind_int64(stmt, 1, Int64(filmID))) }
                if let sourceID { try check(sqlite3_bind_text(stmt, 2, sourceID, -1, transient)) }
                var rows = [ViewingMoment]()
                while true {
                    let status = sqlite3_step(stmt)
                    if status == SQLITE_DONE { break }
                    try check(status, SQLITE_ROW)
                    guard let note = sqlite3_column_text(stmt, 1), let collection = sqlite3_column_text(stmt, 2) else {
                        throw BeachError("精彩时刻已损坏。")
                    }
                    rows.append(ViewingMoment(mark: try decode(ViewingMark.self, stmt, 0),
                                              note: String(cString: note), collection: String(cString: collection)))
                }
                return sourceID == nil ? rows : rows.sorted { $0.mark.position < $1.mark.position }
            }
        }
    }

    func momentJPEG(_ id: UUID) throws -> Data? {
        try Task.checkCancellation()
        return try database { db in
            try query(db, "SELECT jpeg FROM moments WHERE id=?") { stmt -> Data? in
                try check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient))
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { return nil }
                try check(status, SQLITE_ROW)
                guard let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            }
        }
    }

    func editMoment(_ id: UUID, note: String, collection: String) throws {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let collection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard note.count <= 500, collection.count <= 64 else { throw BeachError("备注最多 500 字，合集名最多 64 字。") }
        try database { db in
            try query(db, "UPDATE moments SET note=?, collection=? WHERE id=?") { stmt in
                try check(sqlite3_bind_text(stmt, 1, note, -1, transient))
                try check(sqlite3_bind_text(stmt, 2, collection, -1, transient))
                try check(sqlite3_bind_text(stmt, 3, id.uuidString, -1, transient))
                try check(sqlite3_step(stmt), SQLITE_DONE)
                guard sqlite3_changes(db) == 1 else { throw BeachError("该精彩时刻已删除。") }
            }
        }
    }

    func removeMoment(_ id: UUID) throws {
        try database { db in
            try query(db, "DELETE FROM moments WHERE id=?") { stmt in
                try check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient))
                try check(sqlite3_step(stmt), SQLITE_DONE)
            }
        }
    }

    func marks(filmID: Int, sourceID: String) throws -> [ViewingMark] {
        try database { db in
            try readMarks(db, filter: (filmID, sourceID)).sorted { $0.position < $1.position }
        }
    }

    private func readMarks(_ db: OpaquePointer, filter: (Int, String)? = nil) throws -> [ViewingMark] {
        let clause = filter == nil ? "" : " WHERE film=? AND source=?"
        return try query(db, "SELECT payload FROM marks" + clause + " ORDER BY created DESC") { stmt in
            if let (id, source) = filter {
                try check(sqlite3_bind_int64(stmt, 1, Int64(id)))
                try check(sqlite3_bind_text(stmt, 2, source, -1, transient))
            }
            var result = [ViewingMark]()
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { return result }
                try check(status, SQLITE_ROW)
                result.append(try decode(ViewingMark.self, stmt, 0))
            }
        }
    }

    func daySummary(on date: Date) throws -> (seconds: Double, films: Int, marks: Int) {
        guard let day = Calendar.current.dateInterval(of: .day, for: date) else { return (0, 0, 0) }
        return try database { db in
            try query(db, """
                SELECT total(seconds), count(DISTINCT film),
                    (SELECT count(*) FROM marks WHERE created >= ?1 AND created < ?2)
                FROM hours WHERE hour >= ?1 AND hour < ?2
                """) { stmt in
                try check(sqlite3_bind_double(stmt, 1, day.start.timeIntervalSince1970))
                try check(sqlite3_bind_double(stmt, 2, day.end.timeIntervalSince1970))
                try check(sqlite3_step(stmt), SQLITE_ROW)
                return (sqlite3_column_double(stmt, 0), Int(sqlite3_column_int64(stmt, 1)),
                        Int(sqlite3_column_int64(stmt, 2)))
            }
        }
    }

    func snapshot() throws -> ViewingSnapshot {
        try database { db in
            var result = ViewingSnapshot(marks: try readMarks(db))
            try query(db, "SELECT hour,film,title,tags,seconds FROM hours ORDER BY hour") { stmt in
                while true {
                    let status = sqlite3_step(stmt)
                    if status == SQLITE_DONE { break }
                    try check(status, SQLITE_ROW)
                    guard let title = sqlite3_column_text(stmt, 2) else { continue }
                    result.hours.append(ViewingHour(date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                        filmID: Int(sqlite3_column_int64(stmt, 1)), title: String(cString: title),
                        tags: try decode([String].self, stmt, 3), seconds: sqlite3_column_double(stmt, 4)))
                }
            }
            return result
        }
    }

    func invalidate() { erased = true }
}
