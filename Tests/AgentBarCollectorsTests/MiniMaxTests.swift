import Foundation
import XCTest
@testable import AgentBarCollectors
import AgentBarCore

final class MiniMaxTests: XCTestCase {
    var sb: GatewaySandbox!
    let c = MiniMaxCollector()
    let globalQuota = "api.minimax.io/v1/token_plan/remains"
    let cnQuota = "api.minimaxi.com/v1/token_plan/remains"

    override func setUp() { sb = GatewaySandbox() }
    override func tearDown() { sb.tearDown() }

    static let endMs = Int64((Date().timeIntervalSince1970 + 7200) * 1000)

    static var quota: JSONObject { ["base_resp": ["status_code": 0, "status_msg": "success"], "model_remains": [
        ["model_name": "video-01", "current_interval_remaining_percent": 1],
        // Not in the plan: both windows unlimited with nothing allotted.
        ["model_name": "general", "current_interval_total_count": 0, "current_weekly_total_count": 0,
         "current_interval_status": 3, "current_weekly_status": 3],
        ["model_name": "MiniMax-M2", "current_interval_remaining_percent": 80, "end_time": endMs,
         "current_weekly_remaining_percent": 50, "current_weekly_status": 2, "weekly_remains_time": 3_600_000],
    ]] }

