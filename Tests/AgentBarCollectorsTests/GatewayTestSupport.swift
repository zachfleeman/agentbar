import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

/// A throwaway home for one test: HOME and AgentBar's own roots moved into a
/// temp dir, every variable these collectors read cleared, and HTTP answered
/// by `GatewayStub` (an unrouted request fails as unreachable, never the
/// network).
final class GatewaySandbox {
    let root: URL
    let stub = GatewayStub()

    static let clearedEnv = [
        "ZAI_API_KEY", "ZHIPU_API_KEY", "ZHIPUAI_API_KEY", "OLLAMA_API_KEY", "MINIMAX_API_KEY", "MINIMAX_BASE_URL",
        "MINIMAX_REGION", "MMX_CONFIG_DIR", "MINIMAX_DATA_DIR", "MAVIS_DATA_DIR", "SYNTHETIC_API_KEY",
        "SYNTHETIC_API_BASE_URL", "OPENROUTER_API_KEY", "OPENROUTER_MANAGEMENT_KEY", "PI_CODING_AGENT_DIR",
        "KIMCHI_CODING_AGENT_DIR", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "OPENCODE_DB", "ANTHROPIC_BASE_URL",
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME", "AGENTBAR_REFRESH_AT",
    ]

    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-gw-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
        for name in Self.clearedEnv { unsetenv(name) }
        setenv("HOME", root.appendingPathComponent("home").path, 1)
        setenv("AGENTBAR_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("AGENTBAR_CACHE_DIR", root.appendingPathComponent("cache").path, 1)
        setenv("AGENTBAR_CONFIG_DIR", root.appendingPathComponent("config").path, 1)
        stub.install()
    }

    func tearDown() {
        HTTP.stub = nil
        for name in Self.clearedEnv { unsetenv(name) }
        try? FileManager.default.removeItem(at: root)
    }

    var home: URL { root.appendingPathComponent("home") }

    /// Write JSON under HOME (or an absolute path).
    func writeJSON(_ path: String, _ value: Any) {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: value).write(to: url)
    }

    func writeText(_ path: String, _ text: String) {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// AgentBar's per-agent config file.
    func writeAgentConfig(_ id: String, _ value: Any) {
        writeJSON(Paths.agentConfigDir.appendingPathComponent("\(id).json").path, value)
    }

    func collect(_ collector: any Collector, force: Bool = true, limitsOnly: Bool = false) async -> JSONObject {
        let record = await collector.collect(CollectOptions(force: force, limitsOnly: limitsOnly))
        // Every record must encode as the contract's one line of JSON.
        let line = encodeRecord(record)
        return parseJSON(line) as! JSONObject
    }

    /// MiniMax Code session lines: a typed prompt and a reply, stamped now.
    func mcodeSession(_ name: String, _ lines: [Any]) {
        let text = lines.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]), as: UTF8.self) }
            .joined(separator: "\n")
        writeText(".minimax/v2/sessions/\(name)/messages.jsonl", text + "\n")
    }

    func mcodeConfig(_ yaml: String) { writeText(".minimax/config.yaml", yaml) }

    static var nowISO: String { ISOTime.string(Date()) }
}

/// Canned HTTP answers by "host/path"; records every request it saw.
final class GatewayStub: @unchecked Sendable {
    typealias Answer = (status: Int, body: Any)
    private let lock = NSLock()
    private var routes: [String: @Sendable (URLRequest) -> Answer] = [:]
    private var transportDown: Set<String> = []
    private(set) var seen: [URLRequest] = []

    func install() {
        HTTP.stub = { [self] request throws(HttpError) in
            let url = request.url!
            let key = (url.host ?? "") + url.path
            lock.lock()
            seen.append(request)
            let handler = routes[key]
            let down = transportDown.contains(key)
            lock.unlock()
            if down { throw HttpError(transport: true) }
            guard let handler else { throw HttpError(transport: true) }
            let answer = handler(request)
            let data: Data = answer.body as? Data
                ?? (try? JSONSerialization.data(withJSONObject: answer.body, options: [.fragmentsAllowed])) ?? Data()
            return (answer.status, ["Content-Type": "application/json"], data)
        }
    }

    func route(_ key: String, _ handler: @escaping @Sendable (URLRequest) -> Answer) {
        lock.lock(); routes[key] = handler; transportDown.remove(key); lock.unlock()
    }

    func answer(_ key: String, _ status: Int = 200, _ body: Any) {
        nonisolated(unsafe) let b = body
        route(key) { _ in (status, b) }
    }

    func down(_ key: String) { lock.lock(); transportDown.insert(key); lock.unlock() }

    func requests(_ key: String) -> [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return seen.filter { ($0.url!.host ?? "") + $0.url!.path == key }
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return seen.count }

    func reset() { lock.lock(); seen = []; lock.unlock() }

    /// The Authorization header a request carried (compared, never printed).
    static func auth(_ request: URLRequest) -> String { request.value(forHTTPHeaderField: "Authorization") ?? "" }
}

func limitLabels(_ record: JSONObject) -> [String] { arr(record["limits"]).map { str(obj($0)["label"]) } }
func limitPercents(_ record: JSONObject) -> [Double] { arr(record["limits"]).map { finite(obj($0)["percent"]) } }
