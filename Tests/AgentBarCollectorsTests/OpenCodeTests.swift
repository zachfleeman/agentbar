import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

final class OpenCodeTests: XCTestCase {
    typealias S = SandboxKMAO
    var box: S!

    override func setUp() { box = S() }
    override func tearDown() { box.finish() }

    let go = "opencode.ai/zen/go/v1/usage"
    let console = "opencode.ai/inference/go/v1/usage"

    func testNothingHere() {
        let record = box.collect(OpenCodeCollector())
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testGoMeters() {
        setenv("OPENCODE_API_KEY", "env-key", 1)
        box.route(go, 200, [
            "usage": ["rolling": ["percent": 12.5, "resetsAt": "2026-12-07T00:00:00Z"], "weekly": ["percent": 50, "status": "rate-limited"]],
            "monthlyUsage": ["usagePercent": "5", "resetInSec": 3600],
        ])
        let record = box.collect(OpenCodeCollector())
        let limits = S.limits(record)
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "Go")
        XCTAssertEqual(limits.map { str($0["label"]) }, ["Rolling (5h)", "Weekly (7-day)", "Monthly"], "\(record)")
        XCTAssertEqual(limits.map { finite($0["percent"]) }, [0.125, 1.0, 0.05])
        XCTAssertEqual(str(limits[0]["resetsAt"]), "2026-12-07T00:00:00Z")
        XCTAssertEqual(str(limits[1]["resetsAt"]), "")
        XCTAssertTrue(S.sameInstant(limits[2]["resetsAt"], S.isoIn(3600)))
        let request = box.requests[0]
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer env-key")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "User-Agent"))
        XCTAssertFalse(request.value(forHTTPHeaderField: "User-Agent")!.hasPrefix("Python"))

        // A recent answer stands in for a probe.
        box.resetRequests()
        _ = box.collect(OpenCodeCollector(), force: false)
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testNoPlanIsQuiet() {
        setenv("OPENCODE_API_KEY", "zen-key", 1)
        box.route(go, 403, ["error": "no plan"])
        var record = box.collect(OpenCodeCollector())
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertEqual(record["tierLabel"] as? String, "")
        XCTAssertTrue(S.limits(record).isEmpty)
        // Asked again only hourly, unless forced.
        box.resetRequests()
        record = box.collect(OpenCodeCollector(), force: false)
        XCTAssertTrue(box.requests.isEmpty)
        _ = box.collect(OpenCodeCollector(), force: true)
        XCTAssertEqual(box.requests.count, 1)
    }

    func testCredentialChainAndConsole() {
        // A pi `$VAR` entry and a custom gateway are never sent; the store's
        // keys and the Console session are tried in order.
        box.writeJSON(".local/share/opencode/auth.json", ["opencode": ["type": "api", "key": "$OPENCODE_KEY"], "opencode-local": "local-key"])
        box.writeJSON(".pi/agent/auth.json", ["opencode-go": "pi-key"])
        let expired = Int(Date().timeIntervalSince1970 * 1000) - 1000
        box.sqlite(".local/share/opencode/opencode.db", [
            ("CREATE TABLE credential (integration_id TEXT, value TEXT, active INTEGER, time_updated INTEGER)", []),
            ("INSERT INTO credential VALUES ('opencode', ?, 1, 2)", [#"{"type":"key","key":" zen-key "}"#]),
            ("INSERT INTO credential VALUES ('opencode-go', ?, 1, 1)", [#"{"type":"key","key":"go-key"}"#]),
            ("INSERT INTO credential VALUES ('opencode-go', ?, 0, 9)", [#"{"type":"key","key":"inactive"}"#]),
            ("INSERT INTO credential VALUES ('opencode', ?, 1, 3)",
             ["{\"type\":\"oauth\",\"access\":\"console-token\",\"expires\":\(expired),\"metadata\":{\"orgID\":\"org-1\"}}"]),
        ])
        box.route(go, 401, ["error": "no"])
        box.route(console, 401, ["error": "no"])
        let record = box.collect(OpenCodeCollector())
        let tried = box.requests.map { $0.value(forHTTPHeaderField: "Authorization") ?? "" }
        XCTAssertEqual(tried, ["Bearer go-key", "Bearer zen-key", "Bearer pi-key", "Bearer console-token"])
        let consoleRequest = box.requests.last!
        XCTAssertTrue(consoleRequest.url!.absoluteString.hasSuffix(console))
        XCTAssertEqual(consoleRequest.value(forHTTPHeaderField: "x-opencode-org-id"), "org-1")
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["authHelpText"] as? String, "OpenCode's Console session has expired. Run `opencode auth login` to refresh it.")
    }

    func testOutage() {
        setenv("OPENCODE_GO_API_KEY", "go-key", 1)
        box.routes = []; box.routes.append((go, { _ in (S.unreachable, Data()) }))
        var record = box.collect(OpenCodeCollector())
        XCTAssertEqual(record["usageStatusText"] as? String, "OpenCode limits unavailable")
        XCTAssertEqual(record["retryAdvised"] as? Bool, true)

        // With windows kept, an outage shows them stale and flags nothing.
        box.routes = []
        box.route(go, 200, ["rolling": ["percent": 30]])
        _ = box.collect(OpenCodeCollector())
        box.routes = []
        box.route(go, 502, ["error": "bad gateway"])
        record = box.collect(OpenCodeCollector())
        XCTAssertEqual(record["usageStatusText"] as? String, "")
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(S.limits(record).map { finite($0["percent"]) }, [0.3])
        XCTAssertEqual(record["authHelpText"] as? String, "OpenCode's usage endpoint returned status 502. Local OpenCode stats are still shown.")
    }

    func testModelNames() {
        XCTAssertEqual(opencodeModelName("opencode/glm-4.6:high"), "GLM-4.6")
        XCTAssertEqual(opencodeModelName("kimi-k2/"), "kimi-k2")
        XCTAssertEqual(opencodeModelName(""), "opencode")
    }
}
