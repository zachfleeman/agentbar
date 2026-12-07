import CryptoKit
import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

/// The Claude collector: limits probe statuses, the kept-limits fallback,
/// credentials (Keychain first), plan label, accounts, and local fallbacks.
/// Every test runs in a temp HOME with HTTP and the Keychain stubbed.
final class ClaudeTests: XCTestCase {
    var root: URL!
    var claudeHome: URL { root.appendingPathComponent(".claude") }
    var cache: URL { root.appendingPathComponent("cache") }

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-claude-\(UUID().uuidString)").resolvingSymlinksInPath()
        try! FileManager.default.createDirectory(at: root.appendingPathComponent(".claude/projects"), withIntermediateDirectories: true)
        setenv("HOME", root.path, 1)
        setenv("AGENTBAR_CACHE_DIR", cache.path, 1)
        setenv("AGENTBAR_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("AGENTBAR_CONFIG_DIR", root.appendingPathComponent("config").path, 1)
        for key in ["CLAUDE_CONFIG_DIR", "CLAUDE_SECURESTORAGE_CONFIG_DIR", "ANTHROPIC_BASE_URL", "PI_CODING_AGENT_DIR",
                    "PI_CODING_AGENT_SESSION_DIR", "OPENCODE_DB", "XDG_DATA_HOME", "XDG_CONFIG_HOME"] { unsetenv(key) }
        ClaudeCollector.keychain = { _ in nil }
        HTTP.stub = { _ throws(HttpError) in throw HttpError(transport: true) }
    }

