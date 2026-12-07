import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

final class CodexTests: XCTestCase {
    var root: URL!
    var home: URL { root.appendingPathComponent("home") }
    var codexHome: URL { home.appendingPathComponent(".codex") }
    var savedPath = ""

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-codex-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: codexHome.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: home.appendingPathComponent("bin"), withIntermediateDirectories: true)
        setenv("HOME", home.path, 1)
        setenv("AGENTBAR_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("AGENTBAR_CACHE_DIR", root.appendingPathComponent("cache").path, 1)
        setenv("AGENTBAR_CONFIG_DIR", root.appendingPathComponent("config").path, 1)
        setenv("AGENTBAR_CODEX_SYSTEM_CONFIG", root.appendingPathComponent("etc-codex.toml").path, 1)
        unsetenv("CODEX_HOME")
        unsetenv("CODEX_ACCESS_TOKEN")
        savedPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        // Only the fake codex is on PATH (Shell.searchPath adds HOME-relative
        // and system dirs, none of which hold a codex under a temp HOME).
        setenv("PATH", home.appendingPathComponent("bin").path + ":/usr/bin:/bin", 1)
    }

    override func tearDown() {
        setenv("PATH", savedPath, 1)
        unsetenv("AGENTBAR_CODEX_SYSTEM_CONFIG")
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Parsing the app-server's answer

    func testLegacyRateLimits() {
        let now = Int(Date().timeIntervalSince1970)
        let probe = CodexCollector.parseRateLimits(["id": 2, "result": ["rateLimits": [
            "planType": "pro",
            "primary": ["usedPercent": 40, "windowDurationMins": 300, "resetsAt": now + 3600],
            "secondary": ["usedPercent": 70.5, "windowDurationMins": 10080, "resetsAt": now + 86400],
        ]]])
        XCTAssertTrue(probe.ok)
        XCTAssertEqual(probe.tierLabel, "Pro 200")
        XCTAssertEqual(probe.limits.map { $0["label"] as? String }, ["5h window", "Weekly (7-day)"])
        XCTAssertEqual(probe.limits.map { $0["percent"] as? Double }, [0.4, 0.705])
        XCTAssertNil(probe.limits[0]["title"])
        XCTAssertEqual(ISOTime.parse(probe.limits[0]["resetsAt"] as! String)?.timeIntervalSince1970, Double(now + 3600))
    }

    func testBucketsModelLimitsSpendCapAndCredits() {
        let result: JSONObject = [
            "rateLimits": ["primary": ["usedPercent": 1]],
            "rateLimitsByLimitId": [
                "gpt-5-codex-spark": ["limitName": "GPT-5 Spark", "primary": ["usedPercent": 25, "windowDurationMins": 300],
                                      "secondary": ["usedPercent": 50, "windowDurationMins": 10080]],
                "codex": ["planType": "team", "primary": ["usedPercent": 10, "windowDurationMins": 45],
                          "secondary": ["usedPercent": true, "windowDurationMins": 10080],
                          "individualLimit": ["limit": 200, "used": 50, "resetsAt": 1_900_000_000]],
            ],
            "rateLimitResetCredits": ["credits": [
                ["status": "available", "expiresAt": 1_900_000_000], ["status": "available", "expiresAt": 1_800_000_000],
                ["status": "used", "expiresAt": 1_700_000_000], "junk",
            ]],
        ]
        let probe = CodexCollector.parseRateLimits(["id": 2, "result": result])
        XCTAssertEqual(probe.tierLabel, "Business")
        XCTAssertEqual(probe.limits.map { $0["label"] as? String }, ["45m window", "5h window", "Weekly (7-day)", "Spend limit"])
        XCTAssertEqual(probe.limits.map { $0["title"] as? String }, [nil, "GPT-5 Spark Session", "GPT-5 Spark Weekly", "Spend limit"])
        XCTAssertEqual(probe.limits.last?["percent"] as? Double, 0.25)
        XCTAssertEqual(probe.resetCredits?["available"] as? Int, 2)
        XCTAssertEqual(ISOTime.parse(str(probe.resetCredits?["nextExpiresAt"]))?.timeIntervalSince1970, 1_800_000_000)
    }

    func testSpendCapAloneAndZeroCap() {
        let probe = CodexCollector.parseRateLimits(["result": ["rateLimits": ["individualLimit": ["limit": 0, "used": 0, "remainingPercent": 80]]]])
        XCTAssertTrue(probe.ok)
        XCTAssertEqual(probe.limits.count, 1)
        XCTAssertEqual(probe.limits[0]["percent"] as! Double, 0.2, accuracy: 1e-9)
        XCTAssertEqual(probe.tierLabel, "")
    }

    func testPlanFallsBackToAccountRead() {
        let probe = CodexCollector.parseRateLimits(["result": ["rateLimits": ["primary": ["usedPercent": 5]]]]) {
            CodexCollector.accountPlan(["result": ["account": ["planType": "self_serve_business_prolite"]]])
        }
        XCTAssertEqual(probe.tierLabel, "Business Premium")
        XCTAssertEqual(probe.limits.first?["label"] as? String, "Limit")
        XCTAssertEqual(CodexCollector.planName("brand_new_plan"), "brand new plan")
    }

    func testErrorsAndEmptyAnswers() {
        let auth = CodexCollector.parseRateLimits(["error": ["code": -32603, "message": "not authenticated"]])
        XCTAssertFalse(auth.ok)
        XCTAssertEqual(auth.usageStatusText, Status.waitingForAuth)
        let backend = CodexCollector.parseRateLimits(["error": ["message": "failed to fetch codex rate limits"]])
        XCTAssertEqual(backend.usageStatusText, "Codex limits unavailable")
        XCTAssertEqual(backend.authHelpText, "failed to fetch codex rate limits")
        let empty = CodexCollector.parseRateLimits(["result": ["rateLimits": NSNull(), "rateLimitsByLimitId": [:]]])
        XCTAssertFalse(empty.ok)
        XCTAssertEqual(empty.authHelpText, "Codex's app-server answered without its rate limits.")
    }

    // MARK: - Against a fake app-server

    /// A fake JWT naming a workspace user: no real credential.
    func signIn(_ dir: URL, user: String = "user-test", email: String = "me@example.com") {
        let claims = try! JSONSerialization.data(withJSONObject: ["email": email, "https://api.openai.com/auth": ["chatgpt_user_id": user]])
        let b64 = claims.base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let auth: JSONObject = ["tokens": ["account_id": "ws-test", "id_token": "e30.\(b64).sig", "access_token": "fake"]]
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: auth).write(to: dir.appendingPathComponent("auth.json"))
    }

    /// A stand-in `codex` speaking the app-server's JSON-RPC on stdio. Every
    /// start appends a line to HOME/codex-starts; `limits` is the
    /// account/rateLimits/read reply line, or a shell action.
    func fakeCodex(limits: String) {
        let script = """
        #!/bin/sh
        echo "start $CODEX_HOME" >> "$HOME/codex-starts"
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialize"'*) printf '%s\\n' '{"method":"notice","params":{}}{"id":1,"result":{}}' '{"id":1,"result":{}}' ;;
            *'"method":"account/rateLimits/read"'*) \(limits) ;;
            *'"method":"account/read"'*) printf '%s\\n' '{"id":3,"result":{"account":{"planType":"plus"}}}' ;;
          esac
        done
        """
        let url = home.appendingPathComponent("bin/codex")
        try! script.write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
    }

    var starts: Int {
        ((try? String(contentsOf: home.appendingPathComponent("codex-starts"), encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    func collect(force: Bool = false) -> JSONObject {
        let data = blocking { encodeRecord(await CodexCollector().collect(CollectOptions(force: force))) }
        return parseJSON(data) as? JSONObject ?? [:]
    }

    func testCollectsLimitsAndReusesRecentProbe() {
        signIn(codexHome)
        fakeCodex(limits: #"printf '%s\n' '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":40,"windowDurationMins":300,"resetsAt":1900000000}}}}'"#)
        let record = collect()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "Plus", "the plan comes from account/read when the limits name none")
        XCTAssertEqual((record["limits"] as? [JSONObject])?.first?["percent"] as? Double, 0.4)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertEqual(record["limitsStale"] as? Bool, false)
        XCTAssertEqual(record["accountName"] as? String, "me@example.com")
        XCTAssertEqual(starts, 1)
        // A probe moments ago stands in for another.
        let again = collect()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(again["tierLabel"] as? String, "Plus")
        XCTAssertEqual((again["limits"] as? [JSONObject])?.count, 1)

        // A failed probe keeps the last good limits, stale.
        fakeCodex(limits: #"echo "error sending request for url (https://chatgpt.com/backend-api/wham/usage)" >&2; exit 1"#)
        let failed = collect(force: true)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(failed["limitsStale"] as? Bool, true)
        XCTAssertEqual((failed["limits"] as? [JSONObject])?.count, 1)
        XCTAssertEqual(failed["usageStatusText"] as? String, "")
        XCTAssertEqual(failed["retryAdvised"] as? Bool, true, "a server that couldn't reach OpenAI is worth retrying")
        XCTAssertTrue(str(failed["authHelpText"]).hasPrefix("codex app-server exited: error sending request"))
    }

    func testSilentExitAsksForLogin() {
        signIn(codexHome)
        fakeCodex(limits: "exit 0")
        let record = collect()
        XCTAssertEqual(record["usageStatusText"] as? String, "Codex limits unavailable")
        XCTAssertEqual(record["authHelpText"] as? String, CodexCollector.authHelp)
        XCTAssertNil(record["retryAdvised"])
    }

    func testWaitingForAuthWithoutStartingTheServer() {
        fakeCodex(limits: "exit 0")
        let record = collect()
        XCTAssertEqual(record["usageStatusText"] as? String, Status.waitingForAuth)
        XCTAssertEqual(starts, 0)
    }

    func testAPIKeyLoginHasNoLimits() {
        try! JSONSerialization.data(withJSONObject: ["auth_mode": "apikey", "OPENAI_API_KEY": "sk-fake"])
            .write(to: codexHome.appendingPathComponent("auth.json"))
        fakeCodex(limits: "exit 0")
        let record = collect()
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(record["authHelpText"] as? String, CodexCollector.apiKeyHelp)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertEqual((record["limits"] as? [JSONObject])?.count, 0)
    }

    func testRegisteredAccountsEachAskTheirOwnHome() {
        let side = root.appendingPathComponent("accounts/side")
        signIn(codexHome)
        signIn(side, user: "user-side", email: "side@example.com")
        fakeCodex(limits: #"case "$CODEX_HOME" in *side) u=91;; *) u=40;; esac; printf '{"id":2,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":%s}}}}\n' "$u""#)
        try! FileManager.default.createDirectory(at: Paths.accountsDir, withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: ["active": "main", "accounts": [
            ["id": "main", "label": "Main", "home": codexHome.path, "primary": true],
            ["id": "side", "label": "Side", "home": side.path, "primary": false],
        ]]).write(to: Accounts.registryURL("codex"))
        let record = collect()
        let accounts = record["accounts"] as? [JSONObject] ?? []
        XCTAssertEqual(accounts.map { str($0["id"]) }, ["main", "side"])
        XCTAssertEqual(accounts.map { (($0["limits"] as? [JSONObject])?.first?["percent"] as? Double) ?? -1 }, [0.4, 0.91])
        XCTAssertEqual(accounts.map { str($0["email"]) }, ["me@example.com", "side@example.com"])
        XCTAssertEqual((record["limits"] as? [JSONObject])?.first?["percent"] as? Double, 0.4)
        XCTAssertNotNil(record["accountSwitch"])
    }

    func testUnusedMachinePrintsEmptyRecord() {
        try! FileManager.default.removeItem(at: codexHome)
        let record = collect()
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
    }

    func testLocalStatsCountNativeRollouts() {
        signIn(codexHome)
        fakeCodex(limits: "exit 0")
        let stamp = ISOTime.string(Date())
        let lines: [JSONObject] = [
            ["timestamp": stamp, "type": "session_meta", "payload": ["model_provider": "openai", "id": "t1", "source": "cli"]],
            ["timestamp": stamp, "type": "turn_context", "payload": ["model": "gpt-5-codex"]],
            ["timestamp": stamp, "type": "event_msg", "payload": ["type": "user_message", "message": "hi"]],
            ["timestamp": stamp, "type": "event_msg", "payload": ["type": "token_count", "info": [
                "last_token_usage": ["input_tokens": 100, "output_tokens": 10], "total_token_usage": ["input_tokens": 100]]]],
        ]
        let text = lines.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n" }.joined()
        try! text.write(to: codexHome.appendingPathComponent("sessions/rollout-1.jsonl"), atomically: true, encoding: .utf8)
        let record = collect(force: true)
        XCTAssertEqual(record["totalSessions"] as? Int, 1)
        XCTAssertEqual(record["todayPrompts"] as? Int, 1)
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 110)
        XCTAssertEqual(record["ready"] as? Bool, true)
    }
}
