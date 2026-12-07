import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

final class CursorTests: XCTestCase {
    typealias F = CGCDFixture

    final class Calls: @unchecked Sendable {
        let lock = NSLock()
        var methods: [String] = []
        var plan: JSONObject = ["planName": "Pro"]
        var status = 200
        var aggregations = 0
        func add(_ m: String) { lock.lock(); methods.append(m); lock.unlock() }
        func count(_ m: String) -> Int { lock.lock(); defer { lock.unlock() }; return methods.filter { $0 == m }.count }
    }

    let calls = Calls()
    let cycleEnd = Int64((Date().timeIntervalSince1970 + 20 * 86400) * 1000)

    override func setUp() {
        F.sandbox()
        let calls = self.calls, cycleEnd = self.cycleEnd
        calls.methods = []; calls.plan = ["planName": "Pro"]; calls.status = 200
        let base = "aiserver.v1.DashboardService/"
        F.route([
            (base + "GetCurrentPeriodUsage", { request in
                calls.add("period")
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Connect-Protocol-Version"), "1")
                if calls.status != 200 { return (calls.status, [:], Data()) }
                return F.json(["billingCycleEnd": String(cycleEnd),
                               "planUsage": ["totalPercentUsed": 37.5, "autoPercentUsed": 12, "apiPercentUsed": 80],
                               "spendLimitUsage": ["individualLimit": 2000, "individualUsed": "550"]])
            }),
            (base + "GetPlanInfo", { _ in calls.add("plan"); return F.json(["planInfo": calls.plan]) }),
            (base + "GetAggregatedUsageEvents", { request in
                calls.add("agg")
                let body = parseJSON(request.httpBody ?? Data()) as? JSONObject ?? [:]
                let start = Double(str(body["startDate"])) ?? 0
                // Usage only today.
                let isToday = Day.string(Date(timeIntervalSince1970: start / 1000)) == Day.today
                return F.json(["aggregations": isToday ? [["modelIntent": "gpt-5", "inputTokens": "100", "outputTokens": "20",
                                                           "cacheReadTokens": "5", "cacheWriteTokens": 0]] : []])
            }),
        ])
    }

    func signIn(_ claims: JSONObject = [:]) -> String {
        var c: JSONObject = ["sub": "user-1", "email": "me@example.com", "exp": Date().timeIntervalSince1970 + 3600]
        c.merge(claims) { _, new in new }
        let token = F.jwt(c)
        F.write(Paths.home.appendingPathComponent(".cursor/auth.json"), ["accessToken": token])
        return token
    }

    func cursor(force: Bool = true) -> JSONObject { F.collect(CursorCollector(), force: force) }

    func testUnused() {
        var record = cursor()
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertEqual(record["scope"] as? String, "account")
        XCTAssertEqual(record["hasPromptStats"] as? Bool, false)
        // The editor installed but signed in nowhere waits for a sign-in.
        try! FileManager.default.createDirectory(at: Paths.libraryAppSupport.appendingPathComponent("Cursor"), withIntermediateDirectories: true)
        record = cursor()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")
    }

