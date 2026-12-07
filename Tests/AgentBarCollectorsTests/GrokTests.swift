import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

// Port of upstream test/agent-usage-grok-test.sh (the contract checks live
// elsewhere).
final class GrokTests: XCTestCase {
    typealias F = CGCDFixture

    final class Answer: @unchecked Sendable {
        var percent: Any?
        var end: String?
        var monthlyDrops: Set<String> = []
    }

    let periodEnd = F.iso(in: 9 * 86400)
    let answer = Answer()
    let used: [String: Double] = ["token-main": 42.0, "token-side": 7.0, "token-fresh": 0]

    override func setUp() {
        F.sandbox()
        answer.percent = nil; answer.end = nil; answer.monthlyDrops = []
        let periodEnd = self.periodEnd, answer = self.answer, used = self.used
        F.route([
            ("cli-chat-proxy.grok.com/v1/billing?format=credits", { request in
                let token = String(request.value(forHTTPHeaderField: "Authorization")!.dropFirst(7))
                var config: JSONObject = ["currentPeriod": ["type": "USAGE_PERIOD_TYPE_WEEKLY", "end": answer.end ?? periodEnd], "billingPeriodEnd": periodEnd]
                if let u = used[token], u != 0 { config["creditUsagePercent"] = u }
                if let p = answer.percent { config["creditUsagePercent"] = p }
                if ["token-unified", "token-unified-new"].contains(token) { config["isUnifiedBillingUser"] = true }
                if answer.percent is String { return (200, [:], Data(#"{"config":{"currentPeriod":{"type":"W","end":"\#(periodEnd)"},"creditUsagePercent":NaN}}"#.utf8)) }
                return F.json(["config": config])
            }),
            ("cli-chat-proxy.grok.com/v1/billing", { request in
                let isNew = request.value(forHTTPHeaderField: "Authorization")!.hasSuffix("token-unified-new")
                var config: JSONObject = ["isUnifiedBillingUser": true, "billingPeriodStart": F.iso(in: -20 * 86400), "billingPeriodEnd": periodEnd,
                                          "monthlyLimit": ["val": isNew ? 0 : 1000], "used": ["val": isNew ? 0 : 900]]
                for key in answer.monthlyDrops { config.removeValue(forKey: key) }
                return F.json(["config": config])
            }),
        ])
    }

    var home: URL { Paths.home }
    var grokHome: URL { home.appendingPathComponent(".grok") }

    func signedIn(_ grokHome: URL, token: String = "token-main", user: String = "u-main", expires: String? = nil,
                  tier: String = "X Premium+", extra: JSONObject = [:]) {
        var login: JSONObject = ["key": token, "user_id": user, "email": user + "@example.com", "expires_at": expires ?? F.iso(in: 6 * 3600)]
        login.merge(extra) { _, new in new }
        F.write(grokHome.appendingPathComponent("auth.json"), ["https://auth.x.ai::client": login])
        let payload = String(data: try! JSONSerialization.data(withJSONObject: ["settings": ["subscription_tier_display": tier]]), encoding: .utf8)!
        F.write(grokHome.appendingPathComponent("settings_cache.json"), ["payload": payload])
    }

    func summary(_ grokHome: URL, _ name: String, _ activeAt: String) {
        F.write(grokHome.appendingPathComponent("sessions/%2Fhome%2Fme/\(name)/summary.json"), ["last_active_at": activeAt, "num_messages": 1])
    }

    func grok() -> JSONObject { F.collect(GrokCollector()) }

    func testHome() {
        var record = grok()
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertEqual(record["hasLocalStats"] as? Bool, false)
        XCTAssertEqual(record["usageStatusText"] as? String, "")

        try! FileManager.default.createDirectory(at: home.appendingPathComponent("bare-grok"), withIntermediateDirectories: true)
        setenv("GROK_HOME", home.appendingPathComponent("bare-grok").path, 1)
        record = grok()
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(record["ready"] as? Bool, false)

        setenv("GROK_HOME", home.appendingPathComponent("orphan").path, 1)
        summary(home.appendingPathComponent("orphan"), "one", "2026-01-02T10:00:00Z")
        record = grok()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["totalSessions"] as? Int, 1)
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")

        signedIn(home.appendingPathComponent("custom-grok"), tier: "SuperGrok")
        setenv("GROK_HOME", home.appendingPathComponent("custom-grok").path, 1)
        record = grok()
        XCTAssertEqual(record["tierLabel"] as? String, "SuperGrok")
        XCTAssertEqual(F.percent(record), 0.42, accuracy: 1e-9)
        XCTAssertEqual(F.limits(record)[0]["label"] as? String, "Weekly")
        XCTAssertEqual(record["accountName"] as? String, "u-main@example.com")
    }

    func testSignIn() {
        signedIn(grokHome)
        _ = grok()
        signedIn(grokHome, expires: F.iso(in: -3600))
        var record = grok()
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(F.percent(record), 0.42, accuracy: 1e-9)
        XCTAssertEqual(record["limitsStale"] as? Bool, true)

        signedIn(grokHome, expires: F.iso(in: -3600), extra: ["refresh_token": "r"])
        record = grok()
        XCTAssertEqual(record["usageStatusText"] as? String, "Limits paused")
        XCTAssertTrue((record["authHelpText"] as! String).contains("Start Grok"))
        XCTAssertEqual(record["limitsStale"] as? Bool, true)

        for file in try! FileManager.default.contentsOfDirectory(atPath: Paths.cacheRoot.path) where file.hasPrefix("grok-limits-") {
            try! FileManager.default.removeItem(at: Paths.cacheRoot.appendingPathComponent(file))
        }
        record = grok()
        XCTAssertEqual(record["usageStatusText"] as? String, "Limits paused")
        XCTAssertEqual(F.limits(record).count, 0)
        XCTAssertEqual(record["limitsStale"] as? Bool, false)

        signedIn(grokHome, expires: F.iso(in: -31 * 86400), extra: ["refresh_token": "r"])
        XCTAssertEqual(grok()["usageStatusText"] as? String, "Sign-in expired")
    }

    func testAnswers() {
        signedIn(grokHome)
        answer.percent = "nan"
        var record = grok()
        answer.percent = nil
        XCTAssertEqual(record["usageStatusText"] as? String, "Grok limits unavailable")
        XCTAssertEqual(F.limits(record).count, 0)

        signedIn(grokHome, token: "token-fresh")
        record = grok()
        XCTAssertEqual(F.limits(record)[0]["label"] as? String, "Weekly")
        XCTAssertEqual(F.percent(record), 0)

        // An ended period without a percentage is no answer: the last numbers
        // stay, stale.
        answer.end = F.iso(in: -3600)
        record = grok()
        answer.end = nil
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(F.percent(record), 0)
    }

    func testUnifiedBilling() {
        signedIn(grokHome, token: "token-unified")
        var record = grok()
        XCTAssertEqual(F.limits(record)[0]["label"] as? String, "Monthly")
        XCTAssertEqual(F.percent(record), 0.9, accuracy: 1e-9)
        XCTAssertEqual(record["limitsStale"] as? Bool, false)

        answer.monthlyDrops = ["used"]
        record = grok()
        answer.monthlyDrops = []
        XCTAssertEqual(F.percent(record), 0.9, accuracy: 1e-9)
        XCTAssertEqual(record["limitsStale"] as? Bool, true)

        F.sandbox(); setUp()
        signedIn(grokHome, token: "token-unified-new")
        record = grok()
        XCTAssertEqual(F.limits(record).map { str($0["label"]) }, ["Weekly"])
        XCTAssertEqual(F.percent(record), 0)

        F.sandbox(); setUp()
        signedIn(grokHome, token: "token-unified")
        answer.percent = 30
        record = grok()
        XCTAssertEqual(F.limits(record).map { str($0["label"]) }, ["Weekly", "Monthly"])
        XCTAssertEqual(F.percent(record, 0), 0.3, accuracy: 1e-9)
        XCTAssertEqual(F.percent(record, 1), 0.9, accuracy: 1e-9)
    }

    func testAccounts() {
        signedIn(grokHome)
        let side = Paths.accountsDir.appendingPathComponent("grok/side")
        signedIn(side, token: "token-side", user: "u-side", tier: "SuperGrok")
        F.write(Accounts.registryURL("grok"), [
            "active": "side", "threshold": 90,
            "accounts": [["id": "main", "label": "Main", "home": "", "primary": true],
                         ["id": "side", "label": "Side", "home": side.path, "primary": false]],
        ])
        let record = grok()
        XCTAssertEqual(record["tierLabel"] as? String, "SuperGrok")
        XCTAssertEqual(F.percent(record), 0.07, accuracy: 1e-9)
        let accounts = record["accounts"] as! [JSONObject]
        XCTAssertEqual(accounts.map { str($0["id"]) }, ["main", "side"])
        XCTAssertEqual(accounts.map { $0["active"] as! Bool }, [false, true])
        XCTAssertEqual(accounts.map { str($0["plan"]) }, ["X Premium+", "SuperGrok"])
        XCTAssertEqual(((accounts[0]["limits"] as! [JSONObject])[0]["percent"] as! NSNumber).doubleValue, 0.42, accuracy: 1e-9)
        XCTAssertEqual(obj(record["accountSwitch"])["threshold"] as? Int, 90)
    }

    func testOddShapesAndRanges() {
        signedIn(grokHome)
        F.write(grokHome.appendingPathComponent("settings_cache.json"), ["payload": #"{"settings": "x"}"#])
        summary(grokHome, "odd", F.iso(in: 0))
        F.write(grokHome.appendingPathComponent("sessions/%2Fhome%2Fme/odd/usage.json"),
                ["turns": [["endedAt": F.iso(in: 0), "modelUsage": ["grok-4.7-build"]]]])
        var record = grok()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "")
        XCTAssertEqual(record["todayPrompts"] as? Int, 1)
        XCTAssertEqual(obj(record["modelUsage"]).count, 0)

        F.sandbox(); setUp()
        signedIn(grokHome)
        summary(grokHome, "good", F.iso(in: 0))
        F.write(grokHome.appendingPathComponent("sessions/%2Fhome%2Fme/good/usage.json"), ["turns": [
            ["endedAt": F.iso(in: 0), "modelUsage": ["grok-4.7-build": ["inputTokens": 10, "outputTokens": 1]]],
            ["endedAt": "0001-01-01T00:00:00+00:00", "modelUsage": ["grok-4.7-build": ["inputTokens": 500]]],
            ["endedAt": "9999-12-31T23:59:59+00:00", "modelUsage": ["grok-4.7-build": ["inputTokens": 500]]],
        ]])
        for (name, stamp) in [("year1", "0001-01-01T00:00:00+00:00"), ("1970", "1970-01-01T00:00:00Z"), ("far", "2999-01-01T00:00:00Z")] {
            summary(grokHome, name, stamp)
        }
        record = grok()
        XCTAssertEqual(record["totalSessions"] as? Int, 1)
        XCTAssertEqual(record["totalPrompts"] as? Int, 1)
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 11)
        XCTAssertEqual(record["activeDates"] as? [String], [Day.today])
    }

    func testLocalStats() {
        signedIn(grokHome)
        let now = F.iso(in: 0)
        let sessions = grokHome.appendingPathComponent("sessions/%2Fhome%2Fme")
        summary(grokHome, "today-1", now)
        summary(grokHome, "today-2", now)
        summary(grokHome, "old", "2026-01-02T10:00:00Z")
        F.write(sessions.appendingPathComponent("today-1/usage.json"), ["turns": [
            ["endedAt": now, "modelUsage": ["grok-4.7-build": ["inputTokens": 1000, "cachedReadTokens": 800, "outputTokens": 50, "cacheCreationTokens": 0, "totalTokens": 1050]]],
            ["endedAt": now, "modelUsage": ["grok-4.7-build": ["inputTokens": 200, "cachedReadTokens": 100, "outputTokens": 10, "cacheCreationTokens": 5, "totalTokens": 210]]],
        ]])
        F.write(sessions.appendingPathComponent("old/usage.json"), ["turns": [
            ["endedAt": "2026-01-02T10:00:00Z", "modelUsage": ["grok-4.6": ["inputTokens": 500, "cachedReadTokens": 0, "outputTokens": 20, "cacheCreationTokens": 0, "totalTokens": 520]]],
        ]])
        let record = grok()
        XCTAssertEqual(record["hasLocalStats"] as? Bool, true)
        XCTAssertEqual(record["todayPrompts"] as? Int, 2)
        XCTAssertEqual(record["todaySessions"] as? Int, 2)
        XCTAssertEqual(record["totalPrompts"] as? Int, 3)
        XCTAssertEqual(record["totalSessions"] as? Int, 3)
        XCTAssertEqual(record["activeDays"] as? Int, 2)
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 1265)
        XCTAssertEqual(record["todayTokensByModel"] as? [String: Int], ["grok-4.7-build": 1265])
        XCTAssertEqual(((record["recentDays"] as! [JSONObject])[6]["messageCount"] as? Int), 1265)
        let usage = record["modelUsage"] as! [String: [String: Int]]
        XCTAssertEqual(usage["grok-4.6"], ["inputTokens": 500, "outputTokens": 20, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0])
        XCTAssertEqual(usage["grok-4.7-build"], ["inputTokens": 300, "outputTokens": 60, "cacheReadInputTokens": 900, "cacheCreationInputTokens": 5])
    }

    func testForksAndSubagents() {
        signedIn(grokHome)
        let sessions = grokHome.appendingPathComponent("sessions/%2Fhome%2Fme")
        func turn(_ n: Int, _ ago: Double, _ tokens: Int) -> JSONObject {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'.620236893+00:00'"
            let usage: JSONObject = ["inputTokens": tokens, "outputTokens": 10, "cachedReadTokens": 0, "cacheCreationTokens": 0, "reasoningTokens": 5,
                                     "totalTokens": tokens + 10, "modelCalls": 1]
            var t: JSONObject = ["turnNumber": n, "endedAt": f.string(from: Date().addingTimeInterval(-ago)), "turnCount": 1,
                                 "primaryModelId": "grok-build", "modelUsage": ["grok-build": usage]]
            t.merge(usage) { a, _ in a }
            return t
        }
        let first = turn(1, 4, 100), second = turn(2, 3, 200)
        F.write(sessions.appendingPathComponent("source/summary.json"), ["last_active_at": F.iso(in: -3), "session_kind": "headless"])
        F.write(sessions.appendingPathComponent("source/usage.json"), ["turns": [first, second]])
        F.write(sessions.appendingPathComponent("fork/summary.json"), ["last_active_at": F.iso(in: -1), "session_kind": "headless", "parent_session_id": "source"])
        F.write(sessions.appendingPathComponent("fork/usage.json"), ["turns": [first, second, turn(3, 1, 400)]])
        F.write(sessions.appendingPathComponent("child/summary.json"), ["last_active_at": F.iso(in: -2), "session_kind": "subagent"])
        F.write(sessions.appendingPathComponent("child/usage.json"), ["turns": [turn(1, 2, 800)]])
        let record = grok()
        XCTAssertEqual(record["totalSessions"] as? Int, 3)
        XCTAssertEqual(record["totalPrompts"] as? Int, 3)
        XCTAssertEqual(record["todayPrompts"] as? Int, 3)
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 1540)
    }

    func testFirstIssuerInFileOrder() {
        let auth = home.appendingPathComponent("a.json")
        F.writeText(auth, #"{"z-first": {"key": "one"}, "a-second": {"key": "two"}}"#)
        XCTAssertEqual(orderedTopLevelKeys(try! Data(contentsOf: auth)), ["z-first", "a-second"])
        F.writeText(grokHome.appendingPathComponent("auth.json"), #"{"z": {"key": "token-main", "n": {"k": [1, "x,y"]}}, "a": {"key": "token-side"}}"#)
        XCTAssertEqual(GrokCollector.login(grokHome)["key"] as? String, "token-main")
    }
}
