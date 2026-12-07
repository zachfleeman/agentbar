import Foundation
import AgentBarCore
import SQLite3

/// Another program's SQLite database, opened read-only (Python's
/// `sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True,
/// timeout=2)`), so a collector never writes to an agent's store. Rows come
/// back as untrusted values: NSNumber for integers and reals, String for
/// text, Data for blobs, NSNull for NULL.
final class ReadOnlyDB {
    private var handle: OpaquePointer?

    /// nil when the file can't be opened as a database.
    init?(_ url: URL) {
        let resolved = url.resolvingSymlinksInPath()
        let uri = URL(fileURLWithPath: resolved.path).absoluteString + "?mode=ro"
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 2000)
        handle = db
    }

    deinit { close() }

    func close() {
        if let handle { sqlite3_close(handle) }
        handle = nil
    }

    /// Every row `sql` answers with `params` bound as text, or nil when the
    /// statement fails (a missing table or column, a locked or damaged file).
    func rows(_ sql: String, _ params: [String] = []) -> [[Any]]? {
        guard let handle else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, param) in params.enumerated() {
            sqlite3_bind_text(statement, Int32(i + 1), param, -1, transient)
        }
        var out: [[Any]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return out }
            guard step == SQLITE_ROW else { return nil }
            var row: [Any] = []
            for column in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row.append(NSNumber(value: sqlite3_column_int64(statement, column)))
                case SQLITE_FLOAT: row.append(NSNumber(value: sqlite3_column_double(statement, column)))
                case SQLITE_TEXT:
                    row.append(sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "")
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if let bytes = sqlite3_column_blob(statement, column), count > 0 {
                        row.append(Data(bytes: bytes, count: count))
                    } else {
                        row.append(Data())
                    }
                default: row.append(NSNull())
                }
            }
            out.append(row)
        }
    }

    /// Open `url`, run one query, close: nil when either fails.
    static func query(_ url: URL, _ sql: String, _ params: [String] = []) -> [[Any]]? {
        guard let db = ReadOnlyDB(url) else { return nil }
        defer { db.close() }
        return db.rows(sql, params)
    }
}

// MARK: - Python value semantics the ports lean on

enum Py {

    /// Python truthiness of a parsed JSON value.
    static func truthy(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: return false
        case let s as String: return !s.isEmpty
        case let n as NSNumber: return n.doubleValue != 0
        case let d as [String: Any]: return !d.isEmpty
        case let a as [Any]: return !a.isEmpty
        default: return true
        }
    }

    /// Python's `str(value)` for scalars a JSON parse can give (None is "None").
    static func str(_ value: Any?) -> String {
        switch value {
        case nil, is NSNull: return "None"
        case let s as String: return s
        case let n as NSNumber where isJSONBool(n): return n.boolValue ? "True" : "False"
        case let n as NSNumber:
            let d = n.doubleValue
            if CFNumberIsFloatType(n) { return d == d.rounded() && abs(d) < 1e16 ? String(format: "%.1f", d) : "\(d)" }
            return n.stringValue
        default: return "\(value!)"
        }
    }

    /// `str(value or "")`: the value as text, "" when it is falsy.
    static func textOr(_ value: Any?) -> String { truthy(value) ? str(value) : "" }

    /// Python's `float(value)` for a value from disk or the network: a number or
    /// numeric text, never a boolean; nil when it isn't one.
    static func float(_ value: Any?) -> Double? {
        if value == nil || value is NSNull || isJSONBool(value) { return nil }
        if let n = jsonNumber(value) { return n }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// `d.get(a, d.get(b))`: the first key when present at all, else the second.
    static func either(_ d: JSONObject, _ a: String, _ b: String) -> Any? {
        let v = d.keys.contains(a) ? d[a] : d[b]
        return v is NSNull ? nil : v
    }

    /// Session roots by realpath, so an override that aliases another root
    /// through a symlink is scanned under one spelling. A root inside another is
    /// already read with it, so it is dropped rather than counted twice
    /// (collectors.py canonical_roots).
    static func canonicalRoots(_ roots: [URL]) -> [URL] {
        var seen = Set<String>()
        let canonical = roots.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }.filter { seen.insert($0).inserted }
        return canonical.filter { root in
            !canonical.contains { other in other != root && (root.hasPrefix(other.hasSuffix("/") ? other : other + "/")) }
        }.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// The names in a directory, sorted, [] when it can't be listed. Python's
    /// pathlib glob matches dot-names with `*` too, so nothing is skipped.
    static func listDir(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }
}
