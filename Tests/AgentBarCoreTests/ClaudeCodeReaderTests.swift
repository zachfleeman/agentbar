import Foundation
import XCTest
@testable import AgentBarCore

/// Claude Code's transcript reader, against fixture transcripts shaped as
/// Claude Code writes them.
final class ClaudeCodeReaderTests: XCTestCase {
    var root: URL!
    var projects: URL!
    let stamp = ISOTime.string(Date())

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-cc-\(UUID().uuidString)")
        projects = root.appendingPathComponent("claude/projects/project")
        try! FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        setenv("HOME", root.path, 1)
        setenv("AGENTBAR_CACHE_DIR", root.appendingPathComponent("cache").path, 1)
        setenv("AGENTBAR_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("AGENTBAR_CONFIG_DIR", root.appendingPathComponent("config").path, 1)
        for key in ["CLAUDE_CONFIG_DIR", "ANTHROPIC_BASE_URL", "CLAUDE_SECURESTORAGE_CONFIG_DIR"] { unsetenv(key) }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: fixtures

    func user(_ uuid: String, _ content: Any, session: String = "s1", extra: JSONObject = [:]) -> JSONObject {
        var line: JSONObject = ["type": "user", "uuid": uuid, "sessionId": session, "timestamp": stamp,
                                "message": ["role": "user", "content": content]]
        line.merge(extra) { _, new in new }
        return line
    }

    func reply(_ id: String, request: String, model: String = "claude-sonnet-4-5", input: Int = 100, output: Int = 10,
               session: String = "s1", extra: JSONObject = [:]) -> JSONObject {
        var line: JSONObject = ["type": "assistant", "sessionId": session, "timestamp": stamp, "requestId": request,
                                "message": ["id": id, "role": "assistant", "model": model,
                                            "usage": ["input_tokens": input, "output_tokens": output]]]
        line.merge(extra) { _, new in new }
        return line
    }

    func jsonl(_ lines: [JSONObject]) -> Data {
        var data = Data()
        for line in lines {
            data.append(try! JSONSerialization.data(withJSONObject: line))
            data.append(0x0A)
        }
        return data
    }

    @discardableResult
    func write(_ name: String, _ lines: [JSONObject]) -> URL {
        let url = projects.appendingPathComponent(name)
        try! jsonl(lines).write(to: url)
        return url
    }

    func stats(_ owner: String = "claude", baseURL: String = "", index: ClaudeCode.Index = .none) -> JSONObject {
        let stats = Stats()
        let (rows, complete) = ClaudeCode.usage(owner: owner, projects: projects.deletingLastPathComponent(), index: index, baseURL: baseURL)
        XCTAssertTrue(complete)
        for row in rows { stats.addRow(row, model: row.model) }
        return stats.snapshot()
    }

    func tokens(_ snapshot: JSONObject) -> Int {
        obj(snapshot["modelUsage"]).values.reduce(0) { total, bucket in total + obj(bucket).values.reduce(0) { $0 + number($1) } }
    }

    // MARK: tests

    func testStreamedReplyAndForkCopyCountOnce() {
        write("main.jsonl", [
            user("p1", "hello"),
            reply("msg-1", request: "req-1", output: 1),
            reply("msg-1", request: "req-1", output: 50),
        ])
        // A fork copies the reply into a session of its own.
        write("fork.jsonl", [reply("msg-1", request: "req-1", output: 50, session: "fork")])
        let s = stats()
        XCTAssertEqual(tokens(s), 150)
        XCTAssertEqual(number(s["totalPrompts"]), 1)
        XCTAssertEqual(number(s["totalSessions"]), 2, "a fork that copied a reply is still a session in use")
    }

    func testGatewayReusingMessageIDIsToldApartByRequest() {
        write("main.jsonl", [reply("msg-same", request: "req-a"), reply("msg-same", request: "req-b")])
        XCTAssertEqual(tokens(stats()), 220)
    }

    func testTypedVersusMachinePrompts() {
        write("main.jsonl", [
            user("typed", "fix the bug"),
            user("tool", [["type": "tool_result", "content": "ok"]]),
            user("meta", "caveat", extra: ["isMeta": true]),
            user("note", "<task-notification>done</task-notification>"),
            user("system", "go on", extra: ["promptSource": "system"]),
            user("interrupt", "[Request interrupted by user]"),
            user("side", "subagent task", extra: ["isSidechain": true]),
            // A built-in that runs locally: its output takes the prompt back.
            user("cmd-model", "<command-name>/model</command-name>"),
            user("out", "<local-command-stdout>Set model</local-command-stdout>", extra: ["parentUuid": "cmd-model"]),
            // A custom command asks the model, and counts.
            user("cmd-custom", "<command-name>/review</command-name>"),
            // A prompt typed mid-turn is queued as an attachment.
            ["type": "attachment", "uuid": "queued", "sessionId": "s1", "timestamp": stamp,
             "attachment": ["type": "queued_command", "commandMode": "prompt", "prompt": "also this"]],
            ["type": "attachment", "uuid": "peer", "sessionId": "s1", "timestamp": stamp,
             "attachment": ["type": "queued_command", "commandMode": "prompt", "origin": ["kind": "peer"]]],
            reply("msg-1", request: "req-1"),
        ])
        // typed, cmd-custom, queued
        XCTAssertEqual(number(stats()["totalPrompts"]), 3)
    }

    func testPromptCopiedIntoResumeCountsOnce() {
        write("a.jsonl", [user("p1", "hi"), reply("m1", request: "r1")])
        write("b.jsonl", [user("p1", "hi", session: "s2"), reply("m1", request: "r1", session: "s2"), user("p2", "more", session: "s2")])
        XCTAssertEqual(number(stats()["totalPrompts"]), 2)
    }

    func testRoutingByModelAndBaseURL() {
        write("main.jsonl", [
            user("p1", "a"), reply("m1", request: "r1", model: "claude-sonnet-4-5", input: 100, output: 0),
            user("p2", "b"), reply("m2", request: "r2", model: "glm-4.6", input: 200, output: 0),
            user("p3", "c"), reply("m3", request: "r3", model: "qwen3-coder", input: 400, output: 0),
        ])
        // No override: the model says whose; an unknown model is no one's.
        XCTAssertEqual(tokens(stats("claude")), 100)
        XCTAssertEqual(number(stats("claude")["totalPrompts"]), 1)
        XCTAssertEqual(tokens(stats("zai")), 200)
        XCTAssertEqual(number(stats("zai")["totalPrompts"]), 1)
        // Sent to Z.ai, every reply is Z.ai's, a Claude-named one too.
        XCTAssertEqual(tokens(stats("claude", baseURL: "https://api.z.ai/api/anthropic")), 0)
        XCTAssertEqual(tokens(stats("zai", baseURL: "https://api.z.ai/api/anthropic")), 700)
        // Behind a self-hosted URL the rest ran locally; Claude is still Claude's.
        XCTAssertEqual(tokens(stats("local", baseURL: "http://localhost:11434")), 600)
        XCTAssertEqual(tokens(stats("claude", baseURL: "http://localhost:11434")), 100)
        XCTAssertEqual(Routing.claudeCodeOwner("glm-4.6", baseURL: ""), "zai")
    }

    func testBtwSidechainReplayCountsUnderParent() {
        write("main.jsonl", [
            user("p1", "question"),
            reply("m1", request: "r1", input: 100, output: 10),
            // /btw replays the parent's message whole under a new request id.
            reply("m1", request: "r-btw", input: 100, output: 10, extra: ["isSidechain": true]),
            // A subagent's own reply with the parent's id but its own counts counts.
            reply("m1", request: "r-sub", input: 7, output: 3, extra: ["isSidechain": true]),
        ])
        XCTAssertEqual(tokens(stats()), 120)
    }

    func testCostStateCountsWhatRepliesMiss() {
        write("main.jsonl", [
            user("p1", "go"),
            reply("m1", request: "r1", model: "claude-sonnet-4-5", input: 100, output: 0),
            ["type": "cost-state", "sessionId": "s1", "startTime": 1792669864166,
             "modelUsage": ["claude-sonnet-4-5[1m]": ["inputTokens": 150, "outputTokens": 0, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0],
                            "claude-haiku-4-5": ["inputTokens": 30, "outputTokens": 0]]],
        ])
        let s = stats()
        XCTAssertEqual(tokens(s), 180)
        XCTAssertEqual(number(obj(obj(s["modelUsage"])["claude-haiku-4-5"])["inputTokens"]), 30)
    }

    func testAdvisorIterationBilledUnderItsModel() {
        var line = reply("m1", request: "r1", model: "claude-sonnet-4-5", input: 100, output: 0)
        var message = obj(line["message"])
        message["usage"] = ["input_tokens": 100, "output_tokens": 0,
                            "iterations": [["type": "advisor_message", "model": "claude-opus-4-8", "input_tokens": 40, "output_tokens": 2]]]
        line["message"] = message
        write("main.jsonl", [user("p1", "go"), line])
        let usage = obj(stats()["modelUsage"])
        XCTAssertEqual(number(obj(usage["claude-opus-4-8"])["inputTokens"]), 40)
        XCTAssertEqual(number(obj(usage["claude-sonnet-4-5"])["inputTokens"]), 100)
    }

    func testUntrustedTimeSkipsLineAndUnterminatedLineWaits() {
        let url = write("main.jsonl", [reply("m1", request: "r1", extra: ["timestamp": 0])])
        var data = try! Data(contentsOf: url)
        data.append(try! JSONSerialization.data(withJSONObject: reply("m2", request: "r2")))  // no newline yet
        try! data.write(to: url)
        XCTAssertEqual(tokens(stats()), 0)
    }

    func testIndexAppendAndRewrite() throws {
        let url = write("main.jsonl", [user("p1", "a"), reply("m1", request: "r1", input: 100, output: 0)])
        let first = try ClaudeCode.readTranscript(url, nil)
        XCTAssertEqual(first.records.map(\.key), ["m1:r1"])
        XCTAssertEqual(first.lines, 2)
        XCTAssertEqual(first.prompts[0].model, "claude-sonnet-4-5")

        // Unchanged: the entry stands as it was.
        XCTAssertEqual(try ClaudeCode.readTranscript(url, first).offset, first.offset)

        // Appended to in place: only the new lines are read, the old kept.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: jsonl([reply("m2", request: "r2", input: 5, output: 0)]))
        try handle.close()
        let appended = try ClaudeCode.readTranscript(url, first)
        XCTAssertEqual(appended.records.map(\.key), ["m1:r1", "m2:r2"])
        XCTAssertEqual(appended.lines, 3)

        // Rewritten in place, larger, with a different start: read from scratch.
        let rewrite = jsonl([reply("m9", request: "r9", input: 1, output: 0), reply("m8", request: "r8", input: 1, output: 0),
                             reply("m7", request: "r7", input: 1, output: 0), reply("m6", request: "r6", input: 1, output: 0)])
        XCTAssertGreaterThan(rewrite.count, Int(appended.size))
        let rewriter = try FileHandle(forWritingTo: url)
        try rewriter.seek(toOffset: 0)
        try rewriter.write(contentsOf: rewrite)
        try rewriter.close()
        let reread = try ClaudeCode.readTranscript(url, appended)
        XCTAssertEqual(reread.records.map(\.key), ["m9:r9", "m8:r8", "m7:r7", "m6:r6"])
        XCTAssertTrue(reread.prompts.isEmpty)
    }

    func testSharedIndexIsWrittenAndReused() {
        let url = write("main.jsonl", [user("p1", "a"), reply("m1", request: "r1", input: 100, output: 0)])
        let index = root.appendingPathComponent("index.json")
        XCTAssertEqual(tokens(stats(index: .at(index))), 100)
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))
        let loaded = ClaudeCode.loadIndex(index)
        XCTAssertEqual(loaded[url.path]?.records.count, 1)
        // Fresh: read without writing it again.
        let before = ClaudeCode.indexStamp(index)
        XCTAssertEqual(tokens(stats(index: .at(index))), 100)
        XCTAssertEqual(ClaudeCode.indexStamp(index), before)
        // Grown: brought up to date.
        let handle = try! FileHandle(forWritingTo: url)
        try! handle.seekToEnd()
        try! handle.write(contentsOf: jsonl([reply("m2", request: "r2", input: 11, output: 0)]))
        try! handle.close()
        XCTAssertEqual(tokens(stats(index: .at(index))), 111)
        XCTAssertEqual(ClaudeCode.loadIndex(index)[url.path]?.records.count, 2)
    }

    func testBaseURLFromSettingsWinsOverEnvironment() throws {
        let home = root.appendingPathComponent("claude")
        setenv("ANTHROPIC_BASE_URL", "https://api.deepseek.com/anthropic", 1)
        defer { unsetenv("ANTHROPIC_BASE_URL") }
        XCTAssertEqual(ClaudeCode.scanMatch(home)["claudeCodeEndpoint"] as? String, "deepseek")
        try JSONSerialization.data(withJSONObject: ["env": ["ANTHROPIC_BASE_URL": "https://api.z.ai/api/anthropic"]])
            .write(to: home.appendingPathComponent("settings.json"))
        XCTAssertEqual(ClaudeCode.baseURL(home), "https://api.z.ai/api/anthropic")
        XCTAssertEqual(ClaudeCode.scanMatch(home)["claudeCodeEndpoint"] as? String, "zai")
    }
}
