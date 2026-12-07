import Foundation
import XCTest
@testable import AgentBarCollectors
import AgentBarCore

final class SyntheticTests: XCTestCase {
    var sb: GatewaySandbox!
    let c = SyntheticCollector()
    let quotas = "api.synthetic.new/v2/quotas"

    override func setUp() { sb = GatewaySandbox() }
    override func tearDown() { sb.tearDown() }

    func testUnusedMachine() async {
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, false)
        XCTAssertEqual(sb.stub.count, 0)
    }

    func testRegeneratingWindowsAndBuckets() async {
        setenv("SYNTHETIC_API_KEY", "syn-env", 1)
        sb.stub.answer(quotas, 200, [
            "subscription": ["limit": 0, "requests": 0, "renewsAt": "2099-01-01T00:00:00Z"],
            "rollingFiveHourLimit": ["remaining": 40, "max": 100, "limited": false, "nextTickAt": "2026-12-06T00:00:00Z"],
            "weeklyTokenLimit": ["percentRemaining": 75, "nextRegenAt": "2026-12-06T00:00:00Z"],
            "search": ["hourly": ["limit": 10, "requests": 5, "renewsAt": "2099-01-01T01:00:00Z"]],
            "freeToolCalls": ["limit": 100, "requests": 250, "renewsAt": "soon"],
        ])
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        // A key with no sessions here has no local stats to show.
        XCTAssertEqual(r["hasLocalStats"] as? Bool, false)
        XCTAssertEqual(r["tierLabel"] as? String, "")
        XCTAssertEqual(limitLabels(r), ["Rolling (5h)", "Weekly credits", "Search (hourly)", "Free tool calls"])
        let percents = limitPercents(r)
        XCTAssertEqual(percents[0], 0.6, accuracy: 1e-9)
        XCTAssertEqual(percents[1], 0.25, accuracy: 1e-9)
        XCTAssertEqual(percents[2], 0.5, accuracy: 1e-9)
        XCTAssertEqual(percents[3], 1.0, accuracy: 1e-9)
        let limits = arr(r["limits"]).map(obj)
        // Regenerating windows have no reset time.
        XCTAssertEqual(limits[0]["resetsAt"] as? String, "")
        XCTAssertEqual(limits[1]["resetsAt"] as? String, "")
        XCTAssertEqual(limits[2]["resetsAt"] as? String, "2099-01-01T01:00:00Z")
        XCTAssertEqual(limits[2]["title"] as? String, "Search")
        XCTAssertEqual(limits[3]["resetsAt"] as? String, "")
        XCTAssertEqual(sb.stub.seen.map(GatewayStub.auth), ["Bearer syn-env"])
    }

    func testLimitedRollingAndSubscriptionFallback() async {
        setenv("SYNTHETIC_API_KEY", "syn-a", 1)
        sb.stub.answer(quotas, 200, ["rollingFiveHourLimit": ["remaining": 90, "max": 100, "limited": true]])
        var r = await sb.collect(c)
        XCTAssertEqual(limitPercents(r), [1.0])

        setenv("SYNTHETIC_API_KEY", "syn-b", 1)
        sb.stub.answer(quotas, 200, ["subscription": ["limit": 200, "requests": 50, "renewsAt": "2099-01-01T00:00:00Z"]])
        r = await sb.collect(c)
        XCTAssertEqual(limitLabels(r), ["Subscription requests"])
        XCTAssertEqual(limitPercents(r)[0], 0.25, accuracy: 1e-9)

        // Refused: the kept quotas stay, stale.
        sb.stub.answer(quotas, 403, ["error": "no"])
        r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(r["limitsStale"] as? Bool, true)
        XCTAssertEqual(limitLabels(r), ["Subscription requests"])

        // Unreachable, with nothing kept for a new key.
        setenv("SYNTHETIC_API_KEY", "syn-c", 1)
        sb.stub.down(quotas)
        r = await sb.collect(c)
        XCTAssertEqual(r["usageStatusText"] as? String, "Synthetic limits unavailable")
        XCTAssertEqual(r["retryAdvised"] as? Bool, true)
    }

    func testUntrustedBaseURLNeverGetsTheKey() async {
        setenv("SYNTHETIC_API_KEY", "syn-env", 1)
        setenv("SYNTHETIC_API_BASE_URL", "http://synthetic.example", 1)
        let r = await sb.collect(c)
        XCTAssertEqual(sb.stub.count, 0)
        XCTAssertEqual(r["usageStatusText"] as? String, "Synthetic limits unavailable")
    }

    func testStoredKeysResolveEnvReferencesAndProfilesComeLast() {
        sb.writeJSON(".omp/profiles/work/agent/auth.json", ["synthetic": ["key": "syn-profile"]])
        XCTAssertEqual(SyntheticCollector.apiKey(), "syn-profile")
        sb.writeJSON(".local/share/opencode/auth.json", ["synthetic": ["key": "syn-opencode"]])
        XCTAssertEqual(SyntheticCollector.apiKey(), "syn-opencode")
        // An unresolved reference is no key; a resolved one is.
        sb.writeJSON(".pi/agent/auth.json", ["synthetic": ["key": "${SYN_TEST_TOKEN}"]])
        XCTAssertEqual(SyntheticCollector.apiKey(), "syn-opencode")
        setenv("SYN_TEST_TOKEN", "syn-from-env", 1)
        defer { unsetenv("SYN_TEST_TOKEN") }
        XCTAssertEqual(SyntheticCollector.apiKey(), "syn-from-env")
        sb.writeJSON(".pi/agent/auth.json", ["synthetic": ["key": "!op read synthetic"]])
        XCTAssertEqual(SyntheticCollector.apiKey(), "syn-opencode")
    }

    func testRoutedClaudeCodeStyleModelsWaitForAuth() async {
        sb.mcodeConfig("custom_provider:\n  syn:\n    options:\n      baseURL: https://api.synthetic.new/anthropic\n")
        let now = GatewaySandbox.nowISO
        sb.mcodeSession("x", [
            ["message": ["role": "user", "timestamp": now]],
            ["message": ["role": "assistant", "timestamp": now, "provider": "custom_provider:syn",
                         "model": "hf:zai-org/GLM-4.6", "usage": ["input": 3, "output": 4]]],
        ])
        let r = await sb.collect(c)
        XCTAssertEqual(r["ready"] as? Bool, true)
        XCTAssertEqual(r["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(Array(obj(r["modelUsage"]).keys), ["GLM-4.6"])
        XCTAssertEqual(SyntheticCollector.modelName("syn:large:text"), "syn:large:text")
    }
}