    override func tearDown() {
        HTTP.stub = nil
        ClaudeCollector.keychain = { Keychain.password(service: $0) }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: fixtures

    func msIn(_ seconds: Double) -> Int64 { Int64((Date().timeIntervalSince1970 + seconds) * 1000) }
    func isoIn(_ seconds: Double) -> String { ISOTime.string(Date().addingTimeInterval(seconds)) }

    func login(token: String, expires: Int64, refreshExpires: Int64 = 0, tier: String = "default_claude_max_20x", subscription: String = "max") -> JSONObject {
        ["claudeAiOauth": ["accessToken": token, "expiresAt": expires, "refreshTokenExpiresAt": refreshExpires,
                           "rateLimitTier": tier, "subscriptionType": subscription]]
    }

    func credentials(_ dir: URL, _ payload: JSONObject) {
        try! writeJSON(dir.appendingPathComponent(".credentials.json"), payload)
    }

    func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    /// Answer the usage endpoint with `status` and `body`, checking the token
    /// it was asked with matches `token` (never printed).
    func answer(_ status: Int, _ body: Any = [:] as JSONObject, token: String? = nil, headers: [String: String] = [:]) {
        let data = json(body)
        HTTP.stub = { request throws(HttpError) in
            guard request.url?.host == "api.anthropic.com" else { throw HttpError(transport: true) }
            if let token, request.value(forHTTPHeaderField: "Authorization") != "Bearer " + token { return (401, [:], Data()) }
            return (status, headers, data)
        }
    }

    func record(force: Bool = true) -> JSONObject {
        parseJSON(blocking { encodeRecord(await ClaudeCollector().collect(CollectOptions(force: force))) }) as! JSONObject
    }

    func limits(_ r: JSONObject) -> [JSONObject] { arr(r["limits"]).compactMap { $0 as? JSONObject } }

    let usage: JSONObject = [
        "five_hour": ["utilization": 30.0, "resets_at": "2099-01-01T00:00:00Z"],
        "seven_day": ["utilization": "5%", "resets_at": 4102444800],
        "seven_day_oauth_apps": ["utilization": 99.0],
        "limits": [
            ["kind": "weekly_scoped", "percent": 12.5, "resets_at": "2099-01-02T00:00:00Z",
             "scope": ["model": ["display_name": "Fable", "id": "claude-fable-5"]]],
            ["kind": "weekly_scoped", "percent": 50, "scope": ["model": ["display_name": "Fable"]]],
            ["kind": "five_hour_scoped", "percent": 1, "scope": ["model": ["id": "claude-opus-5-5"]]],
            ["kind": "weekly", "percent": 9],
        ],
    ]

    // MARK: limits

    func testLiveLimitsWithPlanAndScopedWindows() {
        credentials(claudeHome, login(token: "tok-file", expires: msIn(3600)))
        answer(200, usage, token: "tok-file")
        let r = record()
        XCTAssertEqual(limits(r).map { str($0["label"]) }, ["Session (5-hour)", "Weekly (7-day)", "Fable Weekly", "claude-opus-5-5 Session"])
        XCTAssertEqual(limits(r).map { finite($0["percent"]) }, [0.3, 0.05, 0.125, 0.01])
        XCTAssertEqual(str(limits(r)[2]["title"]), "Fable Weekly")
        XCTAssertEqual(str(limits(r)[1]["resetsAt"]).prefix(10), "2100-01-01")
        XCTAssertEqual(str(r["tierLabel"]), "Max 20x")
        XCTAssertEqual(r["limitsStale"] as? Bool, false)
        XCTAssertGreaterThan(stamp(r["limitsFetchedAt"]), 0)
        XCTAssertEqual(str(r["usageStatusText"]), "")
        XCTAssertEqual(str(r["authHelpText"]), "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("claude-limits.json").path))
    }

    func testKeychainLoginWinsOverFile() {
        credentials(claudeHome, login(token: "tok-file", expires: msIn(3600)))
        let item = String(decoding: json(login(token: "tok-keychain", expires: msIn(3600), tier: "default_claude_max_5x", subscription: "team")), as: UTF8.self)
        ClaudeCollector.keychain = { service in service == "Claude Code-credentials" ? item : nil }
        answer(200, usage, token: "tok-keychain")
        let r = record()
        XCTAssertEqual(limits(r).count, 4, "probed with the Keychain's token")
        XCTAssertEqual(str(r["tierLabel"]), "Team 5x")
    }

    func testOverflowPointerFallsThroughToFile() {
        credentials(claudeHome, login(token: "tok-file", expires: msIn(3600)))
        ClaudeCollector.keychain = { _ in #"{"keychainOverflow":{"slot":"a","key":"k"}}"# }
        answer(200, usage, token: "tok-file")
        XCTAssertEqual(limits(record()).count, 4)
    }

    func testProfileTierWithMultiplierOutranksCredentials() {
        credentials(claudeHome, login(token: "t", expires: msIn(3600), tier: "default_claude_max_5x"))
        try! writeJSON(root.appendingPathComponent(".claude.json"), ["oauthAccount": ["organizationRateLimitTier": "default_claude_max_20x",
                                                                                       "emailAddress": "me@example.com", "accountUuid": "u-1"]])
        answer(200, usage)
        let r = record()
        XCTAssertEqual(str(r["tierLabel"]), "Max 20x")
        XCTAssertEqual(str(r["accountName"]), "me@example.com")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("claude-limits-u-1.json").path))
    }

    func testRateLimitedKeepsRecentNumbersCurrent() throws {
        credentials(claudeHome, login(token: "t", expires: msIn(3600)))
        try writeJSON(cache.appendingPathComponent("claude-limits.json"),
                      ["fetchedAtMs": msIn(-60), "limits": [limitEntry("Session (5-hour)", 0.42, isoIn(3 * 3600))]])
        answer(429, [:] as JSONObject, headers: ["Retry-After": "30"])
        let r = record()
        XCTAssertEqual(limits(r).map { finite($0["percent"]) }, [0.42])
        XCTAssertEqual(r["limitsStale"] as? Bool, false, "a 429 of numbers minutes old is current enough")
        XCTAssertTrue(str(r["authHelpText"]).contains("retry after 30s"))
    }

    func testRateLimitedOldNumbersAreStale() throws {
        credentials(claudeHome, login(token: "t", expires: msIn(3600)))
        let hourAgo = msIn(-3600)
        try writeJSON(cache.appendingPathComponent("claude-limits.json"),
                      ["fetchedAtMs": hourAgo, "limits": [limitEntry("Session (5-hour)", 0.42, isoIn(3 * 3600))]])
        answer(429)
        let r = record()
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(stamp(r["limitsFetchedAt"]), hourAgo)
    }

    func testServerErrorFallsBackStale() throws {
        credentials(claudeHome, login(token: "t", expires: msIn(3600)))
        let hourAgo = msIn(-3600)
        try writeJSON(cache.appendingPathComponent("claude-limits.json"),
                      ["fetchedAtMs": hourAgo, "limits": [limitEntry("Session (5-hour)", 0.42, isoIn(3 * 3600))]])
        answer(500)
        let r = record()
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(stamp(r["limitsFetchedAt"]), hourAgo)
        XCTAssertEqual(limits(r).map { finite($0["percent"]) }, [0.42])
        XCTAssertEqual(str(r["authHelpText"]), "Anthropic's usage endpoint returned status 500. Local Claude Code stats are still shown.")
    }

    func testRefusedSignIn() {
        credentials(claudeHome, login(token: "t", expires: msIn(3600)))
        answer(401)
        let r = record()
        XCTAssertEqual(str(r["usageStatusText"]), "Sign-in expired")
        XCTAssertTrue(limits(r).isEmpty)
    }

    func testTransportFailureAdvisesRetry() {
        credentials(claudeHome, login(token: "t", expires: msIn(3600)))
        let r = record()
        XCTAssertEqual(r["retryAdvised"] as? Bool, true)
        XCTAssertEqual(str(r["usageStatusText"]), "Claude limits unavailable")
    }

    func testInvalidAndEmptyAnswers() {
        credentials(claudeHome, login(token: "t", expires: msIn(3600)))
        HTTP.stub = { _ throws(HttpError) in (200, [:], Data("not json".utf8)) }
        XCTAssertTrue(str(record()["authHelpText"]).contains("invalid answer"))
        answer(200, ["five_hour": ["utilization": NSNull()], "seven_day": ["utilization": true]])
        XCTAssertTrue(str(record()["authHelpText"]).contains("returned no limits"))
    }

    func testLapsedTokenPausesAndZeroesElapsedWindows() throws {
        credentials(claudeHome, login(token: "t", expires: msIn(-60), refreshExpires: msIn(86400)))
        try writeJSON(cache.appendingPathComponent("claude-limits.json"),
                      ["fetchedAtMs": msIn(-7200), "limits": [limitEntry("Session (5-hour)", 0.99, isoIn(-300)),
                                                             limitEntry("Weekly (7-day)", 0.5, isoIn(86400))]])
        let probed = Flag()
        HTTP.stub = { _ throws(HttpError) in probed.set(); return nil }
        let r = record()
        XCTAssertFalse(probed.value, "a lapsed token is never sent")
        XCTAssertEqual(str(r["usageStatusText"]), "Limits paused")
        XCTAssertEqual(limits(r).map { finite($0["percent"]) }, [0, 0.5], "an elapsed window reads as renewed")
        XCTAssertEqual(str(limits(r)[0]["resetsAt"]), "")
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
    }

    func testLapsedRefreshTokenIsSignInExpired() {
        credentials(claudeHome, login(token: "t", expires: msIn(-60), refreshExpires: msIn(-60)))
        XCTAssertEqual(str(record()["usageStatusText"]), "Sign-in expired")
    }

    func testNoLoginWaitsForAuth() {
        let r = record()
        XCTAssertEqual(str(r["usageStatusText"]), "Waiting for auth")
    }

    func testUnusedMachinePrintsUnusedRecord() throws {
        try FileManager.default.removeItem(at: claudeHome)
        let r = record()
        XCTAssertEqual(r["ready"] as? Bool, false)
        XCTAssertEqual(str(r["usageStatusText"]), "")
    }

    func testProbeReuseWindow() {
        credentials(claudeHome, login(token: "t", expires: msIn(3600)))
        answer(200, usage)
        _ = record(force: false)
        HTTP.stub = { _ throws(HttpError) in XCTFail("probed inside the reuse window"); return nil }
        let r = record(force: false)
        XCTAssertEqual(limits(r).count, 4)
        XCTAssertEqual(r["limitsStale"] as? Bool, false)
    }

    // MARK: accounts

    func testRegisteredAccountsEachProbeWithOwnLogin() throws {
        let work = root.appendingPathComponent("state/accounts/claude/work")
        let old = root.appendingPathComponent("state/accounts/claude/old")
        credentials(claudeHome, login(token: "token-main", expires: msIn(3600), tier: "default_claude_max_20x"))
        credentials(work, login(token: "token-work", expires: msIn(3600), tier: "default_claude_max_5x"))
        credentials(old, login(token: "token-old", expires: 1000, tier: "default_claude_max_5x"))
        try writeJSON(cache.appendingPathComponent("claude-limits-old.json"),
                      ["fetchedAtMs": 1, "limits": [limitEntry("Weekly (7-day)", 0.4, isoIn(3 * 3600))]])
        try writeJSON(Accounts.registryURL("claude"), [
            "active": "work", "threshold": 95,
            "accounts": [
                ["id": "main", "label": "Main", "home": "", "primary": true, "email": "me@example.com"],
                ["id": "work", "label": "Work", "home": work.path, "primary": false, "email": "work@example.com", "accountId": "u-work"],
                ["id": "old", "label": "Old", "home": old.path, "primary": false, "email": "old@example.com"],
            ],
        ])
        // Only the default home may read the bare item; extra homes read their
        // hashed ones, here absent, then their files.
        let mainItem = String(decoding: json(login(token: "token-main", expires: msIn(3600))), as: UTF8.self)
        ClaudeCollector.keychain = { service in service == "Claude Code-credentials" ? mainItem : nil }
        let percents = ["token-main": 97.0, "token-work": 12.0]
        HTTP.stub = { request throws(HttpError) in
            let token = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7))
            guard let p = percents[token] else { throw HttpError(transport: true) }
            return (200, [:], try! JSONSerialization.data(withJSONObject: ["five_hour": ["utilization": p], "seven_day": ["utilization": 5.0]]))
        }
        let r = record()
        let accounts = arr(r["accounts"]).compactMap { $0 as? JSONObject }
        XCTAssertEqual(accounts.map { str($0["id"]) }, ["main", "work", "old"])
        XCTAssertEqual(accounts.map { $0["active"] as? Bool }, [false, true, false])
        XCTAssertEqual(accounts.map { str($0["plan"]) }, ["Max 20x", "Max 5x", "Max 5x"])
        XCTAssertEqual(accounts.map { $0["stale"] as? Bool }, [false, false, true])
        XCTAssertEqual(accounts.map { finite(obj(arr($0["limits"]).first)["percent"]) }, [0.97, 0.12, 0.4])
        XCTAssertEqual(str(accounts[2]["usageStatusText"]), "Sign-in expired")
        XCTAssertEqual([str(r["tierLabel"]), str(r["accountName"]), String(finite(limits(r)[0]["percent"]))], ["Max 5x", "work@example.com", "0.12"])
        XCTAssertEqual(number(obj(r["accountSwitch"])["threshold"]), 95)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("claude-limits.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("claude-limits-u-work.json").path))
    }

