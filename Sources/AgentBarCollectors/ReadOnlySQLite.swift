import Foundation
import AgentBarCore
import SQLite3

/// An agent's SQLite store opened read-only, as upstream opens them
/// (`file:…?mode=ro`, `PRAGMA query_only`): the agent may be writing it right
/// now, so no `immutable=1`, and a live database with an active WAL still
/// reads. Values come back typed as SQLite stored them: NULL is nil (upstream's
/// `is None` checks depend on it), INTEGER Int64, REAL Double, TEXT String,
/// BLOB Data.
final class CollectorSQLiteDB {
    struct Failure: Error { let message: String }

    private var handle: OpaquePointer?

    /// nil when the file isn't there or can't be opened read-only.
    init?(_ url: URL, timeoutMs: Int32 = 2000) {
        guard Paths.isFile(url) else { return nil }
        var parts = URLComponents()
        parts.scheme = "file"
        parts.path = url.resolvingSymlinksInPath().path
        parts.queryItems = [URLQueryItem(name: "mode", value: "ro")]
        guard let uri = parts.string else { return nil }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        handle = db
        sqlite3_busy_timeout(db, timeoutMs)
        do { try exec("PRAGMA query_only = ON") } catch { sqlite3_close(db); handle = nil; return nil }
    }

    deinit { if let handle { sqlite3_close(handle) } }

    var lastError: String { handle.map { String(cString: sqlite3_errmsg($0)) } ?? "closed" }

    func exec(_ sql: String) throws {
        try each(sql) { _ in }
    }

    /// Stream every row of `sql` through `body`, never collecting them.
    func each(_ sql: String, _ params: [Any?] = [], _ body: ([Any?]) throws -> Void) throws {
        guard let handle else { throw Failure(message: "closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Failure(message: lastError)
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case nil: sqlite3_bind_null(stmt, idx)
            case let s as String: sqlite3_bind_text(stmt, idx, s, -1, transient)
            case let n as Int: sqlite3_bind_int64(stmt, idx, Int64(n))
            case let d as Double: sqlite3_bind_double(stmt, idx, d)
            default: sqlite3_bind_null(stmt, idx)
            }
        }
        let count = sqlite3_column_count(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else { throw Failure(message: lastError) }
            var row: [Any?] = []
            row.reserveCapacity(Int(count))
            for c in 0..<count {
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_NULL: row.append(nil)
                case SQLITE_INTEGER: row.append(sqlite3_column_int64(stmt, c))
                case SQLITE_FLOAT: row.append(sqlite3_column_double(stmt, c))
                case SQLITE_TEXT:
                    let n = Int(sqlite3_column_bytes(stmt, c))
                    if let p = sqlite3_column_text(stmt, c) {
                        row.append(String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self))
                    } else { row.append("") }
                default:
                    let n = Int(sqlite3_column_bytes(stmt, c))
                    if let p = sqlite3_column_blob(stmt, c) { row.append(Data(bytes: p, count: n)) } else { row.append(Data()) }
                }
            }
            try body(row)
        }
    }

    func rows(_ sql: String, _ params: [Any?] = []) throws -> [[Any?]] {
        var out: [[Any?]] = []
        try each(sql, params) { out.append($0) }
        return out
    }

    func tables() throws -> Set<String> {
        Set(try rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.first as? String })
    }

    func columns(_ table: String) -> Set<String> {
        let quoted = table.replacingOccurrences(of: "\"", with: "\"\"")
        guard let list = try? rows("PRAGMA table_info(\"\(quoted)\")") else { return [] }
        return Set(list.compactMap { $0.count > 1 ? $0[1] as? String : nil })
    }
}

/// A SQLite value as Python's str() would print it, for ids and names.
func sqliteText(_ value: Any?) -> String {
    switch value {
    case nil: return ""
    case let s as String: return s
    case let n as Int64: return String(n)
    case let d as Double: return String(d)
    case let data as Data: return String(decoding: data, as: UTF8.self)
    default: return "\(value!)"
    }
}

/// A SQLite value as the JSON-ish value the shared readers take (Int64 as
/// NSNumber), so number()/tokenCount()/localDay() read it as upstream does.
func sqliteValue(_ value: Any?) -> Any? {
    switch value {
    case let n as Int64: return NSNumber(value: n)
    case let d as Double: return NSNumber(value: d)
    case let data as Data: return String(decoding: data, as: UTF8.self)
    default: return value
    }
}
