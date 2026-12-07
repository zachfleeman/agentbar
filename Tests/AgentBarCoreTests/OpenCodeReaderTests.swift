import SQLite3
import XCTest
@testable import AgentBarCore

// OpenCode.scan against fixture databases holding the tables upstream's
// reader queries, shaped as opencode 1.19.3 writes them. The cases are
// upstream's test/agent-usage-partition-test.sh fixtures for opencode,
// checked per reader with each collector's prefilter and filter.

fileprivate let ocEnv = ["HOME", "AGENTBAR_STATE_DIR", "AGENTBAR_CACHE_DIR", "AGENTBAR_CONFIG_DIR", "PI_CODING_AGENT_DIR",
                         "PI_CODING_AGENT_SESSION_DIR", "OPENCODE_DB", "XDG_DATA_HOME"]

/// A writable fixture database.
fileprivate final class FixtureDB {
    var handle: OpaquePointer?

    init(_ url: URL) {
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
    }

    deinit { sqlite3_close(handle) }

    func exec(_ sql: String) {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &error) != SQLITE_OK {
            XCTFail("sqlite: \(String(cString: error!)) in \(sql)")
            sqlite3_free(error)
        }
    }

    /// INSERT with each value a literal: String quoted, JSONObject as JSON text, nil NULL.
    func insert(_ table: String, _ values: [Any?]) {
        let literals = values.map { value -> String in
            switch value {
            case nil: return "NULL"
            case let s as String: return "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
            case let d as JSONObject:
                let text = String(decoding: try! JSONSerialization.data(withJSONObject: d), as: UTF8.self)
                return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
            default: return "\(value!)"
            }
        }
        exec("INSERT INTO \(table) VALUES (\(literals.joined(separator: ", ")))")
    }

    static let message = "CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL)"
    static let sessionMessage = "CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, time_created integer NOT NULL, data text NOT NULL)"
    static let sessionV2 = "CREATE TABLE session_v2 (id text PRIMARY KEY, fork_session_id text, time_created integer NOT NULL)"
    static let session = "CREATE TABLE session (id text PRIMARY KEY, parent_id text, title text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL)"
}

/// (prompts, sessions, tokens) of the rows `provider` bills.
fileprivate func ocTally(_ provider: String, prefixes: [String]? = nil) -> (prompts: Int, sessions: Int, tokens: Int, complete: Bool, rows: [UsageRow]) {
    let (rows, complete) = OpenCode.scan(providers: prefixes ?? [provider + "\""]) { p, _, _ in p == provider }
    return (rows.map(\.prompts).reduce(0, +), Set(rows.compactMap(\.session)).count, rows.map(\.totalTokens).reduce(0, +), complete, rows)
}

final class OpenCodeReaderTests: XCTestCase {
    var home: URL!
    var saved: [String: String?] = [:]
    let nowMs = Int(Date().timeIntervalSince1970 * 1000) - 1000

