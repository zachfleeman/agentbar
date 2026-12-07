import Foundation
import SQLite3

// opencode's message stores (`message` and V2 `session_message`), opened
// read-only. Port of collectors.py opencode_db, opencode_credential_key,
// _opencode_tokens, _opencode_row and scan_opencode.

public enum OpenCode {
    /// The database opencode itself reads.
    ///
    /// OPENCODE_DB points opencode at another database, as the CLI itself reads
    /// it; a relative name lives beside the default one. Only a build whose
    /// channel was literally "v2" wrote opencode-v2.db, so it is a fallback for
    /// those installs alone.
    public static var db: URL {
        let root = Paths.xdgDataHome.appendingPathComponent("opencode", isDirectory: true)
        if let configured = Env.get("OPENCODE_DB") {
            let path = Pi.expandUser(configured)
            return path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
        }
        let normal = root.appendingPathComponent("opencode.db")
        let legacy = root.appendingPathComponent("opencode-v2.db")
        return !Paths.isFile(normal) && Paths.isFile(legacy) ? legacy : normal
    }

    public static var authFile: URL { Paths.xdgDataHome.appendingPathComponent("opencode/auth.json") }

    /// The key of opencode's active credential for an integration ("fireworks-ai",
    /// "openrouter"), from the credential table in its database, where opencode 2
    /// keeps what `opencode auth login` and `opencode auth import` save. Nil when
    /// there is none or the database can't be read.
    public static func credentialKey(_ integration: String) -> String? {
        let path = db
        guard Paths.isFile(path), let conn = SQLiteReader(path) else { return nil }
        guard let row = try? conn.rows(
            "SELECT value FROM credential WHERE integration_id = ? AND active = 1 ORDER BY time_updated DESC LIMIT 1",
            [.text(integration)]).first,
            let value = row[0].json as? JSONObject,
            (value["type"] as? String) == "key" else { return nil }
        let key = pyOrStr(value["key"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// The `key` of `provider`'s entry in opencode's older auth.json, as the
    /// collectors that fall back to it read it. Nil when there is none.
    public static func authKey(_ provider: String) -> String? {
        guard let entry = readJSON(authFile)[provider] as? JSONObject else { return nil }
        let key = pyOrStr(entry["key"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// Rows for replies whose provider matches one of `providers` (prefilter
    /// substrings) and that `accept` takes.
    ///
    /// `providers` are the provider ids the rows may carry, as LIKE prefixes: a
    /// row whose JSON names none of them is skipped before any parse. End one
    /// with `"` to match the whole id. They only keep other rows out of the
    /// parse; `accept` stays the authority for the rows that reach it.
    ///
    /// V2's `session_message` is read first, then the original `message` store,
    /// deduplicated by message id, leaving out the copies a fork makes. Read-only:
    /// opencode may be writing right now. A scan cut short by a database error
    /// still hands back what it read, but says it is incomplete, so it is never
    /// cached as the whole story.
    public static func scan(providers: [String], accept: Accept) -> (rows: [UsageRow], complete: Bool) {
        let path = db
        guard Paths.isFile(path) else { return ([], true) }
        guard let conn = SQLiteReader(URL(fileURLWithPath: Pi.realPath(path.path))) else { return ([], false) }
        return withoutActuallyEscaping(accept) { accept in
            let scan = OpenCodeScan(conn: conn, accept: accept)
            do {
                try scan.run(providers: providers)
            } catch {
                // Transient lock, schema migration, corruption: the numbers stop here,
                // incomplete.
                return (scan.answered(), false)
            }
            return (scan.answered(), true)
        }
    }

    /// (input, output, cache read, cache write) of an opencode `tokens`
    /// object, each count one tokenCount() trusts.
    static func tokens(_ value: Any?) -> (Int, Int, Int, Int) {
        let tokens = obj(value)
        let cache = obj(tokens["cache"])
        // opencode keeps thinking tokens out of output; both are generated.
        return (tokenCount(tokens["input"]), tokenCount(tokens["output"]) + tokenCount(tokens["reasoning"]),
                tokenCount(cache["read"]), tokenCount(cache["write"]))
    }

    static func spent(_ t: (Int, Int, Int, Int)) -> Bool { t.0 != 0 || t.1 != 0 || t.2 != 0 || t.3 != 0 }

    // Shared by both message stores. The original `message` table keeps the
    // provider and model at the top level; the V2 `session_message` table nests
    // them under `model` and keeps the role in its `type` column, with a
    // compaction's tokens spent like any reply's. `empty` keeps a row that
    // spent nothing, for the prompt it books; a user row is one such.
    static func row(_ sessionID: SQLiteValue, _ value: Any?, _ rowType: String, _ created: Any?, _ accept: Accept, empty: Bool = false) -> UsageRow? {
        guard let entry = value as? JSONObject else { return nil }
        let roleValue = entry["role"]
        let kinds = empty ? ["assistant", "compaction", "user"] : ["assistant", "compaction"]
        let role: String? = pyTruthy(roleValue) ? roleValue as? String : rowType
        guard let role, kinds.contains(role) else { return nil }
        let nested = obj(entry["model"])
        let provider = pyOrStr(entry["providerID"], nested["providerID"])
        let model = pyOrStr(entry["modelID"], nested["id"], nested["modelID"])
        guard accept(provider, model, entry) else { return nil }
        let isUser = (entry["role"] as? String) == "user"
        // A user row spent nothing, whatever it claims.
        let (input, output, cacheRead, cacheWrite) = tokens(isUser ? [:] as JSONObject : entry["tokens"])
        if !(spent((input, output, cacheRead, cacheWrite)) || empty) { return nil }
        // The message's own time, else the row's: none at all is today's, and an
        // untrusted one, zero included, skips only this row.
        let createdAt = pyNone(obj(entry["time"])["created"])
        guard let day = localDay(createdAt ?? created) else { return nil }
        // One key per session id across both stores: a migrated session is one.
        let cost = isUser ? 0 : dollars(entry["cost"])
        return UsageRow(day: day, session: "opencode:" + sessionID.pyStr, provider: provider, model: model, input: input, output: output,
                        cacheRead: cacheRead, cacheWrite: cacheWrite, cost: cost)
    }
}

/// Which typed prompt a row answers (collectors.py's `turn`).
enum OpenCodeTurn: Hashable {
    case message(String)
    case parent(String, String)
    case asked(String, String)
}

/// One scan_opencode run: its state lives here instead of in closures.
final class OpenCodeScan {
    let conn: SQLiteReader
    let accept: Accept
    var rows: [UsageRow] = []
    /// The typed prompt each row answers, and where it falls among the steps
    /// answering the same one; the first step books the prompt.
    var turns: [(turn: OpenCodeTurn?, spentAt: Int, id: String)] = []
    var seen = Set<String>()
    /// A subagent's session: the prompts in it are the model's, not typed.
    var children = Set<String>()
    /// The original store's first step answering each user message, whichever
    /// provider took it, by (session, parentID).
    var firsts: [OpenCodeTurn: String] = [:]

    enum TurnArg { case fromRow, none, some(OpenCodeTurn) }

    init(conn: SQLiteReader, accept: @escaping Accept) {
        self.conn = conn
        self.accept = accept
    }

    /// `turn` is the prompt the row answers, .none for none, or .fromRow to read
    /// it from the row; `empty` keeps a row that spent nothing, for that prompt,
    /// dated `typed`, the day it was typed (nil when that can't be trusted).
    /// One row that still fails must not take the scan down with it.
    func take(_ messageID: SQLiteValue, _ sessionID: SQLiteValue, _ raw: SQLiteValue, _ rowType: String, _ created: Any?,
              since: Any? = nil, turn: TurnArg = .fromRow, empty: Bool = false, typed: String? = nil) {
        guard let entryValue = raw.json else { return }
        let entry = obj(entryValue)
        // A copy a fork made predates the session holding it.
        let spentAt = number(obj(entry["time"])["created"])
        if spentAt != 0 && spentAt < number(since) { return }
        guard var row = OpenCode.row(sessionID, entryValue, rowType, created, accept, empty: empty) else { return }
        let id = messageID.pyStr
        // A migrated message can sit in both stores under the same id.
        if seen.contains(id) { return }
        seen.insert(id)
        if empty && row.totalTokens == 0 {
            // A failed reply is only its prompt, which counts on its own day.
            guard let typed else { return }
            row.day = typed
        }
        var resolved: OpenCodeTurn?
        switch turn {
        case .none: resolved = nil
        case .some(let t): resolved = t
        case .fromRow:
            // The original store's steps name the user message they answer; a
            // compaction's summary answers the marker opencode adds, no prompt.
            let summary = entry["summary"]
            if (isJSONBool(summary) && (summary as! NSNumber).boolValue) || (entry["mode"] as? String) == "compaction" {
                resolved = nil
            } else if let parent = entry["parentID"] as? String, !parent.isEmpty {
                let key = OpenCodeTurn.parent(sessionID.pyStr, parent)
                // A later step, even one another provider's first, answers none.
                resolved = (firsts[key] ?? id) != id ? nil : key
            } else {
                resolved = .message(id)
            }
        }
        if children.contains(sessionID.pyStr) { resolved = nil }
        rows.append(row)
        turns.append((resolved, spentAt, id))
    }

    func answered() -> [UsageRow] {
        var first: [OpenCodeTurn: Int] = [:]
        for (index, item) in turns.enumerated() {
            guard let turn = item.turn else { continue }
            if let current = first[turn] {
                let other = turns[current]
                if item.spentAt < other.spentAt || (item.spentAt == other.spentAt && pyLess(item.id, other.id)) { first[turn] = index }
            } else {
                first[turn] = index
            }
        }
        return rows.enumerated().map { index, row in
            var row = row
            row.prompts = turns[index].turn.map { first[$0] == index } == true ? 1 : 0
            return row
        }
    }

    func columns(_ table: String) -> Set<String> {
        guard let rows = try? conn.rows("PRAGMA table_info(\(table))") else { return [] }
        return Set(rows.compactMap { $0.count > 1 ? $0[1].pyStr : nil })
    }

    func run(providers: [String]) throws {
        try conn.exec("PRAGMA query_only = ON")
        let patterns: [SQLiteValue] = providers.map { .text("%\"providerID\"%:%\"\($0)%") }
        let tables = Set(try conn.rows("SELECT name FROM sqlite_master WHERE type = 'table'").map { $0[0].pyStr })
        let sessionColumns = tables.contains("session") ? columns("session") : []
        if sessionColumns.isSuperset(of: ["id", "parent_id"]) {
            children = Set(try conn.rows("SELECT id FROM session WHERE parent_id IS NOT NULL").map { $0[0].pyStr })
        }
        try readV2(patterns: patterns, tables: tables)
        try readMessages(patterns: patterns, tables: tables, sessionColumns: sessionColumns)
    }

    func readV2(patterns: [SQLiteValue], tables: Set<String>) throws {
        let columns = tables.contains("session_message") ? columns("session_message") : []
        guard columns.isSuperset(of: ["id", "session_id", "type", "data"]), !patterns.isEmpty else { return }
        // V2 keeps typed prompts as `user` rows without a model, so each books
        // the first reply after it in its session, one whose request failed
        // and spent nothing too; `synthetic` rows are the ones opencode adds
        // itself. A session without any keeps a prompt per reply.
        var asked = Set<String>()
        // Each reply booking a prompt, and the day its first user row was typed.
        var replies: [String: String?] = [:]
        let order = columns.contains("seq") ? "seq" : columns.contains("time_created") ? "time_created" : ""
        if !order.isEmpty {
            for r in try conn.rows(
                "SELECT u.session_id, (SELECT a.id FROM session_message a WHERE a.session_id = u.session_id AND a.type = 'assistant'"
                + " AND (a.\(order) > u.\(order) OR (a.\(order) = u.\(order) AND a.id > u.id)) ORDER BY a.\(order), a.id LIMIT 1),"
                + " CASE WHEN json_valid(u.data) THEN json_extract(u.data, '$.time.created') END,"
                + " \(columns.contains("time_created") ? "u.time_created" : "NULL")"
                + " FROM session_message u WHERE u.type = 'user' ORDER BY u.\(order), u.id") {
                asked.insert(r[0].pyStr)
                if r[1] != .null, replies[r[1].pyStr] == nil {
                    // The user row's own time, else the row's, as OpenCode.row reads it.
                    replies[r[1].pyStr] = .some(localDay(r[2] == .null ? r[3].any : r[2].any))
                }
            }
        }
        let created = columns.contains("time_created") ? "m.time_created" : "NULL"
        var source = "session_message m"
        var forkFilter = ""
        if columns.contains("time_created") && tables.contains("session_v2") && self.columns("session_v2").isSuperset(of: ["id", "fork_session_id", "time_created"]) {
            // A fork copies its source session's messages under new ids; only
            // what came after the fork was spent in it.
            source += " LEFT JOIN session_v2 s ON s.id = m.session_id"
            forkFilter = " AND (s.fork_session_id IS NULL OR m.time_created >= s.time_created)"
        }
        let gate = patterns.map { _ in "m.data LIKE ?" }.joined(separator: " OR ")
        for r in try conn.rows(
            "SELECT m.id, m.session_id, m.type, \(created), m.data FROM \(source)"
            + " WHERE m.type IN ('assistant', 'compaction') AND (\(gate))" + forkFilter, patterns) {
            let (messageID, sessionID, rowType) = (r[0], r[1], r[2])
            let turn: OpenCodeTurn?
            if rowType == .text("compaction") || (asked.contains(sessionID.pyStr) && replies[messageID.pyStr] == nil) {
                turn = nil
            } else {
                turn = .message(messageID.pyStr)
            }
            take(messageID, sessionID, r[4], rowType == .null ? "" : rowType.pyStr, r[3].any, turn: turn.map(TurnArg.some) ?? .none,
                 empty: turn != nil && asked.contains(sessionID.pyStr), typed: replies[messageID.pyStr] ?? nil)
        }
    }

    func readMessages(patterns: [SQLiteValue], tables: Set<String>, sessionColumns: Set<String>) throws {
        let columns = tables.contains("message") ? columns("message") : []
        guard columns.isSuperset(of: ["session_id", "data"]), !patterns.isEmpty else { return }
        let rowID = columns.contains("id") ? "m.id" : "m.rowid"
        var source = "message m"
        var sessionCreated = "NULL"
        if tables.contains("session") && sessionColumns.isSuperset(of: ["id", "time_created"]) {
            // A fork here is a plain new session holding copies of its source's
            // messages under new ids, each keeping its original time.created, so
            // a message older than its session was spent in the source.
            source += " LEFT JOIN session s ON s.id = m.session_id"
            sessionCreated = "s.time_created"
        }
        let gate = patterns.map { _ in "m.data LIKE ?" }.joined(separator: " OR ")
        // This collector's own steps and prompts, read before the first steps
        // they need, which are looked up for their sessions alone.
        let ownSteps = try conn.rows(
            "SELECT \(rowID), m.session_id, m.data, \(sessionCreated) FROM \(source)"
            + " WHERE m.data LIKE '%\"role\"%:%\"assistant\"%' AND (\(gate))", patterns)
        let ownPrompts = try conn.rows(
            "SELECT \(rowID), m.session_id, m.data, \(sessionCreated) FROM \(source)"
            + " WHERE m.data LIKE '%\"role\"%:%\"user\"%' AND (\(gate))", patterns)
        // The first step that spent tokens on each user message across every
        // provider, so a tool loop that switches providers books its prompt
        // once, on whichever collector took that step. Only valid JSON is read,
        // so one odd row can't fail the query, and a step counts as first only
        // if take() would keep it: its tokens and time pass the same checks,
        // so a damaged step never takes the prompt from a valid one after it.
        // A session's first steps are its own, so only the sessions above are
        // read, through opencode's index on session_id, each id as stored.
        var sessions: [SQLiteValue] = []
        var sessionSet = Set<SQLiteValue>()
        for r in ownSteps + ownPrompts where sessionSet.insert(r[1]).inserted { sessions.append(r[1]) }
        if !sessions.isEmpty {
            let list = try JSONSerialization.data(withJSONObject: sessions.map { $0.any ?? NSNull() })
            for r in try conn.rows(
                "SELECT session_id, parent, id, created, tokens, since"
                + " FROM (SELECT id, session_id, j, since, json_extract(j, '$.parentID') AS parent, json_extract(j, '$.time.created') AS created,"
                + " json_extract(j, '$.tokens') AS tokens"
                + " FROM (SELECT \(rowID) AS id, m.session_id, CASE WHEN json_valid(m.data) THEN m.data END AS j, \(sessionCreated) AS since"
                + " FROM \(source) WHERE m.session_id IN (SELECT value FROM json_each(?))"
                + " AND m.data LIKE '%\"parentID\"%' AND m.data LIKE '%\"role\"%:%\"assistant\"%'))"
                + " WHERE typeof(parent) = 'text' AND parent != '' AND typeof(tokens) = 'text'"
                + " AND json_extract(j, '$.summary') IS NOT 1 AND json_extract(j, '$.mode') IS NOT 'compaction'"
                + " ORDER BY session_id, parent, created, CAST(id AS TEXT)", [.text(String(decoding: list, as: UTF8.self))]) {
                let turn = OpenCodeTurn.parent(r[0].pyStr, r[1].pyStr)
                if firsts[turn] != nil { continue }
                let spentAt = number(r[3].any)
                guard let tokens = r[4].json, OpenCode.spent(OpenCode.tokens(tokens)), localDay(r[3].any) != nil,
                      !(spentAt != 0 && spentAt < number(r[5].any)) else { continue }
                firsts[turn] = r[2].pyStr
            }
        }
        for r in ownSteps {
            take(r[0], r[1], r[2], "", nil, since: r[3].any)
        }
        // A typed prompt no step answered (its request failed or was cut off)
        // books itself, without tokens, on the model the user row names, the
        // one opencode sent it to. A compaction's marker is answered by its
        // summary, and one in a subagent's session isn't typed.
        var waiting: [(id: SQLiteValue, session: String, entry: JSONObject)] = []
        for r in ownPrompts {
            guard let entry = r[2].json as? JSONObject, (entry["role"] as? String) == "user", !children.contains(r[1].pyStr),
                  firsts[.parent(r[1].pyStr, r[0].pyStr)] == nil else { continue }
            let typedAt = number(obj(entry["time"])["created"])
            if typedAt != 0 && typedAt < number(r[3].any) { continue }
            waiting.append((r[0], r[1].pyStr, entry))
        }
        guard !waiting.isEmpty else { return }
        // The steps that did answer them: a compaction's summary, or a failed
        // request, whose id V2 may have booked the prompt under already.
        let waitingSessions = Set(waiting.map(\.session)).sorted(by: pyLess)
        var steps: [OpenCodeTurn: String] = [:]
        var compacted = Set<OpenCodeTurn>()
        for start in stride(from: 0, to: waitingSessions.count, by: 500) {
            let batch = Array(waitingSessions[start..<min(start + 500, waitingSessions.count)])
            for r in try conn.rows(
                "SELECT \(rowID), m.session_id, m.data FROM message m WHERE m.session_id IN (\(batch.map { _ in "?" }.joined(separator: ", ")))"
                + " AND m.data LIKE '%\"parentID\"%' AND m.data LIKE '%\"role\"%:%\"assistant\"%'"
                + " ORDER BY \(columns.contains("time_created") ? "m.time_created, " : "")CAST(\(rowID) AS TEXT)", batch.map { .text($0) }) {
                guard let step = r[2].json as? JSONObject else { continue }
                let key = OpenCodeTurn.parent(r[1].pyStr, pyStr(step["parentID"]))
                let summary = step["summary"]
                if (isJSONBool(summary) && (summary as! NSNumber).boolValue) || (step["mode"] as? String) == "compaction" {
                    compacted.insert(key)
                }
                if steps[key] == nil { steps[key] = r[0].pyStr }
            }
        }
        for item in waiting {
            let key = OpenCodeTurn.parent(item.session, item.id.pyStr)
            // opencode writes the step before it sends the request, so a user
            // row no step names was refused before sending (an unknown model or
            // provider) and counts nowhere.
            guard let stepID = steps[key], !compacted.contains(key), !seen.contains(stepID),
                  let row = OpenCode.row(.text(item.session), item.entry, "user", nil, accept, empty: true) else { continue }
            seen.insert(stepID)
            rows.append(row)
            turns.append((.asked(item.session, item.id.pyStr), 0, item.id.pyStr))
        }
    }
}

// MARK: - SQLite, read-only

/// One SQLite column value, typed as SQLite stored it.
enum SQLiteValue: Hashable {
    case null, int(Int64), real(Double), text(String), blob(Data)

    /// As Python's sqlite3 hands it back, for number() and localDay().
    var any: Any? {
        switch self {
        case .null: return nil
        case .int(let v): return NSNumber(value: v)
        case .real(let v): return NSNumber(value: v)
        case .text(let v): return v
        case .blob(let v): return v
        }
    }

    /// Python's str() of it.
    var pyStr: String {
        switch self {
        case .null: return "None"
        case .int(let v): return String(v)
        case .real(let v): return AgentBarCore.pyStr(NSNumber(value: v))
        case .text(let v): return v
        case .blob(let v): return "b'\(String(decoding: v, as: UTF8.self))'"
        }
    }

    /// json.loads of a text or blob column, nil when it isn't JSON.
    var json: Any? {
        switch self {
        case .text(let v): return lenientJSON(Data(v.utf8))
        case .blob(let v): return lenientJSON(v)
        default: return nil
        }
    }
}

struct SQLiteError: Error { let message: String }

/// A database opened read-only through a `file:` URI with `mode=ro`, as
/// collectors.py connects.
final class SQLiteReader {
    private var handle: OpaquePointer?

    init?(_ path: URL) {
        let uri = URL(fileURLWithPath: path.path).absoluteString + "?mode=ro"
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            handle = nil
            return nil
        }
        sqlite3_busy_timeout(handle, 2000)
    }

    deinit { sqlite3_close(handle) }

    private var error: SQLiteError { SQLiteError(message: String(cString: sqlite3_errmsg(handle))) }

    func exec(_ sql: String) throws {
        _ = try rows(sql)
    }

    func rows(_ sql: String, _ binds: [SQLiteValue] = []) throws -> [[SQLiteValue]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw error
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in binds.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .null: sqlite3_bind_null(statement, index)
            case .int(let v): sqlite3_bind_int64(statement, index, v)
            case .real(let v): sqlite3_bind_double(statement, index, v)
            case .text(let v): sqlite3_bind_text(statement, index, v, -1, transient)
            case .blob(let v): _ = v.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(v.count), transient) }
            }
        }
        var out: [[SQLiteValue]] = []
        let count = sqlite3_column_count(statement)
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw error }
            var row: [SQLiteValue] = []
            row.reserveCapacity(Int(count))
            for column in 0..<count {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row.append(.int(sqlite3_column_int64(statement, column)))
                case SQLITE_FLOAT: row.append(.real(sqlite3_column_double(statement, column)))
                case SQLITE_TEXT: row.append(.text(String(cString: sqlite3_column_text(statement, column))))
                case SQLITE_BLOB:
                    let size = Int(sqlite3_column_bytes(statement, column))
                    row.append(.blob(size > 0 ? Data(bytes: sqlite3_column_blob(statement, column), count: size) : Data()))
                default: row.append(.null)
                }
            }
            out.append(row)
        }
        return out
    }

    /// The key of opencode's active credential for an integration
    /// ("openrouter", "zai"), from the `credential` table of its database;
    /// nil when there is none. STUB: the opencode reader port fills it in.
    public static func credentialKey(_ integration: String) -> String? { nil }
}