    func testUnusedMachine() async {
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, false)
        XCTAssertEqual(sb.stub.count, 0)
    }

    func testMmxOAuthOnChinaRegionAndWindows() async {
        sb.writeJSON(".mmx/config.json", ["oauth": ["access_token": "mm-oauth", "region": "cn"]])
        sb.stub.answer(cnQuota, 200, Self.quota)
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["tierLabel"] as? String, "Token Plan")
        XCTAssertEqual(limitLabels(r), ["Session (5-hour)", "Weekly (7-day)"])
        XCTAssertEqual(limitPercents(r)[0], 0.2, accuracy: 1e-9)
        // MiniMax's exhausted status outranks its percentage.
        XCTAssertEqual(limitPercents(r)[1], 1.0, accuracy: 1e-9)
        let session = ISOTime.parse(str(obj(arr(r["limits"])[0])["resetsAt"]))!
        XCTAssertEqual(session.timeIntervalSince1970, Double(Self.endMs) / 1000, accuracy: 1)
        let weekly = ISOTime.parse(str(obj(arr(r["limits"])[1])["resetsAt"]))!
        XCTAssertEqual(weekly.timeIntervalSinceNow, 3600, accuracy: 30)
        XCTAssertEqual(sb.stub.seen.map(GatewayStub.auth), ["Bearer mm-oauth"])
    }

    func testBaseRespAuthCodeAndKeptLimits() async {
        setenv("MINIMAX_API_KEY", "mm-env", 1)
        sb.stub.answer(globalQuota, 200, Self.quota)
        _ = await sb.collect(c)
        sb.stub.answer(globalQuota, 200, ["base_resp": ["status_code": 1004, "status_msg": "login fail"]])
        var r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(limitLabels(r).count, 2)

        // A redirect is refused, never followed with the key.
        sb.stub.answer(globalQuota, 302, Data())
        r = await sb.collect(c)
        XCTAssertEqual(r["authHelpText"] as? String, "MiniMax's quota endpoint redirected elsewhere; the key was not sent on.")
        XCTAssertEqual(r["usageStatusText"] as? String, "")
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
    }

    func testUntrustedBaseURLNeverGetsTheKey() async {
        setenv("MINIMAX_API_KEY", "mm-env", 1)
        setenv("MINIMAX_BASE_URL", "http://example.com", 1)
        let r = await sb.collect(c)
        XCTAssertEqual(sb.stub.count, 0)
        XCTAssertEqual(r["usageStatusText"] as? String, "MiniMax limits unavailable")
        XCTAssertTrue(str(r["authHelpText"]).contains("the key was not sent"))
    }

    func testSavedKeysPickTheirRegionsHost() {
        sb.writeJSON(".local/share/opencode/auth.json", ["openrouter": ["key": "sk-gateway"], "minimax-cn-coding-plan": ["apiKey": "mm-cn"]])
        var (key, host) = MiniMaxCollector.credentials()
        XCTAssertEqual(key, "mm-cn")
        XCTAssertEqual(host, "https://api.minimaxi.com")
        // mmx's YAML config of older releases.
        sb.writeText(".mmx/config.yaml", "region: cn\napi_key: 'mm-yaml'\n")
        (key, host) = MiniMaxCollector.credentials()
        XCTAssertEqual(key, "mm-yaml")
        XCTAssertEqual(host, "https://api.minimax.io")
        setenv("MINIMAX_REGION", "cn", 1)
        (key, host) = MiniMaxCollector.credentials()
        XCTAssertEqual(host, "https://api.minimaxi.com")
    }

    func testMiniMaxCodeSessionsAndRoutes() async {
        sb.mcodeConfig("""
        # MiniMax Code
        custom_provider:
          zai:
            options:
              baseURL: https://api.z.ai/api/anthropic
          mine:
            options:
              baseURL: 'https://api.minimax.io/anthropic'
        """)
        let now = GatewaySandbox.nowISO
        sb.mcodeSession("s1", [
            ["message": ["role": "user", "timestamp": now]],
            // No provider: from before third-party routes, MiniMax's.
            ["message": ["role": "assistant", "timestamp": now, "model": "MiniMax-M2", "usage": ["input": 100, "output": 50, "cacheWrite": 10]]],
            ["message": ["role": "user", "timestamp": now]],
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:zai", "model": "glm-4.6", "usage": ["input": 1, "output": 1]]],
            ["message": ["role": "user", "timestamp": now]],
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:mine", "model": "MiniMax-M2", "usage": ["input": 5, "output": 5]]],
            "not an object",
            ["message": ["role": "assistant", "timestamp": "1999-01-01T00:00:00Z", "model": "MiniMax-M2", "usage": ["input": 1000]]],
            // An unanswered prompt stays with the session's last route.
            ["message": ["role": "user", "timestamp": now]],
        ])
        let (rows, complete) = MiniMaxCode.scan(owner: "minimax")
        XCTAssertTrue(complete)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.prompts }, 3)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.totalTokens }, 170)
        let zai = MiniMaxCode.scan(owner: "zai").rows
        XCTAssertEqual(zai.reduce(0) { $0 + $1.prompts }, 1)
        XCTAssertEqual(zai.reduce(0) { $0 + $1.totalTokens }, 2)

        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(r["totalPrompts"] as? Int, 3)
        XCTAssertEqual(r["todaySessions"] as? Int, 1)
        XCTAssertEqual(obj(obj(r["modelUsage"])["MiniMax-M2"])["cacheCreationInputTokens"] as? Int, 10)
        XCTAssertNil(r["spend"])
    }

    func testYamlBlocksAndRouteOwner() {
        let parsed = MiniMaxCode.yamlBlocks("""
        a:
          b: "x"   # note
          c:
            d: 1
        - list item
        e: f
        url:http://nope
        """)
        XCTAssertEqual(obj(parsed["a"])["b"] as? String, "x")
        XCTAssertEqual(obj(obj(parsed["a"])["c"])["d"] as? String, "1")
        XCTAssertEqual(parsed["e"] as? String, "f")
        XCTAssertNil(parsed["url"])
        let routes = ["box": "local", "gw": "", "z": "zai"]
        XCTAssertEqual(MiniMaxCode.routeOwner(nil, routes), "minimax")
        XCTAssertEqual(MiniMaxCode.routeOwner("minimax_oauth", routes), "minimax")
        XCTAssertEqual(MiniMaxCode.routeOwner("custom_provider:z", routes), "zai")
        XCTAssertNil(MiniMaxCode.routeOwner("custom_provider:gw", routes))
        XCTAssertNil(MiniMaxCode.routeOwner("custom_provider:gone", routes))
        XCTAssertNil(MiniMaxCode.routeOwner("anthropic", routes))
        XCTAssertEqual(MiniMaxCode.routeOwner("custom_provider:box", routes, model: "qwen3:cloud"), "ollama")
        XCTAssertEqual(MiniMaxCode.routeOwner("custom_provider:box", routes, model: "qwen3"), "local")
    }
}
