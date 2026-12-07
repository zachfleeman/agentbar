import Foundation
import XCTest
@testable import AgentBarCollectors
import AgentBarCore

final class ZaiTests: XCTestCase {
    var sb: GatewaySandbox!
    let c = ZaiCollector()
    let global = "api.z.ai/api/monitor/usage/quota/limit"
    let china = "open.bigmodel.cn/api/monitor/usage/quota/limit"

    override func setUp() { sb = GatewaySandbox() }
    override func tearDown() { sb.tearDown() }

    static let resetMs = Int64((Date().timeIntervalSince1970 + 3600) * 1000)

    static var plan: JSONObject { ["code": 200, "success": true, "data": ["level": "PRO", "limits": [
        ["type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 40, "nextResetTime": resetMs],
        ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "percentage": 10.5],
        ["type": "CREDIT_LIMIT", "unit": 9, "number": 9, "percentage": 99],
        ["type": "TIME_LIMIT", "unit": 3, "number": 5, "percentage": 50],
        ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "percentage": "12"],
    ]]] }

    func testUnusedMachine() async {
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, false)
        XCTAssertEqual(sb.stub.count, 0)
    }

    func testConfigKeyOnChinaHostWithRawToken() async {
        sb.writeAgentConfig("zai", ["apiKey": "zk-config", "platform": "ZHIPU"])
        sb.stub.answer(china, 200, Self.plan)
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["tierLabel"] as? String, "Pro")
        XCTAssertEqual(limitLabels(r), ["Session (5-hour)", "Weekly (7-day)"])
        XCTAssertEqual(limitPercents(r)[0], 0.4, accuracy: 1e-9)
        XCTAssertEqual(limitPercents(r)[1], 0.105, accuracy: 1e-9)
        let reset = ISOTime.parse(str(obj(arr(r["limits"])[0])["resetsAt"]))!
        XCTAssertEqual(reset.timeIntervalSince1970, Double(Self.resetMs) / 1000, accuracy: 1)
        XCTAssertEqual(obj(arr(r["limits"])[1])["resetsAt"] as? String, "")
        // The raw token, no Bearer prefix, to the platform's own host only.
        XCTAssertEqual(sb.stub.seen.map(GatewayStub.auth), ["zk-config"])
        XCTAssertEqual(sb.stub.requests(global).count, 0)
        XCTAssertEqual(r["limitsStale"] as? Bool, false)
        XCTAssertGreaterThan(r["limitsFetchedAt"] as? Int ?? 0, 0)
    }

    func testNoCodingPlanIsRecheckedHourly() async {
        setenv("ZAI_API_KEY", "zk-payg", 1)
        sb.stub.answer(global, 200, ["code": 500, "success": false, "msg": "This account has no Coding Plan"])
        var r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(limitLabels(r), [])
        XCTAssertEqual(r["usageStatusText"] as? String, "")
        XCTAssertEqual(r["authHelpText"] as? String, "")
        XCTAssertEqual(sb.stub.count, 1)

        r = await sb.collect(c, force: false)
        XCTAssertEqual(sb.stub.count, 1, "a no-plan answer stands in for an hour")
        // A failed recheck of a key that had no plan is no news.
        sb.stub.answer(global, 500, ["error": "x"])
        r = await sb.collect(c, force: true)
        XCTAssertEqual(sb.stub.count, 2)
        XCTAssertEqual(r["usageStatusText"] as? String, "")
    }

    func testAuthCodeInBodyAndKeptLimits() async {
        setenv("ZAI_API_KEY", "zk-main", 1)
        sb.stub.answer(global, 200, Self.plan)
        _ = await sb.collect(c)

        sb.stub.down(global)
        var r = await sb.collect(c)
        XCTAssertEqual(limitLabels(r), ["Session (5-hour)", "Weekly (7-day)"])
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(r["retryAdvised"] as? Bool, true)
        XCTAssertEqual(r["tierLabel"] as? String, "Pro")
        XCTAssertEqual(r["usageStatusText"] as? String, "")

        sb.stub.answer(global, 200, ["code": 1001, "msg": "Header missing token"])
        r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(r["authHelpText"] as? String, ZaiCollector.authHelpBadKey)
    }

    func testUnreachableWithNothingKept() async {
        setenv("ZAI_API_KEY", "zk-new", 1)
        sb.stub.answer(global, 200, ["data": ["limits": []]])
        let r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Z.ai limits unavailable")
        XCTAssertEqual(r["authHelpText"] as? String, "Z.ai's monitor endpoint returned no limits. Local stats are still shown.")
    }

    func testCredentialChain() {
        // omp's .env, with export and quotes.
        sb.writeText(".omp/agent/.env", "# comment\nexport ZHIPUAI_API_KEY='zk-env-file'\n")
        var (key, platform) = ZaiCollector.credentials()
        XCTAssertEqual(key, "zk-env-file")
        XCTAssertEqual(platform, "zhipu")
        // A live env var outranks the file; the config's platform outranks the default.
        sb.writeAgentConfig("zai", ["platform": "bogus"])
        setenv("ZAI_API_KEY", "zk-live", 1)
        (key, platform) = ZaiCollector.credentials()
        XCTAssertEqual(key, "zk-live")
        XCTAssertEqual(platform, "zai")
        unsetenv("ZAI_API_KEY")
        try? FileManager.default.removeItem(at: sb.home.appendingPathComponent(".omp/agent/.env"))
        // (A config platform, even an unknown one, outranks a stored key's
        // own and then reads as zai; drop it so the key's own region shows.)
        try? FileManager.default.removeItem(at: Paths.agentConfigDir.appendingPathComponent("zai.json"))
        // pi's auth.json: a `!command` is pi's alone.
        sb.writeJSON(".pi/agent/auth.json", ["zai": ["key": "!pass zai"], "zhipu": ["key": "zk-pi"]])
        (key, platform) = ZaiCollector.credentials()
        XCTAssertEqual(key, "zk-pi")
        XCTAssertEqual(platform, "zhipu")
    }

    func testRoutedGLMUsageWaitsForAuth() async {
        sb.mcodeConfig("custom_provider:\n  glm:\n    options:\n      baseURL: \"https://api.z.ai/api/anthropic\"\n")
        let now = GatewaySandbox.nowISO
        sb.mcodeSession("s", [
            ["message": ["role": "user"], "timestamp": now],
            ["message": ["role": "assistant", "provider": "custom_provider:glm", "model": "glm-4.6",
                         "usage": ["totalTokens": 500, "cacheRead": 100]], "timestamp": now],
        ])
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["hasLocalStats"] as? Bool, true)
        XCTAssertEqual(r["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(obj(obj(r["modelUsage"])["glm-4.6"])["inputTokens"] as? Int, 400)
        XCTAssertEqual(r["totalPrompts"] as? Int, 1)
    }
}
