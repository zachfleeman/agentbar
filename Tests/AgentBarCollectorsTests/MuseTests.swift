import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

final class MuseTests: XCTestCase {
    typealias S = SandboxKMAO
    var box: S!

    override func setUp() { box = S() }
    override func tearDown() { box.finish() }

    let key = "api.meta.ai/muse-code/key"

    func line(_ object: JSONObject) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) }

    func testNothingHere() {
        let record = box.collect(MuseCollector())
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testNativeSessionsAndIndex() {
        let micros = Int(Date().timeIntervalSince1970 * 1_000_000)
        let completed = line(["id": "evt-1", "recorded_at": micros, "payload": ["event": [
            "kind": "model_completed", "usage": ["input_tokens": 100, "output_tokens": 20, "cached_tokens": 30, "cache_write_tokens": 500],
        ]]])
        let sessions = ".local/share/muse/sessions"
        box.write("\(sessions)/sess-a/session.jsonl", [
            line(["payload": ["kind": "metadata", "record": ["model_id": "meta/muse-spark-1.2"]]]),
            completed,
            // The same completion again inside a retained frame: counted once.
            line(["record_type": "retained_frame", "usage": "", "children": [["record_json": completed], ["record_json": "{bad"]]]),
            line(["recorded_at": micros, "payload": ["kind": "run", "event": ["kind": "goal_usage_attribution", "record": [
                "usage_id": "u1", "owner": ["owner_id": "child-1", "owner_type": "subagent"],
                "quantity": ["unit": "tokens", "input_tokens": 10, "cached_tokens": 4, "output_tokens": 2],
            ]]]]),
            // A logged child's attribution is counted from its own log instead.
            line(["recorded_at": micros, "payload": ["event": ["kind": "goal_usage_attribution", "record": [
                "usage_id": "u2", "owner": ["owner_id": "sub-1", "owner_type": "subagent"],
                "quantity": ["unit": "tokens", "input_tokens": 999, "output_tokens": 999],
            ]]]]),
        ].joined(separator: "\n"))
        box.write("\(sessions)/sess-a/subagent/sub-1/session.jsonl",
                  line(["id": "evt-2", "recorded_at": micros, "payload": ["event": ["kind": "model_completed", "model": "muse-spark-1.2", "usage": ["input_tokens": 5, "output_tokens": 5]]]]))
        // A session the index hasn't seen counts its completions as prompts.
        box.write("\(sessions)/sess-b/session.jsonl",
                  line(["id": "evt-3", "recorded_at": micros, "payload": ["event": ["kind": "model_completed", "usage": ["input_tokens": 1, "output_tokens": 1]]]]))
        // Session views copy history, and are skipped.
        box.write("\(sessions)/.msp-view-1/sess-a/session.jsonl",
                  line(["id": "evt-9", "recorded_at": micros, "payload": ["event": ["kind": "model_completed", "usage": ["input_tokens": 7777]]]]))
        box.sqlite(".local/share/muse/session-index.db", [
            ("CREATE TABLE sessions (session_id TEXT PRIMARY KEY, created_at_us INTEGER, prompt_count INTEGER)", []),
            ("INSERT INTO sessions VALUES ('sess-a', ?, 3)", [String(micros)]),
            ("INSERT INTO sessions VALUES ('sess-z', 0, 2)", []),
            ("INSERT INTO sessions VALUES ('sess-empty', ?, 0)", [String(micros)]),
        ])

        let record = box.collect(MuseCollector())
        XCTAssertEqual(record["ready"] as? Bool, true, "\(record)")
        XCTAssertEqual(record["hasLocalStats"] as? Bool, true)
        // 3 + 2 from the index, 1 from the unindexed session.
        XCTAssertEqual(number(record["totalPrompts"]), 6)
        XCTAssertEqual(number(record["todayPrompts"]), 4)
        XCTAssertEqual(number(record["totalSessions"]), 3)
        let usage = obj(record["modelUsage"])
        // sess-b names no model: the generic muse-spark.
        XCTAssertEqual(Set(usage.keys), ["muse-spark-1.2", "muse-spark"], "\(usage)")
        // 100 input: 30 cached, 70 written (capped at what's left), 0 fresh;
        // the child's attribution 6+4+2; the subagent's 5+5.
        let bucket = obj(usage["muse-spark-1.2"])
        XCTAssertEqual(number(bucket["inputTokens"]), 0 + 6 + 5)
        XCTAssertEqual(number(bucket["cacheReadInputTokens"]), 30 + 4)
        XCTAssertEqual(number(bucket["cacheCreationInputTokens"]), 70)
        XCTAssertEqual(number(bucket["outputTokens"]), 20 + 2 + 5)
        // No sign-in, but the CLI's home is here: waiting for one.
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testPromptsGrowToday() {
        let yesterday = Int((Date().timeIntervalSince1970 - 86_400 * 3) * 1_000_000)
        box.sqlite(".local/share/muse/session-index.db", [
            ("CREATE TABLE sessions (session_id TEXT PRIMARY KEY, created_at_us INTEGER, prompt_count INTEGER)", []),
            ("INSERT INTO sessions VALUES ('old', ?, 5)", [String(yesterday)]),
        ])
        var record = box.collect(MuseCollector())
        // First seen today: nothing says when its prompts came.
        XCTAssertEqual(number(record["todayPrompts"]), 0)
        XCTAssertEqual(number(record["totalPrompts"]), 5)
        box.sqlite(".local/share/muse/session-index.db", [("UPDATE sessions SET prompt_count = 8", [])])
        record = box.collect(MuseCollector())
        XCTAssertEqual(number(record["todayPrompts"]), 3)
        XCTAssertEqual(number(record["totalPrompts"]), 8)
    }

    func signIn() {
        box.writeJSON(".config/muse/auth.json", ["providers": ["meta": ["access_token": S.jwt(["sub": "user-1"])]]])
    }

    func testKeyEndpointWindows() {
        signIn()
        box.route(key, 200, ["subs_tier_name": "Muse Plus", "is_subs_active": true, "subs_usage": [
            "window": ["used_percent": 40, "window_duration_mins": 300, "resets_at": 1_796_601_600],
            "weekly": ["used_percent": "10", "resets_at": "2026-12-10T00:00:00Z"],
        ]])
        var record = box.collect(MuseCollector())
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "Muse Plus")
        let limits = S.limits(record)
        XCTAssertEqual(limits.map { str($0["label"]) }, ["Session (5-hour)", "Weekly (7-day)"], "\(record)")
        XCTAssertEqual(limits.map { finite($0["percent"]) }, [0.4, 0.1])
        XCTAssertTrue(S.sameInstant(limits[0]["resetsAt"], "2026-12-07T00:00:00Z"))
        let request = box.requests[0]
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + S.jwt(["sub": "user-1"]))

        // A rejected sign-in keeps the windows, stale, and says so.
        box.routes = []
        box.route(key, 401, ["error": "no"])
        record = box.collect(MuseCollector())
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(S.limits(record).count, 2)
        XCTAssertEqual(record["tierLabel"] as? String, "Muse Plus")

        // An outage with the windows kept is no trouble to flag, but retries.
        box.routes = []; box.routes.append((key, { _ in (S.unreachable, Data()) }))
        record = box.collect(MuseCollector())
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertEqual(record["retryAdvised"] as? Bool, true)
        XCTAssertEqual(record["limitsStale"] as? Bool, true)

        // Pay-as-you-go: no windows, no plan, silent; the old windows go.
        box.routes = []
        box.route(key, 200, ["is_subs_active": false, "subs_tier_name": NSNull()])
        record = box.collect(MuseCollector())
        XCTAssertEqual(record["tierLabel"] as? String, "")
        XCTAssertTrue(S.limits(record).isEmpty)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertEqual(record["ready"] as? Bool, true)
        box.routes = []
        box.route(key, 500, ["error": "x"])
        record = box.collect(MuseCollector())
        XCTAssertTrue(S.limits(record).isEmpty)
        XCTAssertEqual(record["usageStatusText"] as? String, "Muse limits unavailable")
    }

    func testActivePlanWithoutWindows() {
        signIn()
        box.route(key, 200, ["is_subs_active": true, "subs_tier_name": "Muse Code Power Usage"])
        let record = box.collect(MuseCollector())
        XCTAssertEqual(record["tierLabel"] as? String, "Muse Code Power Usage")
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertTrue(S.limits(record).isEmpty)

        // The answer stands in for a probe without --force.
        box.resetRequests()
        _ = box.collect(MuseCollector(), force: false)
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testUntrustedEndpoint() {
        signIn()
        setenv("MUSE_KEY_ENDPOINT", "http://example.test/key", 1)
        let record = box.collect(MuseCollector())
        XCTAssertTrue(box.requests.isEmpty)
        XCTAssertEqual(record["usageStatusText"] as? String, "Muse limits unavailable")
    }

    func testLocalDay() {
        XCTAssertNil(museLocalDay(true))
        XCTAssertNil(museLocalDay(0))
        XCTAssertNil(museLocalDay(Date().timeIntervalSince1970 + 30 * 86_400))
        XCTAssertEqual(museLocalDay(NSNumber(value: Date().timeIntervalSince1970 * 1_000_000)), Day.today)
        XCTAssertEqual(museLocalDay(String(Int(Date().timeIntervalSince1970 * 1000))), Day.today)
        XCTAssertNil(museLocalDay("not a time"))
    }
}
