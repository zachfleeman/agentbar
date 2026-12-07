import Foundation
import XCTest
@testable import AgentBarCollectors
import AgentBarCore

final class OllamaTests: XCTestCase {
    var sb: GatewaySandbox!
    let c = OllamaCollector()
    let balance = "ollama.com/api/balance"
    let me = "ollama.com/api/me"

    override func setUp() { sb = GatewaySandbox() }
    override func tearDown() { sb.tearDown() }

    func testUnusedMachine() async {
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, false)
        XCTAssertEqual(sb.stub.count, 0)
    }

    func testLegacyWindowsAndPlanFromPiKey() async {
        sb.writeJSON(".pi/agent/auth.json", ["ollama-cloud": ["key": "ok-pi"]])
        sb.stub.answer(balance, 200, ["included": [
            "session": ["remaining_percent": 70, "resets_at": "2099-01-01T00:00:00Z"],
            "weekly": ["remaining_percent": 120, "resets_at": "garbage"],
        ]])
        sb.stub.answer(me, 200, ["Plan": "pro"])
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["tierLabel"] as? String, "Pro")
        XCTAssertEqual(limitLabels(r), ["Session (5-hour)", "Weekly (7-day)"])
        XCTAssertEqual(limitPercents(r)[0], 0.3, accuracy: 1e-9)
        XCTAssertEqual(limitPercents(r)[1], 0, accuracy: 1e-9)
        XCTAssertEqual(obj(arr(r["limits"])[0])["resetsAt"] as? String, "2099-01-01T00:00:00Z")
        XCTAssertEqual(obj(arr(r["limits"])[1])["resetsAt"] as? String, "")
        XCTAssertNil(r["balance"])
        XCTAssertEqual(sb.stub.requests(me).first?.httpMethod, "POST")
        XCTAssertEqual(Set(sb.stub.seen.map(GatewayStub.auth)), ["Bearer ok-pi"])
    }

    func testIncludedCreditsAndPurchasedBalance() async {
        setenv("OLLAMA_API_KEY", "ok-env", 1)
        sb.stub.answer(balance, 200, ["included": ["balance_usd": 15, "allowance_usd": 20, "period": ["until": "2099-02-01T00:00:00Z"]],
                                      "purchased": ["balance_usd": 4.5]])
        sb.stub.answer(me, 500, ["error": "x"])
        var r = await sb.collect(c)
        XCTAssertEqual(limitLabels(r), ["Included credits"])
        XCTAssertEqual(obj(arr(r["limits"])[0])["title"] as? String, "Monthly")
        XCTAssertEqual(limitPercents(r)[0], 0.25, accuracy: 1e-9)
        XCTAssertEqual(r["tierLabel"] as? String, "")
        let bal = obj(r["balance"])
        XCTAssertEqual(finite(bal["remaining"]), 4.5, accuracy: 1e-9)
        XCTAssertEqual(bal["estimated"] as? Bool, false)

        // Refused later: the kept limits and balance stand, stale.
        sb.stub.answer(balance, 401, ["error": "bad"])
        r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(finite(obj(r["balance"])["remaining"]), 4.5, accuracy: 1e-9)
        XCTAssertEqual(limitLabels(r), ["Included credits"])
    }

    func testPurchasedBalanceAloneIsAnAnswer() async {
        setenv("OLLAMA_API_KEY", "ok-credits", 1)
        sb.stub.answer(balance, 200, ["purchased": ["balance_usd": 2]])
        sb.stub.answer(me, 200, ["plan": ""])
        _ = await sb.collect(c)
        sb.stub.reset()
        // An answer with only a balance stands in for a probe like limits do.
        let r = await sb.collect(c, force: false)
        XCTAssertEqual(sb.stub.count, 0)
        XCTAssertEqual(finite(obj(r["balance"])["remaining"]), 2, accuracy: 1e-9)
        XCTAssertEqual(r["limitsStale"] as? Bool, false)
    }

    func testStatsWithoutKeyWaitForAuthAndModelPrefixFilters() async {
        sb.writeAgentConfig("ollama", ["modelPrefix": "GLM"])
        sb.mcodeConfig("custom_provider:\n  cloud:\n    options:\n      baseURL: https://ollama.com/v1\n  daemon:\n    options:\n      baseURL: http://localhost:11434/v1\n")
        let now = GatewaySandbox.nowISO
        sb.mcodeSession("one", [
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:cloud", "model": "glm-4.6:cloud", "usage": ["input": 10, "output": 1]]],
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:cloud", "model": "kimi-k2:cloud", "usage": ["input": 99, "output": 1]]],
            // A cloud tag through the local daemon still ran on Ollama's servers.
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:daemon", "model": "glm-5:cloud", "usage": ["input": 5, "output": 5]]],
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:daemon", "model": "glm-local", "usage": ["input": 7, "output": 7]]],
        ])
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(Set(obj(r["modelUsage"]).keys), ["glm-4.6", "glm-5"])
        XCTAssertEqual(r["todayTotalTokens"] as? Int, 21)
        XCTAssertEqual(sb.stub.count, 0)
    }
}
