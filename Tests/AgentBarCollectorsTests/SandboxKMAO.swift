import Foundation
import SQLite3
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

/// A throwaway machine for the kimi, muse, agy and opencode tests: a temp
/// HOME and AgentBar dirs, a PATH of one empty bin dir, every variable these
/// collectors read unset, agy's Keychain service moved off the real one, and
/// HTTP answered by `routes` (recorded in `requests`).
final class SandboxKMAO: @unchecked Sendable {
    let root: URL
    var home: URL { root.appendingPathComponent("home") }
    var bin: URL { root.appendingPathComponent("bin") }
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    /// URL suffix → handler returning (status, body); first match wins. A
    /// status of `S.unreachable` answers as a connection that failed.
    var routes: [(String, @Sendable (URLRequest) -> (Int, Data))] = []
    static let unreachable = -1

    static let cleared = [
        "KIMI_API_KEY", "KIMI_CODE_HOME", "KIMI_SHARE_DIR", "KIMI_USAGE_URL", "KIMI_CODE_BASE_URL", "KIMI_CODE_OAUTH_HOST", "KIMI_OAUTH_HOST",
        "MUSE_DATA_DIR", "MUSE_AUTH_PATH", "MUSE_KEY_ENDPOINT", "AGY_DIR", "CLOUD_CODE_URL", "PI_CODING_AGENT_DIR",
        "PI_CODING_AGENT_SESSION_DIR", "OPENCLAW_STATE_DIR", "OPENCODE_DB", "OPENCODE_API_KEY", "OPENCODE_GO_API_KEY",
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME",
        "ANTHROPIC_BASE_URL", "AGENTBAR_REFRESH_AT",
    ]

    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-kmao-\(UUID().uuidString)")
        for dir in ["home", "bin", "state", "cache", "config"] {
            try! FileManager.default.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        for key in Self.cleared { unsetenv(key) }
        setenv("HOME", home.path, 1)
        setenv("AGENTBAR_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("AGENTBAR_CACHE_DIR", root.appendingPathComponent("cache").path, 1)
        setenv("AGENTBAR_CONFIG_DIR", root.appendingPathComponent("config").path, 1)
        setenv("AGENTBAR_AGY_KEYCHAIN_SERVICE", "agentbar-test-no-such-item-\(UUID().uuidString)", 1)
        setenv("PATH", bin.path + ":/usr/bin:/bin", 1)
        HTTP.stub = { [self] request throws(HttpError) in
            lock.lock(); _requests.append(request); lock.unlock()
            let url = request.url!.absoluteString
            for (suffix, handler) in routes where url.hasSuffix(suffix) {
                let (status, data) = handler(request)
                if status == Self.unreachable { throw HttpError(transport: true) }
                return (status, ["Content-Type": "application/json"], data)
            }
            return (599, [:], Data("no route".utf8))
        }
    }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    func resetRequests() { lock.lock(); _requests = []; lock.unlock() }

    func route(_ suffix: String, _ status: Int = 200, _ body: Any) {
        let data = Self.json(body)
        routes.append((suffix, { _ in (status, data) }))
    }

    static func json(_ body: Any) -> Data { try! JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed]) }

    func finish() {
        HTTP.stub = nil
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ path: String, _ text: String, mode: Int16 = 0o644) {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
        chmod(url.path, mode_t(mode))
    }

    func writeJSON(_ path: String, _ value: Any) {
        write(path, String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }

    /// An executable script in the sandbox's bin dir.
    func script(_ name: String, _ body: String) {
        write(bin.appendingPathComponent(name).path, "#!/bin/bash\n" + body + "\n", mode: 0o755)
    }

    func collect(_ collector: any Collector, force: Bool = true) -> JSONObject {
        let options = CollectOptions(force: force)
        return decode(blocking { encodeRecord(await collector.collect(options)) })
    }

    private func decode(_ data: Data) -> JSONObject { (try? JSONSerialization.jsonObject(with: data)) as? JSONObject ?? [:] }

    /// Create an SQLite database at `path` (under HOME when relative) and run
    /// `statements`, each with its text parameters.
    func sqlite(_ path: String, _ statements: [(String, [String])]) {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (sql, params) in statements {
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK, sql)
            for (i, p) in params.enumerated() { sqlite3_bind_text(statement, Int32(i + 1), p, -1, transient) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE, sql)
            sqlite3_finalize(statement)
        }
    }

    /// An unsigned JWT carrying `claims`.
    static func jwt(_ claims: JSONObject) -> String {
        func b64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return b64(Data(#"{"alg":"none"}"#.utf8)) + "." + b64(try! JSONSerialization.data(withJSONObject: claims)) + ".sig"
    }

    /// ISO time `seconds` from now, as services send it.
    static func isoIn(_ seconds: Double) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date().addingTimeInterval(seconds))
    }

    /// Whether two ISO times name the same second.
    static func sameInstant(_ a: Any?, _ b: String) -> Bool {
        guard let x = ISOTime.parse(str(a), assumeUTC: true), let y = ISOTime.parse(b, assumeUTC: true) else { return str(a) == b }
        return abs(x.timeIntervalSince(y)) < 1
    }

    static func limits(_ record: JSONObject) -> [JSONObject] { arr(record["limits"]).compactMap { $0 as? JSONObject } }

    static func round3(_ value: Any?) -> Double { (finite(value) * 1000).rounded() / 1000 }
}