    override func setUp() {
        super.setUp()
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("oc-reader-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        for key in ocEnv { saved[key] = ProcessInfo.processInfo.environment[key] }
        for key in ocEnv { unsetenv(key) }
        setenv("HOME", home.path, 1)
        for (key, dir) in [("AGENTBAR_STATE_DIR", "state"), ("AGENTBAR_CACHE_DIR", "cache"), ("AGENTBAR_CONFIG_DIR", "config")] {
            setenv(key, home.appendingPathComponent(dir).path, 1)
        }
    }

    override func tearDown() {
        for (key, value) in saved {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        try? FileManager.default.removeItem(at: home)
        super.tearDown()
    }

    var defaultDB: URL { home.appendingPathComponent(".local/share/opencode/opencode.db") }

    // MARK: the partition fixture

    /// Upstream's main fixture for opencode: rows only in `message`, only in
    /// `session_message`, migrated into both under one id (counted once),
    /// compactions (counted like replies), thinking tokens (counted as output),
    /// a V2 fork whose copies count nowhere while its own reply does, the same
    /// for the original store's fork, and a row dated at zero.
    func testPartitionFixtureCountsEachRowOnce() {
        let forkMs = nowMs - 60_000
        let sources = ["opencode-message", "opencode-session_message", "opencode-migrated", "opencode-compaction",
                       "opencode-reasoning", "opencode-fork-copy", "opencode-fork-reply", "opencode-zero-stamp",
                       "opencode-message-fork-copy", "opencode-message-fork-reply"]
        let uncounted: Set<String> = ["opencode-fork-copy", "opencode-zero-stamp", "opencode-message-fork-copy"]
        let db = FixtureDB(defaultDB)
        db.exec(FixtureDB.message)
        db.exec(FixtureDB.sessionMessage)
        db.exec(FixtureDB.sessionV2)
        db.insert("session_v2", ["ses_fork", "ses_opencode-session_message", forkMs])
        db.exec(FixtureDB.session)
        db.insert("session", ["ses_message_fork", nil, "Mock reply (fork #1)", forkMs, forkMs])
        var want: [String: [String: Int]] = [:]
        var cell = 0
        for (p, provider) in ["zai", "acme-unclaimed", "zai-lookalike"].enumerated() {
            for (s, source) in sources.enumerated() {
                let tag = "zq\(cell)"
                cell += 1
                let tokens = 100 * (p + 1) + s + 10
                let model = "glm-pt-\(tag)"
                var counts: JSONObject = ["input": tokens, "output": 0, "reasoning": 0, "cache": ["read": 0, "write": 0]]
                if source == "opencode-reasoning" { counts = ["input": tokens - 7, "output": 0, "reasoning": 7, "cache": ["read": 0, "write": 0]] }
                let created = source == "opencode-zero-stamp" ? 0 : nowMs
                let v1: JSONObject = ["role": "assistant", "providerID": provider, "modelID": model, "tokens": counts, "time": ["created": created]]
                let v2: JSONObject = ["model": ["providerID": provider, "id": model], "tokens": counts, "time": ["created": nowMs]]
                let id = "msg_\(tag)"
                if ["opencode-message", "opencode-migrated", "opencode-reasoning", "opencode-zero-stamp"].contains(source) {
                    db.insert("message", [id, "ses_\(source)", nowMs, nowMs, v1])
                }
                if ["opencode-session_message", "opencode-migrated"].contains(source) {
                    db.insert("session_message", [id, "ses_\(source)", "assistant", nowMs, v2])
                }
                if source == "opencode-compaction" { db.insert("session_message", [id, "ses_\(source)", "compaction", nowMs, v2]) }
                if source == "opencode-fork-copy" { db.insert("session_message", [id, "ses_fork", "assistant", forkMs - 5_000, v2]) }
                if source == "opencode-fork-reply" { db.insert("session_message", [id, "ses_fork", "assistant", nowMs, v2]) }
                if source == "opencode-message-fork-copy" {
                    // As opencode 1.19.3's `run --fork` writes one into the original store:
                    // a plain new session, the copy under a new id, its time the source's.
                    db.insert("message", [id, "ses_message_fork", nowMs, nowMs, v1.merging(["time": ["created": forkMs - 5_000]]) { $1 }])
                }
                if source == "opencode-message-fork-reply" { db.insert("message", [id, "ses_message_fork", nowMs, nowMs, v1]) }
                if !uncounted.contains(source) { want[provider, default: [:]][model] = tokens }
            }
        }
        for provider in ["zai", "acme-unclaimed", "zai-lookalike"] {
            let result = ocTally(provider)
            XCTAssertTrue(result.complete)
            var byModel: [String: Int] = [:]
            for row in result.rows {
                XCTAssertEqual(row.provider, provider)
                byModel[row.model, default: 0] += row.totalTokens
            }
            XCTAssertEqual(byModel, want[provider], provider)
            // No typed prompts anywhere: one per reply, none for a compaction.
            XCTAssertEqual(result.prompts, want[provider]!.count - 1, provider)
            XCTAssertTrue(result.rows.allSatisfy { $0.session!.hasPrefix("opencode:ses_") })
        }
    }

    // MARK: prompts no reply answered

    var messageRows: [(String, String, Int, JSONObject)] = []

    func ocUser(_ session: String, _ n: Int, _ provider: String, _ model: String) {
        messageRows.append(("msg_\(session)_u\(n)", session, nowMs + n,
                            ["role": "user", "time": ["created": nowMs + n], "agent": "build", "model": ["providerID": provider, "modelID": model], "summary": ["diffs": []]]))
    }

    func ocStep(_ session: String, _ n: Int, _ provider: String, _ model: String, _ tokens: JSONObject, step: String = "", parent: String? = nil, at: Int? = nil) {
        let created = at ?? nowMs + n + 1
        var data: JSONObject = ["parentID": parent ?? "msg_\(session)_u\(n)", "role": "assistant", "mode": "build", "agent": "build", "path": ["cwd": "/home/me", "root": "/"],
                                "cost": 0, "tokens": tokens, "modelID": model, "providerID": provider, "time": ["created": created, "completed": created + 1]]
        if (tokens["input"] as? Int ?? 0) > 0 {
            data["finish"] = "stop"
        } else {
            data["error"] = ["name": "APIError", "data": ["message": "refused", "statusCode": 400, "isRetryable": false]]
        }
        messageRows.append(("msg_\(session)_a\(n)\(step)", session, created, data))
    }

    fileprivate func flush(_ db: FixtureDB) {
        for (id, session, at, data) in messageRows { db.insert("message", [id, session, at, at, data]) }
        messageRows = []
    }

    let failed: JSONObject = ["input": 0, "output": 0, "reasoning": 0, "cache": ["read": 0, "write": 0]]
    let answered: JSONObject = ["total": 123827, "input": 121301, "output": 47, "reasoning": 1206, "cache": ["write": 0, "read": 1273]]

    /// upstream "prompts no reply answered", opencode's share: a failed
    /// prompt counts once on the model its user row names, the answered one
    /// on its step; a session holding only a failed prompt still counts.
    func testUnansweredPromptsCountOnTheirUserRowsModel() {
        let db = FixtureDB(defaultDB)
        db.exec(FixtureDB.message)
        db.exec(FixtureDB.session)
        ocUser("ses_failoc", 1, "synthetic", "oc-failoc")
        ocStep("ses_failoc", 1, "synthetic", "oc-failoc", failed)
        ocUser("ses_failoc", 3, "synthetic", "oc-failoc")
        ocStep("ses_failoc", 3, "synthetic", "oc-failoc", answered)
        ocUser("ses_failzai", 1, "zai", "oc-failzai")
        ocStep("ses_failzai", 1, "zai", "oc-failzai", failed)
        // A prompt no step names was refused before sending: nowhere.
        ocUser("ses_refused", 1, "zai", "oc-refused")
        for session in ["ses_failoc", "ses_failzai", "ses_refused"] { db.insert("session", [session, nil, "FAILME", nowMs - 1000, nowMs - 1000]) }
        flush(db)

        let synthetic = ocTally("synthetic")
        XCTAssertEqual([synthetic.prompts, synthetic.sessions], [2, 1])
        XCTAssertEqual(synthetic.tokens, 121301 + 47 + 1206 + 1273)
        let zai = ocTally("zai")
        XCTAssertEqual([zai.prompts, zai.sessions, zai.tokens], [1, 1, 0])
        XCTAssertTrue(synthetic.complete && zai.complete)
    }

    /// upstream's oc-scale case, for correctness only: a tool loop answering a
    /// prompt on two providers books it once, under whichever took the first
    /// step, among many other sessions.
    func testFirstStepAcrossProvidersBooksThePrompt() {
        let db = FixtureDB(defaultDB)
        db.exec(FixtureDB.session)
        db.exec(FixtureDB.message)
        db.exec("CREATE INDEX message_session_time_created_id_idx ON message (session_id, time_created, id)")
        let tokens: JSONObject = ["total": 1320, "input": 1200, "output": 20, "reasoning": 0, "cache": ["write": 0, "read": 100]]
        func prompt(_ session: String, _ n: Int, _ providers: [String]) {
            let at = nowMs - 60_000 + n * 100
            messageRows.append(("msg_\(session)_u\(n)", session, at, ["role": "user", "time": ["created": at], "agent": "build",
                                                                       "model": ["providerID": providers[0], "modelID": "m"], "summary": ["diffs": []]]))
            for (step, provider) in providers.enumerated() {
                ocStep(session, n, provider, "m", tokens, step: "_\(step + 1)", at: at + step + 1)
            }
        }
        var sessions = (0..<50).map { String(format: "ses_other%04d", $0) }
        for session in sessions { for n in 0..<3 { prompt(session, n, ["anthropic", "anthropic", "anthropic", "anthropic"]) } }
        sessions.append("ses_mine")
        prompt("ses_mine", 0, ["devin", "devin"])
        prompt("ses_mine", 1, ["anthropic", "devin"])
        for session in sessions { db.insert("session", [session, nil, "t", nowMs - 70_000, nowMs - 70_000]) }
        flush(db)

        let devin = ocTally("devin")
        XCTAssertTrue(devin.complete)
        XCTAssertEqual([devin.rows.count, devin.prompts], [3, 1])
        let anthropic = ocTally("anthropic")
        XCTAssertEqual([anthropic.rows.count, anthropic.prompts], [50 * 12 + 1, 50 * 3 + 1])
    }

    /// V2's `session_message`: a `user` row books the first reply after it, a
    /// failed one too (on the day it was typed), later steps book none, and a
    /// session without user rows keeps a prompt per reply.
    func testV2UserRowsBookTheNextReply() {
        let db = FixtureDB(defaultDB)
        db.exec("CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL, time_created integer NOT NULL, data text NOT NULL)")
        let reply: (Int) -> JSONObject = { tokens in
            ["model": ["providerID": "zai", "id": "glm"], "tokens": ["input": tokens, "output": 0, "cache": ["read": 0, "write": 0]], "time": ["created": self.nowMs]]
        }
        let user: JSONObject = ["time": ["created": nowMs - 10]]
        db.insert("session_message", ["u1", "ses_a", "user", 1, nowMs, user])
        db.insert("session_message", ["a1", "ses_a", "assistant", 2, nowMs, reply(0)])
        db.insert("session_message", ["u2", "ses_a", "user", 3, nowMs, user])
        db.insert("session_message", ["a2", "ses_a", "assistant", 4, nowMs, reply(10)])
        db.insert("session_message", ["a3", "ses_a", "assistant", 5, nowMs, reply(20)])
        db.insert("session_message", ["b1", "ses_b", "assistant", 1, nowMs, reply(30)])
        db.insert("session_message", ["b2", "ses_b", "assistant", 2, nowMs, reply(40)])
        let zai = ocTally("zai")
        XCTAssertEqual([zai.prompts, zai.tokens, zai.rows.count], [4, 100, 5])
        XCTAssertEqual(zai.rows.first { $0.totalTokens == 0 }?.prompts, 1)
    }

    /// A subagent's session (a parent_id) books no prompts; its tokens count.
    func testSubagentSessionsBookNoPrompts() {
        let db = FixtureDB(defaultDB)
        db.exec(FixtureDB.message)
        db.exec(FixtureDB.session)
        db.insert("session", ["ses_child", "ses_parent", "sub", nowMs - 1000, nowMs - 1000])
        ocUser("ses_child", 1, "zai", "glm")
        ocStep("ses_child", 1, "zai", "glm", answered)
        flush(db)
        let zai = ocTally("zai")
        XCTAssertEqual([zai.prompts, zai.rows.count], [0, 1])
    }

    // MARK: the database

    func testDatabaseLocation() throws {
        XCTAssertEqual(OpenCode.db.path, defaultDB.path)
        let legacy = home.appendingPathComponent(".local/share/opencode/opencode-v2.db")
        FixtureDB(legacy).exec("CREATE TABLE t (x)")
        XCTAssertEqual(OpenCode.db.path, legacy.path)
        FixtureDB(defaultDB).exec("CREATE TABLE t (x)")
        XCTAssertEqual(OpenCode.db.path, defaultDB.path)
        // A relative OPENCODE_DB lives beside the default one.
        setenv("OPENCODE_DB", "other.db", 1)
        XCTAssertEqual(OpenCode.db.path, home.appendingPathComponent(".local/share/opencode/other.db").path)
        setenv("OPENCODE_DB", "~/moved.db", 1)
        XCTAssertEqual(OpenCode.db.path, home.appendingPathComponent("moved.db").path)
        setenv("XDG_DATA_HOME", home.appendingPathComponent("data").path, 1)
        unsetenv("OPENCODE_DB")
        XCTAssertEqual(OpenCode.db.path, home.appendingPathComponent("data/opencode/opencode.db").path)
    }

    /// The database moved by OPENCODE_DB counts what it did in place.
    func testMovedDatabaseIsRead() {
        let moved = home.appendingPathComponent("elsewhere/oc.db")
        let db = FixtureDB(moved)
        db.exec(FixtureDB.message)
        ocUser("ses_k", 1, "kimchi", "zqk07")
        ocStep("ses_k", 1, "kimchi", "zqk07", ["total": 107, "input": 107, "output": 0, "reasoning": 0, "cache": ["read": 0, "write": 0]])
        flush(db)
        XCTAssertEqual(ocTally("kimchi", prefixes: ["kimchi"]).rows, [])
        setenv("OPENCODE_DB", moved.path, 1)
        let kimchi = ocTally("kimchi", prefixes: ["kimchi"])
        XCTAssertEqual([kimchi.prompts, kimchi.tokens], [1, 107])
    }

    func testMissingOrDamagedDatabase() throws {
        let missing = OpenCode.scan(providers: ["zai\""]) { _, _, _ in true }; XCTAssertEqual(missing.rows, []); XCTAssertTrue(missing.complete)
        try FileManager.default.createDirectory(at: defaultDB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a database at all, just text".utf8).write(to: defaultDB)
        let damaged = OpenCode.scan(providers: ["zai\""]) { _, _, _ in true }; XCTAssertEqual(damaged.rows, []); XCTAssertFalse(damaged.complete)
        XCTAssertNil(OpenCode.credentialKey("zai"))
    }

    func testCredentialKey() throws {
        let db = FixtureDB(defaultDB)
        db.exec("CREATE TABLE credential (id text PRIMARY KEY, integration_id text NOT NULL, active integer NOT NULL, time_updated integer NOT NULL, value text NOT NULL)")
        db.insert("credential", ["c1", "openrouter", 1, 1, ["type": "key", "key": " old "]])
        db.insert("credential", ["c2", "openrouter", 1, 2, ["type": "key", "key": " sk-new "]])
        db.insert("credential", ["c3", "openrouter", 0, 3, ["type": "key", "key": "inactive"]])
        db.insert("credential", ["c4", "zai", 1, 1, ["type": "oauth", "access": "x"]])
        XCTAssertEqual(OpenCode.credentialKey("openrouter"), "sk-new")
        XCTAssertNil(OpenCode.credentialKey("zai"))
        XCTAssertNil(OpenCode.credentialKey("fireworks-ai"))
        try JSONSerialization.data(withJSONObject: ["fireworks-ai": ["type": "api", "key": " fw "]]).write(to: OpenCode.authFile)
        XCTAssertEqual(OpenCode.authKey("fireworks-ai"), "fw")
        XCTAssertNil(OpenCode.authKey("zai"))
    }
}
