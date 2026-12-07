import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

final class CopilotTests: XCTestCase {
    typealias F = CGCDFixture

    final class Answer: @unchecked Sendable { var body: JSONObject = [:]; var status = 200; var calls = 0; var auth = "" }
    let answer = Answer()
    let resets = F.iso(in: 12 * 86400)

    override func setUp() {
        F.sandbox()
        let answer = self.answer
        answer.calls = 0; answer.status = 200
        answer.body = ["copilot_plan": "individual_pro", "quota_reset_date_utc": resets,
                       "quota_snapshots": ["premium_interactions": ["entitlement": 1500, "remaining": 1200, "unlimited": false]]]
        F.route([("api.github.com/copilot_internal/user", { request in
            answer.calls += 1
            answer.auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            return answer.status == 200 ? F.json(answer.body) : (answer.status, [:], Data())
        })])
    }

    var copilotHome: URL { Paths.home.appendingPathComponent(".copilot") }

    func config(_ value: JSONObject) { F.write(Paths.agentConfigDir.appendingPathComponent("copilot.json"), value) }

    func copilot(force: Bool = true) -> JSONObject { F.collect(CopilotCollector(), force: force) }

    func store(_ rows: [String]) {
        F.sqlite(copilotHome.appendingPathComponent("session-store.db"), """
            CREATE TABLE assistant_usage_events (session_id TEXT, model TEXT, created_at TEXT, total_nano_aiu INTEGER,
              input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER,
              initiator TEXT, agent_id TEXT, copilot_usage_model TEXT);
            \(rows.map { "INSERT INTO assistant_usage_events VALUES (\($0));" }.joined(separator: "\n"))
            """)
    }

    func testUnusedMachineStaysEmpty() {
        // gh signed in but no Copilot CLI home: no probe, empty record.
        CopilotCollector.ghInstalled = { true }
        CopilotCollector.ghToken = { XCTFail("gh must not run"); return nil }
        let record = copilot()
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertEqual(answer.calls, 0)
    }

