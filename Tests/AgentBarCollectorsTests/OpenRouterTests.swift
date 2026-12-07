import Foundation
import XCTest
@testable import AgentBarCollectors
import AgentBarCore

final class OpenRouterTests: XCTestCase {
    var sb: GatewaySandbox!
    let c = OpenRouterCollector()
    let keyPath = "openrouter.ai/api/v1/key"
    let creditsPath = "openrouter.ai/api/v1/credits"
    let activityPath = "openrouter.ai/api/v1/activity"

    override func setUp() { sb = GatewaySandbox() }
    override func tearDown() { sb.tearDown() }

    func testUnusedMachineIsNotReadyAndAsksNothing() async {
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, false)
        XCTAssertEqual(r["hasLocalStats"] as? Bool, false)
        XCTAssertNil(r["balance"])
        XCTAssertEqual(sb.stub.count, 0)
    }

    func testInferenceKeyMeterAndCreditsRefusalBackOff() async {
        setenv("OPENROUTER_API_KEY", "sk-or-inference", 1)
        sb.stub.answer(keyPath, 200, ["data": ["limit": 10, "limit_remaining": 2.5, "limit_reset": "Monthly"]])
        sb.stub.answer(creditsPath, 403, ["error": ["message": "Only management keys can perform this operation"]])

        var r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["tierLabel"] as? String, "Prepaid")
        XCTAssertEqual(r["hasPromptStats"] as? Bool, true)
        XCTAssertEqual(limitLabels(r), ["Monthly key limit"])
        XCTAssertEqual(obj(arr(r["limits"])[0])["title"] as? String, "Monthly key limit")
        XCTAssertEqual(limitPercents(r)[0], 0.75, accuracy: 1e-9)
        XCTAssertEqual(obj(arr(r["limits"])[0])["resetsAt"] as? String, "")
        // A 403 on /credits is no balance for this key, not a refused key.
        XCTAssertEqual(r["usageStatusText"] as? String, "")
        XCTAssertEqual(r["limitsStale"] as? Bool, false)
        XCTAssertNil(r["balance"])
        XCTAssertNil(r["scope"])
        XCTAssertEqual(sb.stub.requests(creditsPath).count, 1)
        // The inference key never goes to /activity.
        XCTAssertEqual(sb.stub.requests(activityPath).count, 0)
        for request in sb.stub.seen {
            XCTAssertEqual(request.url?.host, "openrouter.ai")
            XCTAssertEqual(GatewayStub.auth(request), "Bearer sk-or-inference")
        }

        // The refusal is kept for a day: a forced refresh doesn't ask again.
        sb.stub.reset()
        r = await sb.collect(c, force: true)
        XCTAssertEqual(sb.stub.requests(creditsPath).count, 0)
        XCTAssertEqual(sb.stub.requests(keyPath).count, 1)
        XCTAssertEqual(r["usageStatusText"] as? String, "")
    }

    func testKeyWithoutLimitAndNoCreditsIsNotReady() async {
        setenv("OPENROUTER_API_KEY", "sk-or-fresh", 1)
        sb.stub.answer(keyPath, 200, ["data": ["limit": NSNull(), "limit_remaining": NSNull()]])
        sb.stub.answer(creditsPath, 200, ["data": ["total_credits": 0, "total_usage": 0]])
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, false)
        XCTAssertEqual(r["tierLabel"] as? String, "")
        XCTAssertNil(r["balance"])
    }

    func testManagementKeyActivityHistoryBalanceAndSpend() async {
        sb.writeAgentConfig("openrouter", ["apiKey": "sk-or-config", "managementKey": "sk-or-mgmt"])
        let today = Day.today
        let yesterday = Day.window(count: 2)[0]
        sb.stub.route(activityPath) { _ in
            (200, ["data": [
                ["date": today + " 00:00:00", "model_permaslug": "anthropic/claude-sonnet-4", "prompt_tokens": 1000,
                 "completion_tokens": 300, "reasoning_tokens": 100, "usage": 0.25],
                ["date": today, "model": "openai/gpt-5", "prompt_tokens": 50, "completion_tokens": 0, "reasoning_tokens": 20, "usage": "0.05"],
                ["date": yesterday, "model_permaslug": "anthropic/claude-sonnet-4", "prompt_tokens": 10, "completion_tokens": 5, "usage": 1.5],
                ["date": "not a date", "model": "x/y", "prompt_tokens": 7, "completion_tokens": 0, "usage": 9],
                ["date": today, "model": "empty", "prompt_tokens": 0, "completion_tokens": 0, "usage": 0.7],
                "garbage",
            ]])
        }
        sb.stub.answer(keyPath, 200, ["data": ["limit": NSNull()]])
        sb.stub.answer(creditsPath, 200, ["data": ["total_credits": 20, "total_usage": 5.5]])

        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["scope"] as? String, "account")
        XCTAssertEqual(r["hasPromptStats"] as? Bool, false)
        XCTAssertEqual(r["hasLocalStats"] as? Bool, true)
        XCTAssertEqual(r["totalPrompts"] as? Int, 0)
        let usage = obj(r["modelUsage"])
        XCTAssertEqual(obj(usage["claude-sonnet-4"])["inputTokens"] as? Int, 1010)
        // Reasoning is inside the completion count, never added again.
        XCTAssertEqual(obj(usage["claude-sonnet-4"])["outputTokens"] as? Int, 305)
        // A row naming reasoning alone still counts it.
        XCTAssertEqual(obj(usage["gpt-5"])["outputTokens"] as? Int, 20)
        XCTAssertEqual(obj(usage["y"])["inputTokens"] as? Int, 7)
        XCTAssertNil(usage["empty"])
        XCTAssertEqual(r["todayTotalTokens"] as? Int, 1300 + 70)
        XCTAssertEqual(r["activeDates"] as? [String], [yesterday, today].sorted())

        let spend = obj(r["spend"])
        XCTAssertEqual(spend["estimated"] as? Bool, false)
        XCTAssertEqual(spend["currency"] as? String, "USD")
        XCTAssertNil(spend["through"])
        let days = arr(spend["days"]).map { finite($0) }
        XCTAssertEqual(days.count, SPEND_DAYS)
        XCTAssertEqual(days.last!, 1.0, accuracy: 1e-9)  // 0.25 + 0.05 + 0.7 (a row with no tokens still cost)
        XCTAssertEqual(days[days.count - 2], 1.5, accuracy: 1e-9)
        XCTAssertEqual(finite(spend["amount"]), 2.5, accuracy: 1e-9)

        let balance = obj(r["balance"])
        XCTAssertEqual(finite(balance["remaining"]), 14.5, accuracy: 1e-9)
        XCTAssertEqual(finite(balance["funded"]), 20, accuracy: 1e-9)
        XCTAssertEqual(finite(balance["spent"]), 5.5, accuracy: 1e-9)
        XCTAssertEqual(balance["estimated"] as? Bool, false)
        XCTAssertEqual(limitLabels(r), [])

        // /activity and /credits go out with the management key; /key with
        // the inference key.
        XCTAssertEqual(sb.stub.requests(activityPath).map(GatewayStub.auth), ["Bearer sk-or-mgmt"])
        XCTAssertEqual(sb.stub.requests(creditsPath).map(GatewayStub.auth), ["Bearer sk-or-mgmt"])
        XCTAssertEqual(sb.stub.requests(keyPath).map(GatewayStub.auth), ["Bearer sk-or-config"])

        // The activity answer is reused on the scan's schedule (limits-only),
        // and stands in for an unreachable /activity on a forced run.
        sb.stub.reset()
        _ = await sb.collect(c, force: false, limitsOnly: true)
        XCTAssertEqual(sb.stub.requests(activityPath).count, 0)
        sb.stub.down(activityPath)
        let again = await sb.collect(c, force: true)
        XCTAssertEqual(again["scope"] as? String, "account")
        XCTAssertEqual(again["retryAdvised"] as? Bool, true)
        XCTAssertEqual(obj(obj(again["modelUsage"])["claude-sonnet-4"])["inputTokens"] as? Int, 1010)
    }

    func testRefusedManagementKeyFallsBackToInferenceKeyAndLocalStats() async {
        setenv("OPENROUTER_API_KEY", "sk-or-inference", 1)
        setenv("OPENROUTER_MANAGEMENT_KEY", "sk-or-revoked", 1)
        sb.stub.answer(activityPath, 403, ["error": "nope"])
        sb.stub.answer(keyPath, 200, ["data": ["limit": 5, "limit_remaining": 5, "limit_reset": NSNull()]])
        sb.stub.route(creditsPath) { request in
            GatewayStub.auth(request) == "Bearer sk-or-revoked" ? (401, ["error": "revoked"]) : (200, ["data": ["total_credits": 8, "total_usage": 2]])
        }
        var r = await sb.collect(c)
        XCTAssertNil(r["scope"])
        XCTAssertEqual(r["hasPromptStats"] as? Bool, true)
        XCTAssertEqual(limitLabels(r), ["Key limit"])
        XCTAssertEqual(limitPercents(r), [0])
        XCTAssertEqual(finite(obj(r["balance"])["remaining"]), 6, accuracy: 1e-9)
        XCTAssertEqual(r["usageStatusText"] as? String, "")

        // When the inference key has no balance either, the management key's
        // refusal stands and names the key to replace.
        sb.stub.route(creditsPath) { request in
            GatewayStub.auth(request) == "Bearer sk-or-revoked" ? (401, ["error": "revoked"]) : (403, ["error": "management only"])
        }
        // A different inference key, so no balance of its own is kept.
        setenv("OPENROUTER_API_KEY", "sk-or-inference-2", 1)
        r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertTrue(str(r["authHelpText"]).hasPrefix("OpenRouter refused the management key."))
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
    }

    func testRefusedInferenceKeyAndKeptMeterOnTransportFailure() async {
        setenv("OPENROUTER_API_KEY", "sk-or-inference", 1)
        sb.stub.answer(keyPath, 200, ["data": ["limit": 10, "limit_remaining": 4, "limit_reset": "daily"]])
        sb.stub.answer(creditsPath, 200, ["data": ["total_credits": 3, "total_usage": 1]])
        var r = await sb.collect(c)
        XCTAssertEqual(limitLabels(r), ["Daily key limit"])
        let fetched = r["limitsFetchedAt"] as? Int ?? 0
        XCTAssertGreaterThan(fetched, 0)

        // Unreachable: the kept meter and balance stand, marked stale.
        sb.stub.down(keyPath)
        sb.stub.down(creditsPath)
        r = await sb.collect(c)
        XCTAssertEqual(limitLabels(r), ["Daily key limit"])
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(r["retryAdvised"] as? Bool, true)
        XCTAssertEqual(finite(obj(r["balance"])["remaining"]), 2, accuracy: 1e-9)
        XCTAssertEqual(r["usageStatusText"] as? String, "")
        XCTAssertEqual(r["authHelpText"] as? String, "Couldn't reach the OpenRouter API. Retrying shortly.")

        // Refused: Sign-in expired, naming the API key.
        sb.stub.answer(keyPath, 401, ["error": "bad"])
        sb.stub.answer(creditsPath, 401, ["error": "bad"])
        r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertTrue(str(r["authHelpText"]).hasPrefix("OpenRouter refused the API key."))
    }

    func testKeyAnswerWithoutLimitIsAFailedCheck() async {
        setenv("OPENROUTER_API_KEY", "sk-or-odd", 1)
        sb.stub.answer(keyPath, 200, ["data": ["label": "x"]])
        sb.stub.answer(creditsPath, 200, ["data": ["total_credits": 1]])
        let r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "OpenRouter limits unavailable")
        XCTAssertEqual(r["authHelpText"] as? String, "OpenRouter answered /key without a credit limit.")
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(r["ready"] as? Bool, true)
    }

    func testRoutedMiniMaxCodeUsageWithoutAKeyWaitsForAuth() async {
        sb.mcodeConfig("""
        custom_provider:
          openrouter:
            options:
              baseURL: https://openrouter.ai/api/v1  # the preset
        """)
        let now = GatewaySandbox.nowISO
        sb.mcodeSession("a", [
            ["message": ["role": "user", "timestamp": now]],
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:openrouter",
                         "model": "anthropic/claude-sonnet-4", "usage": ["input": 100, "output": 20, "cacheRead": 5]]],
        ])
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(r["hasLocalStats"] as? Bool, true)
        XCTAssertEqual(r["totalPrompts"] as? Int, 1)
        XCTAssertEqual(obj(obj(r["modelUsage"])["claude-sonnet-4"])["cacheReadInputTokens"] as? Int, 5)
        XCTAssertEqual(r["todayTotalTokens"] as? Int, 125)
        XCTAssertEqual(sb.stub.count, 0)
    }

    func testPiAuthKeyIsLiteralOnly() {
        sb.writeJSON(".pi/agent/auth.json", ["openrouter": ["key": "$OPENROUTER_FROM_ENV"]])
        sb.writeJSON(".omp/agent/auth.json", ["openrouter": ["key": "sk-or-omp"]])
        XCTAssertEqual(OpenRouterCollector.apiKey([:]), "sk-or-omp")
        sb.writeJSON(".local/share/opencode/auth.json", ["openrouter": ["key": " sk-or-opencode "]])
        XCTAssertEqual(OpenRouterCollector.apiKey(["apiKey": "sk-or-config"]), "sk-or-opencode")
    }

    func testActivityDay() {
        XCTAssertEqual(OpenRouterCollector.activityDay("2026-12-06T10:00:00Z"), "2026-12-06")
        XCTAssertEqual(OpenRouterCollector.activityDay("2026-02-30"), "")
        XCTAssertEqual(OpenRouterCollector.activityDay(nil), "")
        XCTAssertEqual(OpenRouterCollector.activityDay(12), "")
    }
}