    func testLimitsAndTokens() {
        _ = signIn()
        let record = cursor()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "Pro")
        XCTAssertEqual(record["accountName"] as? String, "me@example.com")
        let limits = F.limits(record)
        XCTAssertEqual(limits.map { str($0["label"]) }, ["Included total", "Auto models", "Named models", "On-demand $5.50 / $20.00"])
        XCTAssertEqual(limits.map { str($0["title"]) }, ["Monthly", "Auto models Monthly", "Named models Monthly", "On-demand $5.50 / $20.00 Monthly"])
        XCTAssertEqual(F.percent(record, 0), 0.375, accuracy: 1e-9)
        XCTAssertEqual(F.percent(record, 3), 0.275, accuracy: 1e-9)
        XCTAssertEqual(limits[0]["resetsAt"] as? String, ISOTime.string(Date(timeIntervalSince1970: Double(cycleEnd) / 1000)))
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 125)
        XCTAssertEqual(record["modelUsage"] as? [String: [String: Int]],
                       ["gpt-5": ["inputTokens": 100, "outputTokens": 20, "cacheReadInputTokens": 5, "cacheCreationInputTokens": 0]])
        XCTAssertEqual((record["recentDays"] as! [JSONObject]).count, 7)
        XCTAssertEqual(record["activeDates"] as? [String], [Day.today])
        XCTAssertEqual(calls.count("agg"), 7)

        // Within the probe interval the kept answer stands, and the token
        // scan is reused: no requests.
        calls.methods = []
        let again = cursor(force: false)
        XCTAssertEqual(calls.methods, [])
        XCTAssertEqual(again["todayTotalTokens"] as? Int, 125)
        XCTAssertEqual(F.limits(again).count, 4)
    }

    func testWeeklyPlan() {
        _ = signIn()
        let resets = Int(Date().timeIntervalSince1970) + 3 * 86400
        calls.plan = ["planName": "Ultra", "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_WEEKLY", "includedUsageResetsAt": String(resets)]
        let limits = F.limits(cursor())
        XCTAssertEqual(limits.map { str($0["title"]) }, ["Weekly", "Auto models Weekly", "Named models Weekly", "On-demand $5.50 / $20.00 Monthly"])
        XCTAssertEqual(limits[0]["resetsAt"] as? String, ISOTime.string(Date(timeIntervalSince1970: Double(resets))))
    }

    func testRefusedAndUnreachable() {
        _ = signIn()
        _ = cursor()
        calls.status = 401
        var record = cursor()
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(F.limits(record).count, 4)
        XCTAssertTrue((record["authHelpText"] as! String).hasSuffix("Showing the last known limits."))
        // The week of tokens already on disk is carried.
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 125)

        HTTP.stub = { _ throws(HttpError) in throw HttpError(transport: true) }
        record = cursor()
        XCTAssertEqual(record["retryAdvised"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
    }

    func testLapsedAndUntrustedEndpoint() {
        _ = signIn(["exp": Date().timeIntervalSince1970 - 60])
        var record = cursor()
        XCTAssertEqual(record["usageStatusText"] as? String, "Limits paused")
        XCTAssertEqual(calls.methods, [])

        _ = signIn()
        setenv("CURSOR_API_ENDPOINT", "http://example.com", 1)
        record = cursor()
        XCTAssertEqual(record["usageStatusText"] as? String, "Cursor limits unavailable")
        XCTAssertEqual(calls.methods, [])
    }

    func testEditorAndKeychainSignIns() {
        // The editor's state database, read-only, names the account.
        let token = F.jwt(["sub": "ide-user", "exp": Date().timeIntervalSince1970 + 3600])
        let db = Paths.libraryAppSupport.appendingPathComponent("Cursor/User/globalStorage/state.vscdb")
        F.sqlite(db, """
            CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);
            INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(token)');
            INSERT INTO ItemTable VALUES ('cursorAuth/cachedEmail', 'ide@example.com');
            """)
        XCTAssertEqual(CursorAuth.token(), token)
        XCTAssertEqual(CursorAuth.accountName(token), "ide@example.com")
        XCTAssertEqual(cursor()["accountName"] as? String, "ide@example.com")

        // The CLI's Keychain item wins over the editor while it hasn't lapsed.
        let cli = F.jwt(["sub": "cli-user", "exp": Date().timeIntervalSince1970 + 3600])
        CursorAuth.keychain = { $0 == "cursor-access-token" ? cli : nil }
        XCTAssertEqual(CursorAuth.token(), cli)
        // A lapsed CLI token gives way to the editor's.
        let lapsed = F.jwt(["sub": "cli-user", "exp": Date().timeIntervalSince1970 - 10])
        CursorAuth.keychain = { $0 == "cursor-access-token" ? lapsed : nil }
        XCTAssertEqual(CursorAuth.token(), token)

        // CURSOR_API_KEY: only the token traded for this key.
        setenv("CURSOR_API_KEY", "key-1", 1)
        CursorAuth.keychain = { $0 == "cursor-access-token" ? cli : ($0 == "cursor-api-key" ? "key-2" : nil) }
        XCTAssertEqual(CursorAuth.token(), "")
        CursorAuth.keychain = { $0 == "cursor-access-token" ? cli : ($0 == "cursor-api-key" ? "key-1" : nil) }
        XCTAssertEqual(CursorAuth.token(), cli)
        unsetenv("CURSOR_API_KEY")

        setenv("CURSOR_AUTH_TOKEN", "bearer", 1)
        XCTAssertEqual(CursorAuth.token(), "bearer")
    }

    func testCarriedStatsMoveToNewWeek() {
        let key = "user-x"
        let yesterday = Day.string(Date().addingTimeInterval(-86400))
        let old = Day.string(Date().addingTimeInterval(-10 * 86400))
        F.write(CursorCollector.statsCache(key), [
            "schemaVersion": 2, "scanDate": yesterday, "scannedAtMs": 0,
            "stats": ["todayTotalTokens": 9, "modelUsage": ["m": ["inputTokens": 99]],
                      "days": [[old, ["m": ["inputTokens": 90, "outputTokens": 0, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0]]],
                               [yesterday, ["m": ["inputTokens": 9, "outputTokens": 0, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0]]]]],
        ])
        let stats = CursorCollector.carriedStats(key, Date())
        XCTAssertEqual(stats["todayTotalTokens"] as? Int, 0)
        XCTAssertEqual(stats["activeDates"] as? [String], [yesterday])
        XCTAssertEqual((stats["modelUsage"] as? [String: [String: Int]])?["m"]?["inputTokens"], 9)
    }
}

