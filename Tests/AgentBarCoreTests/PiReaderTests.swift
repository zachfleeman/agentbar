import XCTest
@testable import AgentBarCore

// Pi.scan against fixture sessions shaped as pi 1.4.0 and omp 18.12.6 write
// them. The cases are upstream's test/agent-usage-partition-test.sh fixtures
// for pi and omp, checked per reader with each collector's pattern and filter
// instead of through whole collectors.

fileprivate let piEnv = ["HOME", "AGENTBAR_STATE_DIR", "AGENTBAR_CACHE_DIR", "AGENTBAR_CONFIG_DIR", "PI_CODING_AGENT_DIR",
                         "PI_CODING_AGENT_SESSION_DIR", "OPENCODE_DB", "XDG_DATA_HOME", "KIMCHI_CODING_AGENT_DIR"]

fileprivate func piStamp(_ offset: TimeInterval = 0) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: Date().addingTimeInterval(offset - 1))
}

fileprivate func piMillis(_ offset: TimeInterval = 0) -> Int { Int((Date().timeIntervalSince1970 + offset - 1) * 1000) }

fileprivate func writeSession(_ url: URL, _ lines: [JSONObject]) {
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let text = lines.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) + "\n" }.joined()
    try! Data(text.utf8).write(to: url)
}

