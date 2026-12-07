import XCTest
@testable import AgentBarCore

/// Codex rollouts read from fixtures in a temp HOME / CODEX_HOME, with the
/// shared cache in a temp AGENTBAR_CACHE_DIR.
final class CodexReaderTests: XCTestCase {
    var root: URL!
    var codexHome: URL { root.appendingPathComponent("home/.codex") }
    var sessions: URL { codexHome.appendingPathComponent("sessions/2026/12/01") }
    let stamp = ISOTime.string(Date())

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-codex-reader-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        setenv("HOME", root.appendingPathComponent("home").path, 1)
        setenv("CODEX_HOME", codexHome.path, 1)
        setenv("AGENTBAR_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("AGENTBAR_CACHE_DIR", root.appendingPathComponent("cache").path, 1)
        setenv("AGENTBAR_CONFIG_DIR", root.appendingPathComponent("config").path, 1)
        setenv("AGENTBAR_CODEX_SYSTEM_CONFIG", root.appendingPathComponent("etc-codex.toml").path, 1)
        unsetenv("AGENTBAR_REFRESH_AT")
        Codex.filesRead = 0
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        for key in ["CODEX_HOME", "AGENTBAR_CODEX_SYSTEM_CONFIG"] { unsetenv(key) }
    }

    func line(_ object: JSONObject) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self) + "\n"
    }

    @discardableResult
    func rollout(_ name: String, _ lines: [JSONObject]) -> URL {
        let url = sessions.appendingPathComponent(name)
        try! lines.map(line).joined().write(to: url, atomically: false, encoding: .utf8)
        return url
    }

    func append(_ url: URL, _ lines: [JSONObject]) {
        let handle = try! FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        handle.write(Data(lines.map(line).joined().utf8))
        handle.closeFile()
        // A new mtime, as a real append gives.
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: url.path)
    }

    func meta(_ provider: String, id: String = "thread-1", source: Any = "cli", extra: JSONObject = [:]) -> JSONObject {
        var payload: JSONObject = ["model_provider": provider, "id": id, "source": source]
        payload.merge(extra) { _, new in new }
        return ["timestamp": stamp, "type": "session_meta", "payload": payload]
    }
    func turn(_ model: String) -> JSONObject { ["timestamp": stamp, "type": "turn_context", "payload": ["model": model]] }
    func prompt() -> JSONObject { ["timestamp": stamp, "type": "event_msg", "payload": ["type": "user_message", "message": "go"]] }
    func tokenCount(_ input: Int, _ output: Int, cached: Int = 0, total: Int) -> JSONObject {
        ["timestamp": stamp, "type": "event_msg", "payload": ["type": "token_count", "info": [
            "last_token_usage": ["input_tokens": input, "output_tokens": output, "cached_input_tokens": cached],
            "total_token_usage": ["input_tokens": total],
        ]]]
    }

    func totals(_ records: [String: Codex.Record]) -> [String: [Int]] {
        var out: [String: [Int]] = [:]
        for r in records.values { for (_, models) in r.days { for (m, t) in models {
            out[m] = zip(out[m] ?? [0, 0, 0, 0, 0], t).map(+)
        } } }
        return out
    }

    // MARK: - Formats

    func testLegacyTokenCountCountsLastRequestOnce() {
        rollout("rollout-a.jsonl", [
            meta("openai"), turn("gpt-5-codex"), prompt(),
            tokenCount(1000, 50, cached: 400, total: 1000),
            // A quota update repeating the last request under the same running total.
            tokenCount(1000, 50, cached: 400, total: 1000),
            tokenCount(200, 10, total: 1200),
        ])
        let (records, complete) = Codex.rollouts(native: true)
        XCTAssertTrue(complete)
        // Cached tokens come out of input_tokens.
        XCTAssertEqual(totals(records), ["gpt-5-codex": [600 + 200, 60, 400, 0, 1]])
        XCTAssertEqual(records.values.first?.session, "thread-1")
    }

    func testBuiltInRolloutSkippedUnlessNative() {
        rollout("rollout-a.jsonl", [meta("openai"), turn("gpt-5"), prompt(), tokenCount(10, 1, total: 10)])
        let (records, _) = Codex.rollouts(native: false)
        XCTAssertTrue(records.values.first!.skipped)
        XCTAssertTrue(totals(records).isEmpty)
        // A skipped record is read again, from the start, once native asks.
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["gpt-5": [10, 1, 0, 0, 1]])
    }

    func testTokenUsageRecordsWithCompaction() {
        // Codex 0.163 with a remote compaction (upstream partition test): a
        // record per response, the token_count lines after the first record
        // repeat them, and a record under the same id and total is one response.
        let compaction = 84000, reply = 1000
        let first: JSONObject = ["input_tokens": compaction, "output_tokens": 0]
        let thread: JSONObject = ["input_tokens": compaction + reply, "output_tokens": 0]
        let record: JSONObject = ["timestamp": stamp, "type": "token_usage_record", "payload": [
            "turn_id": "turn-1", "response_id": "resp_2", "usage": ["input_tokens": reply, "output_tokens": 0], "thread_token_usage": thread]]
        rollout("rollout-r.jsonl", [
            meta("openai", source: "exec"), turn("gpt-record"),
            ["timestamp": stamp, "type": "token_usage_record", "payload": [
                "turn_id": "turn-1", "response_id": "resp_1", "usage": first, "thread_token_usage": first]],
            ["timestamp": stamp, "type": "compacted", "payload": ["message": ""]],
            ["timestamp": stamp, "type": "event_msg", "payload": ["type": "token_count", "info": [
                "last_token_usage": ["input_tokens": 0, "output_tokens": 0], "total_token_usage": [:]]]],
            ["timestamp": stamp, "type": "event_msg", "payload": ["type": "item_completed", "item": ["type": "UserMessage", "id": "u1", "content": []]]],
            record,
            tokenCount(reply, 0, total: reply),
            record,
        ])
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["gpt-record": [compaction + reply, 0, 0, 0, 1]])
    }

    func testThreadSettingsSwitchBooksNextRequestsToNewModel() {
        rollout("rollout-s.jsonl", [
            meta("openai"), turn("gpt-a"), prompt(), tokenCount(10, 1, total: 10),
            ["timestamp": stamp, "type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_settings": ["model": "gpt-b"]]],
            prompt(), tokenCount(20, 2, total: 30),
        ])
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["gpt-a": [10, 1, 0, 0, 1], "gpt-b": [20, 2, 0, 0, 1]])
    }

    func testSubagentCountsUnderParentWithoutPrompts() {
        rollout("rollout-sub.jsonl", [
            meta("openai", id: "child", source: ["subagent": ["review": true]], extra: ["session_id": "root-thread"]),
            turn("gpt-5"), prompt(), tokenCount(100, 5, total: 100),
        ])
        rollout("rollout-mem.jsonl", [
            meta("openai", id: "mem", source: ["internal": "memory"]), turn("gpt-5"), tokenCount(7, 1, total: 7),
        ])
        let records = Codex.rollouts(native: true).records
        let byName = Dictionary(uniqueKeysWithValues: records.map { (URL(fileURLWithPath: $0.key).lastPathComponent, $0.value) })
        XCTAssertEqual(byName["rollout-sub.jsonl"]?.session, "root-thread")
        XCTAssertNil(byName["rollout-mem.jsonl"]!.session)
        XCTAssertEqual(totals(records), ["gpt-5": [107, 6, 0, 0, 0]])
        XCTAssertEqual(Codex.rolloutSession(["id": "t"], typed: true, path: "/p"), "t")
        XCTAssertEqual(Codex.rolloutSession([:], typed: true, path: "/p"), "/p")
        XCTAssertEqual(Codex.rolloutSession(["id": "t", "session_id": "t", "parent_thread_id": "p"], typed: false, path: "/p"), "p")
    }

    func testPreMetaRolloutIsNative() {
        rollout("rollout-old.jsonl", [prompt(), tokenCount(5, 1, total: 5)])
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["codex": [5, 1, 0, 0, 1]])
    }

    // MARK: - Cache and resume

    func testUnchangedRolloutsReplayFromCache() {
        rollout("rollout-a.jsonl", [meta("openai"), turn("gpt-5"), prompt(), tokenCount(10, 1, total: 10)])
        _ = Codex.rollouts(native: true)
        XCTAssertEqual(Codex.filesRead, 1)
        let (records, complete) = Codex.rollouts(native: true)
        XCTAssertTrue(complete)
        XCTAssertEqual(Codex.filesRead, 1, "an unchanged rollout is replayed, not reread")
        XCTAssertEqual(totals(records), ["gpt-5": [10, 1, 0, 0, 1]])
        // A forced read with no refresh stamp reads every rollout again.
        _ = Codex.rollouts(reuse: false, native: true)
        XCTAssertEqual(Codex.filesRead, 2)
    }

    func testAppendResumesWhereTheLastReadStopped() {
        let url = rollout("rollout-a.jsonl", [
            meta("openai"), turn("gpt-a"), prompt(), tokenCount(10, 1, total: 10),
            // A prompt no request has answered yet: booked to gpt-a for now.
            prompt(),
        ])
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["gpt-a": [10, 1, 0, 0, 2]])
        let cached = obj(obj(readJSON(Codex.rolloutCache)["files"])[url.path])
        XCTAssertNotNil(cached["resume"], "a whole, timed rollout is resumable")

        // The pending prompt is answered after a switch: it moves to gpt-b.
        append(url, [turn("gpt-b"), tokenCount(20, 2, total: 30), tokenCount(20, 2, total: 30)])
        let previous = Codex.Record(json: cached)!
        let handle = try! FileHandle(forReadingFrom: url)
        let state = Codex.resumeState(handle, previous)
        try! handle.close()
        XCTAssertNotNil(state, "the grown file resumes from the cached offset")
        XCTAssertEqual(state?.1["\(Day.today)"]?["gpt-a"], [10, 1, 0, 0, 1], "the pending prompt is taken back out")
        let resumed = totals(Codex.rollouts(native: true).records)
        XCTAssertEqual(resumed, ["gpt-a": [10, 1, 0, 0, 1], "gpt-b": [20, 2, 0, 0, 1]])
        // The same answer as a read of the whole file with no cache.
        XCTAssertEqual(totals(Codex.rollouts(native: true, cached: false).records), resumed)

        // A rewritten head is no append: read whole.
        let text = try! String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "gpt-a", with: "gpt-z")
        try! (text + line(tokenCount(1, 1, total: 31))).write(to: url, atomically: false, encoding: .utf8)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: url.path)
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["gpt-z": [10, 1, 0, 0, 1], "gpt-b": [21, 3, 0, 0, 1]])
    }

    func testPartialLastLineIsReadAgainWhenWhole() {
        let url = sessions.appendingPathComponent("rollout-p.jsonl")
        let whole = [meta("openai"), turn("gpt-5"), prompt()].map(line).joined()
        let last = line(tokenCount(10, 1, total: 10))
        try! (whole + last.dropLast(10)).write(to: url, atomically: false, encoding: .utf8)
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["gpt-5": [0, 0, 0, 0, 1]])
        try! (whole + last).write(to: url, atomically: false, encoding: .utf8)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: url.path)
        XCTAssertEqual(totals(Codex.rollouts(native: true).records), ["gpt-5": [10, 1, 0, 0, 1]])
    }

    func testCompressedRolloutLeavesScanIncomplete() {
        try! Data([0x28, 0xB5, 0x2F, 0xFD]).write(to: sessions.appendingPathComponent("rollout-z.jsonl.zst"))
        let (records, complete) = Codex.rollouts(native: true)
        XCTAssertFalse(complete)
        XCTAssertEqual(records.count, 1)
        // With its plain twin present, only the plain one is read.
        rollout("rollout-z.jsonl", [meta("openai"), turn("gpt-5"), tokenCount(1, 1, total: 1)])
        XCTAssertTrue(Codex.rollouts(native: true).complete)
    }

    func testRolloutsPastTheWindowAreLeftOut() {
        let url = rollout("rollout-old.jsonl", [meta("openai"), turn("gpt-5"), tokenCount(1, 1, total: 1)])
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-31 * 86400)], ofItemAtPath: url.path)
        XCTAssertTrue(Codex.rollouts(native: true).records.isEmpty)
    }

    // MARK: - Config and routing

    func writeConfig(_ text: String, _ name: String = "config.toml") {
        try! text.write(to: codexHome.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func testRoutingByBaseURL() {
        writeConfig("""
        model = "gpt-5-codex"
        # comment
        [model_providers.zai-coding]
        name = "Z"
        base_url = "https://api.z.ai/api/coding/paas/v4"  # trailing comment

        [model_providers."LMStudio"]
        base_url = 'http://localhost:1234/v1'

        [model_providers]
        acme = { name = "Acme", base_url = "https://llm.acme.example/v1", env_key = "ACME" }
        """)
        let urls = Codex.providerURLs()
        XCTAssertEqual(urls["zai-coding"], "https://api.z.ai/api/coding/paas/v4")
        XCTAssertEqual(urls["lmstudio"], "http://localhost:1234/v1")
        XCTAssertEqual(urls["acme"], "https://llm.acme.example/v1")

        rollout("r-openai.jsonl", [meta("openai"), turn("gpt-5-codex"), prompt(), tokenCount(1, 0, total: 1)])
        rollout("r-zai.jsonl", [meta("zai-coding", id: "z"), turn("glm-4.6"), prompt(), tokenCount(2, 0, total: 2)])
        rollout("r-lm.jsonl", [meta("lmstudio", id: "l"), turn("qwen3"), prompt(), tokenCount(3, 0, total: 3)])
        rollout("r-acme.jsonl", [meta("acme", id: "a"), turn("acme-1"), prompt(), tokenCount(4, 0, total: 4)])
        rollout("r-cloud.jsonl", [meta("ollama-cloud", id: "c"), turn("qwen3-coder:480b"), prompt(), tokenCount(5, 0, total: 5)])
        rollout("r-oss.jsonl", [meta("ollama", id: "o"), turn("gpt-oss:120b-cloud"), prompt(), tokenCount(6, 0, total: 6)])

        func inputs(_ owner: String) -> [String: Int] {
            Dictionary(Codex.routed(owner: owner).rows.map { ($0.model, $0.inputTokens) }, uniquingKeysWith: +)
        }
        XCTAssertEqual(inputs("codex"), ["gpt-5-codex": 1])
        XCTAssertEqual(inputs("zai"), ["glm-4.6": 2])
        XCTAssertEqual(inputs("ollama"), ["qwen3-coder:480b": 5, "gpt-oss:120b-cloud": 6])
        XCTAssertEqual(inputs("local"), ["qwen3": 3])
        XCTAssertEqual(inputs("kimi"), [:])
        XCTAssertEqual(Codex.routeOwner(provider: "acme", model: "acme-1", urls: urls), nil)
        XCTAssertEqual(Codex.routed(owner: "codex").rows.first?.prompts, 1)

        // openai_base_url sends the built-in provider to Z.ai: its rollouts
        // are zai's now, earlier ones included.
        writeConfig("openai_base_url = \"https://api.z.ai/api/paas/v4\"\n")
        XCTAssertEqual(inputs("codex"), [:])
        XCTAssertEqual(inputs("zai")["gpt-5-codex"], 1)
        // The providers the config dropped are remembered.
        XCTAssertEqual(Codex.providerURLs()["lmstudio"], "http://localhost:1234/v1")
        XCTAssertNil(obj(obj(readJSON(Codex.providersPath)["homes"])[codexHome.path])["openai"], "openai_base_url is never remembered")
        let routes = arr(Codex.scanMatch()["codexRoutes"]).map { arr($0).map(str) }
        XCTAssertTrue(routes.contains(["openai", "zai"]))
        XCTAssertTrue(routes.contains(["lmstudio", "local"]))
    }

    func testProfilesKeyTheirModel() {
        writeConfig("model = \"gpt-5\"\n")
        writeConfig("model = \"glm-4.6\"\nopenai_base_url = \"https://api.z.ai/v4\"\n", "zai.config.toml")
        writeConfig("model = \"gpt-5\"\nopenai_base_url = \"https://api.z.ai/v4\"\n", "gpt.config.toml")
        let urls = Codex.configURLs()
        XCTAssertEqual(urls["openai@glm-4.6"], "https://api.z.ai/v4")
        XCTAssertNil(urls["openai@gpt-5"], "an OpenAI model is never a profile's")
        XCTAssertNil(urls["openai"])
        XCTAssertEqual(Codex.routeOwner(provider: "openai", model: "glm-4.6", urls: urls), "zai")
        XCTAssertEqual(Codex.routeOwner(provider: "openai", model: "gpt-5", urls: urls), "codex")
    }

    func testNativeRouteOwnerThroughProxies() {
        let local = ["openai": "http://192.168.1.5:8080/v1"]
        XCTAssertEqual(Codex.routeOwner(provider: "", model: "gpt-5", urls: local), "codex")
        XCTAssertEqual(Codex.routeOwner(provider: "", model: "llama3", urls: local), "local")
        XCTAssertEqual(Codex.routeOwner(provider: "", model: "glm:cloud", urls: local), "ollama")
        let other = ["openai": "https://gateway.example.com/v1"]
        XCTAssertEqual(Codex.routeOwner(provider: "openai", model: "o3", urls: other), "codex")
        XCTAssertNil(Codex.routeOwner(provider: "openai", model: "llama3", urls: other))
        XCTAssertTrue(Codex.openAIModel("openai/gpt-5.1-codex"))
        XCTAssertFalse(Codex.openAIModel("gpt-oss-120b"))
        XCTAssertTrue(Codex.openAIModel("o4-mini"))
        XCTAssertFalse(Codex.openAIModel("o"))
    }

    func testMiniTOML() {
        let parsed = MiniTOML.parse("""
        a = "x\\ty"
        b = 'lit\\n'
        c = \"\"\"
        multi
        line\"\"\"
        d = [1, 2,
          "three", # comment
        ]
        e.f = true
        [[arr]]
        k = 1
        [t."quoted key"]
        g = { h = 1979-05-27T07:32:00Z, i = -1.5 }
        """)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?["a"] as? String, "x\ty")
        XCTAssertEqual(parsed?["b"] as? String, "lit\\n")
        XCTAssertEqual(parsed?["c"] as? String, "multi\nline")
        XCTAssertEqual((parsed?["d"] as? [Any])?.count, 3)
        XCTAssertEqual(obj(parsed?["e"])["f"] as? Bool, true)
        XCTAssertEqual(obj(obj(obj(parsed?["t"])["quoted key"])["g"])["i"] as? Double, -1.5)
        XCTAssertNil(MiniTOML.parse("a = 1\na = 2\n"), "a duplicate key is no TOML")
        XCTAssertNil(MiniTOML.parse("a = \n"))
    }
}