    func testKeychainServiceNames() {
        let other = root.appendingPathComponent("elsewhere")
        let services = ClaudeCollector.keychainServices(other, configured: other.path)
        let digest = SHA256.hash(data: Data(other.path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8)
        XCTAssertEqual(services.first, "Claude Code-credentials-\(digest)")
        XCTAssertFalse(services.contains("Claude Code-credentials"), "an extra home never reads the default login")
        XCTAssertEqual(ClaudeCollector.keychainServices(claudeHome).first, "Claude Code-credentials")
    }

    // MARK: local stats

    func testTranscriptsCountedOnlyWhenAnthropicServes() throws {
        let stampNow = ISOTime.string(Date())
        let lines: [JSONObject] = [
            ["type": "user", "uuid": "p1", "sessionId": "s1", "timestamp": stampNow, "message": ["role": "user", "content": "hi"]],
            ["type": "assistant", "sessionId": "s1", "timestamp": stampNow, "requestId": "r1",
             "message": ["id": "m1", "role": "assistant", "model": "claude-opus-4-8", "usage": ["input_tokens": 100, "output_tokens": 5]]],
            ["type": "assistant", "sessionId": "s1", "timestamp": stampNow, "requestId": "r2",
             "message": ["id": "m2", "role": "assistant", "model": "glm-4.6", "usage": ["input_tokens": 1000, "output_tokens": 5]]],
        ]
        let dir = claudeHome.appendingPathComponent("projects/p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var data = Data()
        for line in lines { data.append(json(line)); data.append(0x0A) }
        try data.write(to: dir.appendingPathComponent("s1.jsonl"))
        let r = record()
        XCTAssertEqual(Array(obj(r["modelUsage"]).keys), ["claude-opus-4-8"])
        XCTAssertEqual(number(r["todayPrompts"]), 1)
        XCTAssertEqual(number(r["todayTotalTokens"]), 105)
        XCTAssertEqual(r["ready"] as? Bool, true)
    }

    func testStatsCacheAndHistoryFallback() throws {
        let today = Day.today
        try writeJSON(claudeHome.appendingPathComponent("stats-cache.json"), [
            "totalMessages": 40, "totalSessions": 6,
            "dailyActivity": [["date": today, "messageCount": 3], ["date": "2026-01-01", "messageCount": 0]],
            "dailyModelTokens": [["date": today, "tokensByModel": ["claude-sonnet-4-5": 500, "glm-4.6": 70]]],
            "modelUsage": ["claude-sonnet-4-5": ["inputTokens": 400, "outputTokens": 100, "costUSD": 1.5], "glm-4.6": ["inputTokens": 70]],
        ])
        let now = msIn(0)
        // Oldest first, as Claude Code appends it.
        let history = [["display": "days ago", "timestamp": msIn(-3 * 86400), "sessionId": "c"], ["display": "fix it", "timestamp": now, "sessionId": "a"],
                       ["display": "/model opus", "timestamp": now, "sessionId": "a"], ["display": "/init", "timestamp": now, "sessionId": "b"]]
        var data = Data()
        for line in history { data.append(json(line)); data.append(0x0A) }
        try data.write(to: claudeHome.appendingPathComponent("history.jsonl"))
        let r = record()
        XCTAssertEqual(number(r["totalPrompts"]), 40)
        XCTAssertEqual(number(r["totalSessions"]), 6)
        XCTAssertEqual(number(r["todayPrompts"]), 2)
        XCTAssertEqual(number(r["todaySessions"]), 2)
        XCTAssertEqual(number(r["todayTotalTokens"]), 500)
        XCTAssertEqual(Array(obj(r["modelUsage"]).keys), ["claude-sonnet-4-5"])
        XCTAssertEqual(number(r["activeDays"]), 1)
    }

    func testHistoryPromptNames() {
        XCTAssertTrue(ClaudeCollector.historyPrompt("hello"))
        XCTAssertFalse(ClaudeCollector.historyPrompt("/model opus"))
        XCTAssertFalse(ClaudeCollector.historyPrompt("  /CLEAR"))
        XCTAssertTrue(ClaudeCollector.historyPrompt("/init"))
        XCTAssertTrue(ClaudeCollector.historyPrompt("/my-skill arg"))
    }

    func testPlanLabel() {
        XCTAssertEqual(ClaudeCollector.planLabel("default_claude_max_5x", "team"), "Team 5x")
        XCTAssertEqual(ClaudeCollector.planLabel("default_claude_max_20x", ""), "Max 20x")
        XCTAssertEqual(ClaudeCollector.planLabel("", "pro"), "Pro")
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func set() { lock.lock(); raised = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return raised }
}