    func testStoreAndEstimate() {
        config(["monthlyCredits": 100, "remote": false])
        let now = ISOTime.string(Date())
        store([
            // A typed prompt: 1000 prompt tokens, 600 of them cache reads.
            "'s1', 'gpt-5', '\(now)', 2000000000, 1000, 50, 600, 100, 'user', NULL, 'gpt-5'",
            // The agent's own follow-up call: tokens, no prompt.
            "'s1', 'gpt-5', '\(now)', 1000000000, 500, 10, 0, 0, 'agent', NULL, 'gpt-5'",
            // A subagent's prompt is not the user's.
            "'s2', 'claude-x', '\(now)', 0, 100, 10, 0, 0, 'user', 'sub-1', 'claude-x'",
            // A BYOK request: no usage report, no cost — someone else billed it.
            "'s3', 'byok', '\(now)', NULL, 9999, 9999, 0, 0, 'user', NULL, NULL",
            // An untrustworthy time counts nowhere.
            "'s4', 'gpt-5', '1970-01-01T00:00:00Z', 1, 1, 1, 0, 0, 'user', NULL, 'gpt-5'",
        ])
        let record = copilot()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["hasPromptStats"] as? Bool, true)
        XCTAssertEqual(record["todayPrompts"] as? Int, 1)
        XCTAssertEqual(record["totalSessions"] as? Int, 2)
        XCTAssertEqual((record["modelUsage"] as! [String: [String: Int]])["gpt-5"],
                       ["inputTokens": 300 + 500, "outputTokens": 60, "cacheReadInputTokens": 600, "cacheCreationInputTokens": 100])
        XCTAssertNil((record["modelUsage"] as! [String: Any])["byok"])
        let limit = F.limits(record)[0]
        XCTAssertEqual(limit["label"] as? String, "Monthly allowance (est.)")
        XCTAssertEqual(F.percent(record), 0.03, accuracy: 1e-9)
        XCTAssertTrue((limit["resetsAt"] as! String).contains("-01T00:00:00"))
        XCTAssertEqual(answer.calls, 0)
    }

    func testTranscriptFallback() {
        config(["remote": false])
        let day = ISOTime.string(Date())
        let lines: [JSONObject] = [
            ["type": "user.message", "timestamp": day, "data": ["content": "hi"]],
            ["type": "user.message", "timestamp": day, "data": ["source": "skill"]],
            ["type": "assistant.message", "timestamp": day, "data": ["model": "gpt-5", "outputTokens": 30]],
            ["type": "assistant.message", "timestamp": day, "data": ["model": "gpt-5", "outputTokens": 10]],
            ["type": "session.shutdown", "timestamp": day, "data": ["modelMetrics": ["gpt-5": [
                "usage": ["inputTokens": 1000, "outputTokens": 40, "cacheReadTokens": 200, "cacheWriteTokens": 0], "totalNanoAiu": 5e9]]]],
            ["type": "user.message", "timestamp": day, "data": ["source": "user"]],
            ["type": "assistant.message", "timestamp": day, "data": ["model": "gpt-5", "outputTokens": 7]],
            ["type": "session.shutdown", "timestamp": day, "data": ["modelMetrics": ["gpt-5": [
                "usage": ["inputTokens": 1500, "outputTokens": 47, "cacheReadTokens": 300, "cacheWriteTokens": 0], "totalNanoAiu": 6e9]]]],
            ["type": "assistant.message", "timestamp": day, "data": ["model": "gpt-5", "outputTokens": 3]],
            ["type": "user.message", "timestamp": "not a time", "data": [:]],
        ]
        let text = lines.map { String(data: try! JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! }.joined(separator: "\n") + "\nnot json\n"
        F.writeText(copilotHome.appendingPathComponent("session-state/abc/events.jsonl"), text)
        let record = copilot()
        XCTAssertEqual(record["todayPrompts"] as? Int, 2)
        XCTAssertEqual(record["totalSessions"] as? Int, 1)
        XCTAssertEqual(record["hasPromptStats"] as? Bool, true)
        XCTAssertEqual((record["modelUsage"] as! [String: [String: Int]])["gpt-5"],
                       ["inputTokens": 1200, "outputTokens": 50, "cacheReadInputTokens": 300, "cacheCreationInputTokens": 0])
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 1550)
    }

    func testApportion() {
        XCTAssertEqual(CopilotCollector.apportion(10, [1, 1, 1]), [3, 3, 4])
        XCTAssertEqual(CopilotCollector.apportion(7, [0, 2]), [0, 7])
    }

    func testQuotaWithExportedToken() {
        try! FileManager.default.createDirectory(at: copilotHome, withIntermediateDirectories: true)
        setenv("COPILOT_QUOTA_TOKEN", "env-token", 1)
        var record = copilot()
        XCTAssertEqual(answer.auth, "Bearer env-token")
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "Pro+")
        XCTAssertNil(record["accountName"])
        XCTAssertEqual(F.limits(record)[0]["label"] as? String, "Monthly allowance")
        XCTAssertEqual(F.percent(record), 0.2, accuracy: 1e-9)
        XCTAssertEqual(record["limitsStale"] as? Bool, false)
        XCTAssertGreaterThan(record["limitsFetchedAt"] as! Int, 0)

        // A recent answer stands without asking again.
        _ = copilot(force: false)
        XCTAssertEqual(answer.calls, 1)

        // A failed check keeps it, stale; a refused token says so.
        answer.status = 401
        record = copilot()
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(F.percent(record), 0.2, accuracy: 1e-9)

        // An allowance missing what's used is no answer.
        F.sandbox(); setUp()
        try! FileManager.default.createDirectory(at: copilotHome, withIntermediateDirectories: true)
        setenv("COPILOT_QUOTA_TOKEN", "env-token", 1)
        answer.body = ["quota_snapshots": ["premium_interactions": ["entitlement": 1500]]]
        record = copilot()
        XCTAssertEqual(record["usageStatusText"] as? String, "Copilot limits unavailable")
        XCTAssertEqual(F.limits(record).count, 0)
    }

    func testGhAccount() {
        config(["remote": true])
        F.writeText(Paths.xdgConfigHome.appendingPathComponent("gh/hosts.yml"), """
            enterprise.example.com:
                user: work
            github.com:
                git_protocol: https
                users:
                    someone:
                user: octo
            """)
        final class Ran: @unchecked Sendable { var count = 0 }
        let ran = Ran()
        CopilotCollector.ghInstalled = { true }
        CopilotCollector.ghToken = { ran.count += 1; return "gh-token" }
        var record = copilot()
        XCTAssertEqual(record["accountName"] as? String, "octo")
        XCTAssertEqual(answer.auth, "Bearer gh-token")
        XCTAssertEqual(ran.count, 1)
        // A reused answer runs no gh at all.
        record = copilot(force: false)
        XCTAssertEqual(ran.count, 1)
        XCTAssertEqual(record["accountName"] as? String, "octo")

        // gh failing while hosts.yml names the account keeps the last answer.
        CopilotCollector.ghToken = { nil }
        record = copilot()
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertTrue((record["authHelpText"] as! String).contains("gh auth status"))
    }

    func testNoTokenWaitsForAuth() {
        try! FileManager.default.createDirectory(at: copilotHome, withIntermediateDirectories: true)
        let record = copilot()
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(record["ready"] as? Bool, false)
    }
}
