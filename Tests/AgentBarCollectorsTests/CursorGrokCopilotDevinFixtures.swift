import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

/// A temp HOME and AGENTBAR_* roots, no agent env leaking in from the real
/// shell, and every request answered by `routes` (path-and-query substring ->
/// handler). Shared by the cursor, grokbot, copilot, grok, and devin tests.
enum CGCDFixture {
    static let cleared = [
        "GROK_HOME", "CURSOR_AUTH_PATH", "CURSOR_AUTH_TOKEN", "CURSOR_API_KEY", "CURSOR_API_ENDPOINT",
        "COPILOT_HOME", "COPILOT_QUOTA_TOKEN", "GH_TOKEN", "GITHUB_TOKEN", "GH_CONFIG_DIR",
        "DEVIN_DATA_DIR", "DEVIN_CACHE_DIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
        "OPENCODE_DB", "PI_CODING_AGENT_DIR", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "AGENTBAR_REFRESH_AT",
    ]

    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)

    /// A fresh sandbox; returns the temp HOME.
    @discardableResult
    static func sandbox() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-cgcd-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("HOME", home.path, 1)
        setenv("AGENTBAR_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("AGENTBAR_CACHE_DIR", root.appendingPathComponent("cache").path, 1)
        setenv("AGENTBAR_CONFIG_DIR", root.appendingPathComponent("config").path, 1)
        for name in cleared { unsetenv(name) }
        // Nothing reaches the real Keychain, gh, or network.
        CursorAuth.keychain = { _ in nil }
        CopilotCollector.ghInstalled = { false }
        CopilotCollector.ghToken = { nil }
        HTTP.stub = { request throws(HttpError) in
            XCTFail("unexpected request to \(request.url?.absoluteString ?? "?")")
            throw HttpError(transport: true)
        }
        return home
    }

    static func route(_ routes: [(String, Handler)]) {
        HTTP.stub = { request throws(HttpError) in
            let url = request.url!.absoluteString
            // Keys are URL suffixes: ".../billing" doesn't catch
            // ".../billing?format=credits".
            guard let handler = routes.first(where: { url.hasSuffix($0.0) })?.1 else {
                throw HttpError(transport: true)
            }
            do { return try handler(request) } catch let error as HttpError { throw error } catch { throw HttpError() }
        }
    }

    static func json(_ value: Any, status: Int = 200) -> (Int, [String: String], Data) {
        (status, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: value))
    }

    static func write(_ url: URL, _ value: Any) {
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: value).write(to: url)
    }

    static func writeText(_ url: URL, _ text: String) {
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }

    /// Run SQL into a fresh database with the system sqlite3.
    static func sqlite(_ url: URL, _ sql: String) {
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let r = Shell.run("/usr/bin/sqlite3", [url.path], input: Data(sql.utf8))
        XCTAssertEqual(r?.status, 0, r?.err ?? "sqlite3 missing")
    }

    static func iso(in seconds: Double) -> String { ISOTime.string(Date().addingTimeInterval(seconds)) }

    /// An unsigned JWT with these claims (only ever read, never verified).
    static func jwt(_ claims: JSONObject) -> String {
        func b64(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return b64(Data(#"{"alg":"none"}"#.utf8)) + "." + b64(try! JSONSerialization.data(withJSONObject: claims)) + ".sig"
    }

    static func collect(_ collector: any Collector, force: Bool = true) -> JSONObject {
        let c = collector
        let data = blocking { encodeRecord(await c.collect(CollectOptions(force: force))) }
        return parseJSON(data) as! JSONObject
    }

    static func limits(_ record: JSONObject) -> [JSONObject] { record["limits"] as? [JSONObject] ?? [] }

    static func percent(_ record: JSONObject, _ i: Int = 0) -> Double { (limits(record)[i]["percent"] as! NSNumber).doubleValue }
}