final class GrokBotTests: XCTestCase {
    typealias F = CGCDFixture

    final class Answer: @unchecked Sendable { var body: JSONObject = [:]; var status = 200; var calls = 0 }
    let answer = Answer()

    override func setUp() {
        F.sandbox()
        let answer = self.answer
        F.route([("aiserver.v1.DashboardService/GetSandUsageStatus", { _ in
            answer.calls += 1
            return answer.status == 200 ? F.json(answer.body) : (answer.status, [:], Data())
        })])
    }

    func grokbot(force: Bool = true) -> JSONObject { F.collect(GrokBotCollector(), force: force) }

    func testNoSignInIsUnused() {
        XCTAssertEqual(grokbot()["ready"] as? Bool, false)
        XCTAssertEqual(answer.calls, 0)
    }

    func testWeekly() {
        let token = F.jwt(["sub": "u", "email": "bot@example.com", "exp": Date().timeIntervalSince1970 + 3600])
        setenv("CURSOR_AUTH_TOKEN", token, 1)
        let resets = F.iso(in: 4 * 86400)
        answer.body = ["hasNonZeroIncludedLimit": true, "usagePercent": 25.5, "nextResetTimestampUtc": resets, "grokPlanLabel": "SuperGrok Heavy"]
        var record = grokbot()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "SuperGrok Heavy")
        XCTAssertEqual(F.limits(record)[0]["label"] as? String, "Weekly")
        XCTAssertEqual(F.percent(record), 0.255, accuracy: 1e-9)
        // accountName only from the token's claims: CURSOR_AUTH_TOKEN skips the
        // editor lookup, but the JWT names it.
        XCTAssertEqual(record["accountName"] as? String, "bot@example.com")
        XCTAssertEqual(record["hasPromptStats"] as? Bool, false)

        answer.status = 500
        record = grokbot()
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertTrue((record["authHelpText"] as! String).contains("status 500"))

        // No allowance on the account: unused.
        F.sandbox(); setUp()
        setenv("CURSOR_AUTH_TOKEN", token, 1)
        answer.status = 200
        answer.calls = 0
        answer.body = ["usagePercent": 0]
        record = grokbot()
        XCTAssertEqual(record["ready"] as? Bool, false)
        // ...and that answer stands for the probe interval too.
        _ = grokbot(force: false)
        XCTAssertEqual(answer.calls, 1)
    }

    func testFailureWithNothingKeptStaysUnused() {
        setenv("CURSOR_AUTH_TOKEN", "opaque", 1)
        answer.status = 403
        let record = grokbot()
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
    }
}