fileprivate func providerPattern(_ provider: String) -> String { #""provider"\s*:\s*""# + provider + "\"" }

/// (prompts, sessions, tokens) of the rows `provider` bills.
fileprivate func tally(_ provider: String, pattern: String? = nil, roots: [URL]? = nil) -> (prompts: Int, sessions: Int, tokens: Int, complete: Bool, rows: [UsageRow]) {
    let (rows, complete) = Pi.scan(pattern: pattern ?? providerPattern(provider), roots: roots) { p, _, _ in p == provider }
    return (rows.map(\.prompts).reduce(0, +), Set(rows.compactMap(\.session)).count, rows.map(\.totalTokens).reduce(0, +), complete, rows)
}

final class PiReaderTests: XCTestCase {
    var home: URL!
    var saved: [String: String?] = [:]

    override func setUp() {
        super.setUp()
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pi-reader-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        for key in piEnv { saved[key] = ProcessInfo.processInfo.environment[key] }
        for key in piEnv { unsetenv(key) }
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

    var pi: URL { home.appendingPathComponent(".pi/agent/sessions/--home-me--") }
    var omp: URL { home.appendingPathComponent(".omp/agent/sessions/-") }
    var real: String { Pi.realPath(home.path) }

    // MARK: roots

    func testSessionRootsReadEveryTreeOnceByRealpath() throws {
        let fm = FileManager.default
        for dir in [".pi/agent/sessions", ".omp/agent/sessions", ".pi/profiles/work/agent", ".omp/profiles/b/agent", ".omp/profiles/a/agent",
                    "moved/sessions", "elsewhere", "configured", ".pi/agent/sessions/nest-profile/agent/sessions"] {
            try fm.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        // A profile symlinked inside the default root is read with it, once.
        try fm.createSymbolicLink(atPath: home.appendingPathComponent(".pi/profiles/nest").path, withDestinationPath: "../agent/sessions/nest-profile")
        // An override aliasing another root through a symlink is one root.
        try fm.createSymbolicLink(atPath: home.appendingPathComponent("alias").path, withDestinationPath: "elsewhere")
        try JSONSerialization.data(withJSONObject: ["sessionDir": "~/configured"]).write(to: home.appendingPathComponent(".pi/profiles/work/agent/settings.json"))
        // A relative sessionDir resolves against a cwd that can't be known: unread.
        try JSONSerialization.data(withJSONObject: ["sessionDir": "relative/sessions"]).write(to: home.appendingPathComponent(".omp/agent/settings.json"))
        setenv("PI_CODING_AGENT_DIR", "~/moved", 1)
        setenv("PI_CODING_AGENT_SESSION_DIR", home.appendingPathComponent("alias").path, 1)

        let roots = Pi.sessionRoots().map(\.path)
        XCTAssertEqual(roots, [
            "\(real)/.pi/agent/sessions",
            "\(real)/.pi/profiles/work/agent/sessions",
            "\(real)/.omp/agent/sessions",
            "\(real)/.omp/profiles/a/agent/sessions",
            "\(real)/.omp/profiles/b/agent/sessions",
            "\(real)/moved/sessions",
            "\(real)/configured",
            "\(real)/elsewhere",
        ])
        XCTAssertEqual(Pi.canonicalRoots(["/a/sessions", "/a/sessions2", "/a/sessions/x"]), ["/a/sessions", "/a/sessions2"])
    }

    // MARK: the partition fixture

    /// Upstream's main fixture for pi and omp: every store root, a fork, a
    /// profile nested in the default root, totalTokens-only usage, a zero
    /// stamp, and a compaction billing the reply before it. Two providers share
    /// each file, and each reply counts once, under its own provider alone.
    func testPartitionFixtureCountsEachReplyOnce() throws {
        setenv("PI_CODING_AGENT_DIR", home.appendingPathComponent("pi-moved").path, 1)
        let sources: [(String, String)] = [
            ("pi", ".pi/agent/sessions/project"),
            ("omp", ".omp/agent/sessions/project"),
            ("pi-profile", ".pi/profiles/work/agent/sessions/project"),
            ("omp-profile", ".omp/profiles/work/agent/sessions/project"),
            ("pi-moved", "pi-moved/sessions/project"),
            ("pi-nested", ".pi/agent/sessions/nest-profile/agent/sessions/project"),
            ("omp-total", ".omp/agent/sessions/total"),
            ("omp-zero-stamp", ".omp/agent/sessions/zero"),
            ("pi-compaction", ".pi/agent/sessions/compacted"),
        ]
        let providers = [("zai", "glm-pt"), ("acme-unclaimed", "acme-pt"), ("zai-lookalike", "glm-pt")]
        let stamp = piStamp()
        var lines: [String: [JSONObject]] = [:]
        // tag -> (provider, tokens, counted)
        var cells: [String: (String, Int, Bool)] = [:]
        for (p, (provider, stem)) in providers.enumerated() {
            for (s, (source, _)) in sources.enumerated() {
                let tag = "zq\(cells.count)"
                let tokens = 100 * (p + 1) + s + 1
                var usage: JSONObject = ["input": tokens, "output": 0, "cacheRead": 0, "cacheWrite": 0]
                if source == "omp-total" { usage = ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": tokens] }
                let message: JSONObject = ["role": "assistant", "provider": provider, "model": "\(stem)-\(tag)", "usage": usage]
                var line: JSONObject = ["type": "message", "id": "\(source)-\(tag)", "timestamp": source == "omp-zero-stamp" ? 0 : stamp, "message": message]
                if source == "pi-nested" { line.removeValue(forKey: "id") }
                if source == "pi-compaction" {
                    // A compaction names no provider: it ran on the model of the reply
                    // before it, here one that spent nothing itself.
                    var empty = message
                    empty["usage"] = ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0]
                    lines[source, default: []].append(line.merging(["id": "\(source)-\(tag)-reply", "message": empty]) { $1 })
                    line = ["type": "compaction", "id": "\(source)-\(tag)", "timestamp": stamp, "summary": "s", "firstKeptEntryId": "x",
                            "tokensBefore": tokens, "usage": usage]
                }
                lines[source, default: []].append(line)
                cells[tag] = (provider, tokens, source != "omp-zero-stamp")
            }
        }
        for (source, dir) in sources {
            writeSession(home.appendingPathComponent(dir).appendingPathComponent("session.jsonl"), lines[source]!)
        }
        // A fork of the default pi session, in another project: its parent's lines
        // again, under the same ids and timestamps.
        writeSession(home.appendingPathComponent(".pi/agent/sessions/forked/session.jsonl"), lines["pi"]!)
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent(".pi/profiles/nest").path,
                                                   withDestinationPath: "../agent/sessions/nest-profile")

        for provider in ["zai", "acme-unclaimed", "zai-lookalike"] {
            let result = tally(provider)
            XCTAssertTrue(result.complete)
            var byModel: [String: Int] = [:]
            for row in result.rows {
                XCTAssertEqual(row.provider, provider)
                byModel[row.model, default: 0] += row.totalTokens
            }
            let want = Dictionary(uniqueKeysWithValues: cells.filter { $0.value.0 == provider && $0.value.2 }.map { tag, cell in
                (providers.first { $0.0 == provider }!.1 + "-" + tag, cell.1)
            })
            XCTAssertEqual(byModel, want, provider)
            // Files with no user messages keep a prompt per reply; a compaction answers none.
            XCTAssertEqual(result.prompts, want.count - 1, provider)
        }
        // The fork's copy of a reply counts toward one session.
        XCTAssertEqual(tally("zai").rows.filter { $0.model.hasSuffix("-zq0") }.count, 1)
    }

    // MARK: prompts no reply answered

    func spent(_ n: Int) -> JSONObject {
        ["input": 121101 + n, "output": 1251, "cacheRead": 1271, "cacheWrite": 0, "reasoning": 1204, "totalTokens": 123623 + n,
         "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0]]
    }

    let zero: JSONObject = ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 0,
                            "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0]]

    func user(_ n: Int, at: Any? = nil, omp: Bool = false) -> JSONObject {
        var message: JSONObject = ["role": "user", "content": [["type": "text", "text": "hi"]], "timestamp": at ?? piMillis()]
        if omp { message["attribution"] = "user" }
        return ["type": "message", "id": "u\(n)", "timestamp": at ?? piStamp(), "message": message]
    }

    func reply(_ n: Int, _ provider: String, _ model: String, _ usage: JSONObject, extra: JSONObject = [:]) -> JSONObject {
        let failed = (usage["totalTokens"] as? Int) == 0
        var message: JSONObject = ["role": "assistant", "content": [["type": "text", "text": "hi"]], "api": "openai-completions",
                                   "provider": provider, "model": model, "usage": usage, "stopReason": failed ? "error" : "stop", "timestamp": piMillis()]
        if failed { message["errorMessage"] = "400: refused" }
        message.merge(extra) { $1 }
        return ["type": "message", "id": "a\(n)", "parentId": "u\(n)", "timestamp": piStamp(), "message": message]
    }

    func header(_ id: String, parent: URL? = nil) -> JSONObject {
        var line: JSONObject = ["type": "session", "version": 3, "id": id, "timestamp": piStamp(), "cwd": "/home/me"]
        if let parent { line["parentSession"] = parent.path }
        return line
    }

    func piSwitch(_ id: String, _ provider: String, _ model: String) -> JSONObject {
        ["type": "model_change", "id": id, "timestamp": piStamp(), "provider": provider, "modelId": model]
    }

    func ompSwitch(_ id: String, _ provider: String, _ model: String) -> JSONObject {
        ["type": "model_change", "id": id, "timestamp": piStamp(), "runtime": ["version": "18.12.6"], "model": "\(provider)/\(model)"]
    }

    /// upstream "prompts no reply answered", pi and omp's share: a failed
    /// prompt books the model it failed on; one typed at an untrusted time
    /// counts nowhere; omp's prompt with no reply at all books on the model
    /// switch, found though no line names its provider.
    func testUnansweredPromptsCountOnceUnderTheirModel() {
        writeSession(pi.appendingPathComponent("failed-then-answered.jsonl"), [
            header("s1"), piSwitch("m1", "synthetic", "e2e-failpi"),
            user(11), reply(11, "synthetic", "e2e-failpi", zero), user(12), reply(12, "synthetic", "e2e-failpi", spent(1)),
        ])
        writeSession(pi.appendingPathComponent("failed-then-switched.jsonl"), [
            header("s2"), piSwitch("m2", "zai", "e2e-failzai"),
            user(21), reply(21, "zai", "e2e-failzai", zero),
            piSwitch("m2b", "deepseek", "e2e-failswitch"), user(22), reply(22, "deepseek", "e2e-failswitch", spent(2)),
        ])
        writeSession(pi.appendingPathComponent("untimed.jsonl"), [
            header("s3"), piSwitch("m3", "zai", "e2e-untimed"), user(31, at: 0), reply(31, "zai", "e2e-untimed", zero),
        ])
        writeSession(omp.appendingPathComponent("failed-then-answered.jsonl"), [
            header("s4"), ompSwitch("m4", "zai", "e2e-failomp"),
            user(41, omp: true), reply(41, "zai", "e2e-failomp", zero), user(42, omp: true), reply(42, "zai", "e2e-failomp", spent(4)),
            ["type": "compaction", "id": "c4", "parentId": "a42", "timestamp": piStamp(), "summary": "s", "firstKeptEntryId": "a42",
             "tokensBefore": 123929, "tokensAfter": 2054, "method": "handoff"],
        ])
        writeSession(omp.appendingPathComponent("no-reply.jsonl"), [
            header("s5"), ompSwitch("m5", "deepseek", "e2e-noreply"), user(51, omp: true),
        ])

        let synthetic = tally("synthetic")
        XCTAssertEqual([synthetic.prompts, synthetic.sessions], [2, 1])
        // pi's `reasoning` is part of output, never added again.
        XCTAssertEqual(synthetic.tokens, 121102 + 1251 + 1271)
        let zai = tally("zai")
        XCTAssertEqual([zai.prompts, zai.sessions], [3, 2])
        XCTAssertEqual(zai.tokens, 121105 + 1251 + 1271)
        let deepseek = tally("deepseek")
        XCTAssertEqual([deepseek.prompts, deepseek.sessions], [2, 2])
        XCTAssertTrue(synthetic.complete && zai.complete && deepseek.complete)
        XCTAssertEqual(tally("acme").rows, [])
    }

    // MARK: requests that never got a reply

    /// upstream "requests that never got a reply": a prompt killed
    /// mid-request books the model the session was on, a fork copying it
    /// books it once, omp's reply written twice is one response, and a request
    /// omp refused before sending counts nowhere.
    func testStrandedRequests() {
        let cost: JSONObject = ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0]
        func spent(_ n: Int) -> JSONObject {
            ["input": 141601 + n, "output": 1456, "cacheRead": 1476, "cacheWrite": 0, "totalTokens": 144533 + n, "reasoningTokens": 1409, "cost": cost]
        }
        writeSession(pi.appendingPathComponent("hang-then-switched.jsonl"), [
            header("s1"), piSwitch("m1", "zai", "e2e-hangpi2"), user(11),
            piSwitch("m12", "deepseek", "e2e-hangpi2ds"), user(12), reply(12, "deepseek", "e2e-hangpi2ds", spent(12), extra: ["responseId": "chatcmpl-12"]),
        ])
        let parent = [header("s2"), piSwitch("m2", "zai", "e2e-hangfork"), user(21)]
        let parentFile = pi.appendingPathComponent("hang-parent.jsonl")
        writeSession(parentFile, parent)
        writeSession(pi.appendingPathComponent("hang-fork.jsonl"), [header("s3", parent: parentFile)] + parent.dropFirst() + [
            piSwitch("m22", "deepseek", "e2e-hangforkds"), user(22), reply(22, "deepseek", "e2e-hangforkds", spent(22), extra: ["responseId": "chatcmpl-22"]),
        ])
        let twice = reply(31, "deepseek", "e2e-dupb", spent(31), extra: ["responseId": "chatcmpl-31", "duration": 3.1, "ttft": 1.2, "completedAt": piMillis()])
        var again = twice
        again["id"] = "a31b"
        var againMessage = obj(again["message"])
        againMessage["errorId"] = 0
        again["message"] = againMessage
        writeSession(omp.appendingPathComponent("overflow.jsonl"), [header("s4"), ompSwitch("m3", "deepseek", "e2e-dupb"), user(31, omp: true), twice, again])
        let refusal: JSONObject = ["stopReason": "error", "errorMessage": "Muse Code credential is invalid; sign in again", "errorId": 0, "completedAt": piMillis()]
        writeSession(omp.appendingPathComponent("refused-locally.jsonl"), [
            header("s5"), ompSwitch("m4", "muse-code", "e2e-musecode-omp"),
            user(41, omp: true), reply(41, "muse-code", "e2e-musecode-omp", zero, extra: refusal),
            user(42, omp: true), reply(42, "muse-code", "e2e-musecode-omp", zero, extra: refusal),
        ])
        writeSession(omp.appendingPathComponent("refused-by-server.jsonl"), [
            header("s6"), ompSwitch("m5", "zai", "e2e-failomp"), user(51, omp: true),
            reply(51, "zai", "e2e-failomp", zero, extra: ["stopReason": "error", "errorMessage": "400 mock refused", "errorStatus": 400,
                                                         "errorId": 400, "duration": 3.2, "completedAt": piMillis()]),
        ])

        let zai = tally("zai")
        XCTAssertEqual([zai.prompts, zai.sessions, zai.tokens], [3, 3, 0])
        // The killed prompt the fork copied counts once, toward the parent.
        XCTAssertTrue(zai.rows.contains { $0.session == Pi.realPath(parentFile.path) })
        let deepseek = tally("deepseek")
        XCTAssertEqual([deepseek.prompts, deepseek.sessions, deepseek.tokens], [3, 3, 3 * 144533 + 12 + 22 + 31])
        XCTAssertEqual(tally("muse-code").rows, [])
    }

    // MARK: a prompt a fork answered on another provider

    /// upstream "A pi or omp prompt a fork answered on another provider":
    /// counted once, by the provider that answered it, even when the fork
    /// holds no line of the parent's provider.
    func testPromptAForkAnsweredCountsUnderTheAnsweringProvider() {
        func user(_ id: String, _ offset: TimeInterval) -> JSONObject {
            ["type": "message", "id": id, "parentId": NSNull(), "timestamp": piStamp(offset),
             "message": ["role": "user", "content": [["type": "text", "text": "go"]], "timestamp": piMillis(offset)]]
        }
        func reply(_ id: String, _ provider: String, _ model: String, _ offset: TimeInterval, _ tokens: Int, extra: JSONObject = [:]) -> JSONObject {
            var message: JSONObject = ["role": "assistant", "content": [], "api": "openai-completions", "provider": provider, "model": model,
                                       "usage": ["input": tokens, "output": tokens > 0 ? 1 : 0, "cacheRead": 0, "cacheWrite": 0,
                                                 "totalTokens": tokens > 0 ? tokens + 1 : 0, "cost": ["total": 0]],
                                       "stopReason": tokens > 0 ? "stop" : "error", "timestamp": piMillis(offset)]
            if tokens == 0 { message["errorMessage"] = "400 status code (no body)" }
            message.merge(extra) { $1 }
            return ["type": "message", "id": id, "parentId": NSNull(), "timestamp": piStamp(offset), "message": message]
        }
        let piParent = pi.appendingPathComponent("parent.jsonl")
        let parent: [JSONObject] = [["type": "model_change", "id": "zf1", "parentId": NSNull(), "timestamp": piStamp(-10), "provider": "kimchi", "modelId": "kimi-k2.5-zf950"],
                                    user("zf2", -9), reply("zf3", "kimchi", "kimi-k2.5-zf950", -8, 0)]
        writeSession(piParent, [header("zf-parent")] + parent)
        writeSession(pi.appendingPathComponent("fork.jsonl"), [header("zf-fork", parent: piParent)] + parent + [
            ["type": "model_change", "id": "zf4", "parentId": NSNull(), "timestamp": piStamp(-7), "provider": "openrouter", "modelId": "z-ai/glm-zf951"],
            reply("zf5", "openrouter", "z-ai/glm-zf951", -6, 40),
        ])
        let ompParent = omp.appendingPathComponent("parent.jsonl")
        let prompt = user("zf6", -9)
        writeSession(ompParent, [header("zf-oparent"), prompt, reply("zf7", "zai", "glm-zf952", -8, 0, extra: ["errorStatus": 400, "duration": 310])])
        writeSession(omp.appendingPathComponent("fork.jsonl"), [header("zf-ofork", parent: ompParent), prompt,
            ["type": "model_change", "id": "zf8", "parentId": NSNull(), "timestamp": piStamp(-7), "model": "synthetic/hf:zai-org/GLM-zf953"],
            reply("zf9", "synthetic", "hf:zai-org/GLM-zf953", -6, 50, extra: ["duration": 820]),
        ])

        let kimchi = tally("kimchi", pattern: #""provider"\s*:\s*"kimchi"#)
        XCTAssertEqual([kimchi.prompts, kimchi.tokens], [0, 0])
        let openrouter = tally("openrouter")
        XCTAssertEqual([openrouter.prompts, openrouter.tokens], [1, 41])
        let zai = tally("zai")
        XCTAssertEqual([zai.prompts, zai.tokens], [0, 0])
        let synthetic = tally("synthetic")
        XCTAssertEqual([synthetic.prompts, synthetic.tokens], [1, 51])
    }

    // MARK: smaller rules

    /// Usage pi counts beyond replies: a tool result's nested usage and a
    /// compaction bill the session's model and answer no prompt; a `usage`
    /// entry bills the provider it names.
    func testUsageEntriesToolResultsAndBranchSummaries() {
        writeSession(pi.appendingPathComponent("extras.jsonl"), [
            header("x"), piSwitch("m", "zai", "glm-x"), user(1),
            reply(1, "zai", "glm-x", ["input": 10, "output": 2, "cacheRead": 0, "cacheWrite": 0, "cost": ["total": 0.25]]),
            ["type": "message", "id": "t1", "timestamp": piStamp(), "message": ["role": "toolResult", "usage": ["input": 5, "output": 1]]],
            ["type": "branch_summary", "id": "b1", "timestamp": piStamp(), "usage": ["input": 7]],
            ["type": "usage", "id": "w1", "timestamp": piStamp(), "provider": "zai", "model": "glm-warm", "usage": ["cacheWrite": 100]],
            ["type": "usage", "id": "w2", "timestamp": piStamp(), "provider": "acme", "model": "acme", "usage": ["cacheWrite": 1000]],
        ])
        let zai = tally("zai")
        XCTAssertEqual([zai.prompts, zai.tokens, zai.rows.count], [1, 12 + 6 + 7 + 100, 4])
        XCTAssertEqual(zai.rows.first?.cost, 0.25)
        XCTAssertEqual(Set(zai.rows.map(\.model)), ["glm-x", "glm-warm"])
    }

    /// A fork naming a parent pi deleted: its copies count under the fork, and
    /// the scan is still complete.
    func testForkOfDeletedParentCountsItsCopiesOnce() {
        let gone = pi.appendingPathComponent("deleted.jsonl")
        let lines = [piSwitch("m", "zai", "glm"), user(1), reply(1, "zai", "glm", ["input": 9])]
        let fork = pi.appendingPathComponent("fork.jsonl")
        writeSession(fork, [header("f", parent: gone)] + lines)
        writeSession(pi.appendingPathComponent("fork2.jsonl"), [header("g", parent: gone)] + lines)
        let zai = tally("zai")
        XCTAssertTrue(zai.complete)
        XCTAssertEqual([zai.prompts, zai.tokens, zai.rows.count], [1, 9, 1])
        XCTAssertEqual(zai.rows.first?.session, Pi.realPath(fork.path))
    }

    /// omp's own user messages (attribution agent, synthetic) are no prompts;
    /// an untrusted time skips the line; a line with no time is today's.
    func testAgentMessagesAndTimes() {
        var agent = user(2, omp: true)
        agent["message"] = obj(agent["message"]).merging(["attribution": "agent"]) { $1 }
        var synthetic = user(3)
        synthetic["message"] = obj(synthetic["message"]).merging(["synthetic": true]) { $1 }
        var untimed = reply(4, "zai", "glm", ["input": 50])
        untimed["timestamp"] = "not a time"
        untimed["message"] = obj(untimed["message"]).merging(["timestamp": "nope"]) { $1 }
        var timeless = reply(5, "zai", "glm", ["input": 70])
        timeless.removeValue(forKey: "timestamp")
        timeless["message"] = obj(timeless["message"]).filter { $0.key != "timestamp" }
        writeSession(omp.appendingPathComponent("agent.jsonl"), [
            header("a"), user(1, omp: true), reply(1, "zai", "glm", ["input": 30]),
            agent, reply(2, "zai", "glm", ["input": 40]), synthetic, untimed, timeless,
        ])
        let zai = tally("zai")
        XCTAssertEqual([zai.prompts, zai.tokens], [1, 30 + 40 + 70])
        XCTAssertTrue(zai.rows.allSatisfy { $0.day == Day.today })
    }

    /// upstream's Kimchi case for pi-format stores: its harness root passed
    /// beside pi's and omp's, its gateway ids matched by prefix, and a
    /// lookalike id (kimchi-proxy) counted nowhere.
    func testExplicitRootsWithKimchiHarness() {
        func session(_ url: URL, _ provider: String, _ model: String, _ tokens: Int, omp: Bool = false) {
            var change: JSONObject = ["type": "model_change", "id": "m0", "parentId": NSNull(), "timestamp": piStamp()]
            if omp { change.merge(["runtime": ["version": "18.12.6"], "model": "\(provider)/\(model)"]) { $1 } } else {
                change.merge(["provider": provider, "modelId": model]) { $1 }
            }
            let stem = url.deletingPathExtension().lastPathComponent
            writeSession(url, [header(stem), change, user(1, omp: omp).merging(["id": "u-\(stem)"]) { $1 },
                               reply(1, provider, model, ["input": tokens, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": tokens])
                                   .merging(["id": "a-\(stem)"]) { $1 }])
        }
        let harness = home.appendingPathComponent(".config/kimchi/harness/sessions/--home-me--")
        session(pi.appendingPathComponent("pi-kimchi.jsonl"), "kimchi", "zqk01-minimax-m3", 101)
        session(pi.appendingPathComponent("pi-kimchi-dev.jsonl"), "kimchi-dev", "zqk02-kimi-k2.6", 102)
        session(pi.appendingPathComponent("pi-lookalike.jsonl"), "kimchi-proxy", "zqk00-glm-5", 999)
        session(omp.appendingPathComponent("omp-kimchi.jsonl"), "kimchi", "zqk03-kimi-k2.5", 103, omp: true)
        session(omp.appendingPathComponent("omp-upstream.jsonl"), "kimchi-dev/zai", "zqk04-glm-5.2", 104, omp: true)
        session(omp.appendingPathComponent("omp-experimental.jsonl"), "kimchi-experimental", "zqk05-deepseek-v4", 105, omp: true)
        session(harness.appendingPathComponent("harness-kimchi.jsonl"), "kimchi", "zqk06-glm-5.2", 106)
        XCTAssertEqual(Pi.kimchiSessionsRoot.path, home.appendingPathComponent(".config/kimchi/harness/sessions").path)
        let route = Set(["kimchi", "kimchi-dev", "kimchi-experimental"])
        let (rows, complete) = Pi.scan(pattern: #""provider"\s*:\s*"kimchi"#, roots: Pi.sessionRoots() + [Pi.kimchiSessionsRoot]) { provider, _, _ in
            route.contains(provider) || provider.hasPrefix("kimchi-dev/")
        }
        XCTAssertTrue(complete)
        XCTAssertEqual(rows.map(\.model).sorted(), (1...6).map { "zqk0\($0)" }.map { tag in
            ["zqk01-minimax-m3", "zqk02-kimi-k2.6", "zqk03-kimi-k2.5", "zqk04-glm-5.2", "zqk05-deepseek-v4", "zqk06-glm-5.2"].first { $0.hasPrefix(tag) }!
        })
        XCTAssertEqual(rows.map(\.prompts).reduce(0, +), 6)
        XCTAssertEqual(rows.map(\.totalTokens).reduce(0, +), 101 + 102 + 103 + 104 + 105 + 106)
        // Without the harness root its session is unread.
        XCTAssertEqual(Pi.scan(pattern: #""provider"\s*:\s*"kimchi"#) { p, _, _ in route.contains(p) }.rows.count, 4)
    }

    /// A lone surrogate escape (truncated text split an emoji) and a raw
    /// U+2028 inside a string cost neither the line nor the match.
    func testLoneSurrogatesAndLineSeparatorsInsideStrings() throws {
        let file = pi.appendingPathComponent("odd.jsonl")
        try FileManager.default.createDirectory(at: pi, withIntermediateDirectories: true)
        let stamp = piStamp()
        let text = [
            #"{"type":"model_change","id":"m","timestamp":"\#(stamp)","provider":"zai","modelId":"glm"}"#,
            #"{"type":"message","id":"u1","timestamp":"\#(stamp)","message":{"role":"user","content":[{"type":"text","text":"cut \ud83d"}]}}"#,
            #"{"type":"message","id":"a1","timestamp":"\#(stamp)","message":{"role":"assistant","provider":"zai","model":"glm","content":"x \udc00 y","usage":{"input":5}}}"#,
            "{\"type\":\"message\",\"id\":\"t1\",\"timestamp\":\"\(stamp)\",\"message\":{\"role\":\"toolResult\",\"content\":\"a\u{2028}b\",\"usage\":{\"input\":7}}}",
        ].joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: file)
        let zai = tally("zai")
        XCTAssertEqual([zai.prompts, zai.tokens], [1, 12])
    }

    func testNoRootsIsCompleteAndEmpty() {
        let result = tally("zai")
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.rows, [])
    }
}
