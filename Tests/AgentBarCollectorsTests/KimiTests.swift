import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

final class KimiTests: XCTestCase {
    typealias S = SandboxKMAO
    var box: S!

    override func setUp() { box = S() }
    override func tearDown() { box.finish() }

    let usages = "api.kimi.com/coding/v1/usages"
    let token = "auth.kimi.com/api/oauth/token"

    func testNotInUse() {
        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testApiKeyQuota() {
        setenv("KIMI_API_KEY", "key-env", 1)
        box.route(usages, 200, ["usages": [
            "limit_5h": ["used_ratio": 0.25, "reset_at": "2026-12-07T01:00:00.123456789Z"],
            "limit_7d": ["used_ratio": "nope"],
            "limit_month_code": ["used_ratio": 1.5, "reset_at": "1796601600"],
        ]])
        let record = box.collect(KimiCollector())
        let limits = S.limits(record)
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(limits.map { str($0["label"]) }, ["Session (5-hour)", "Monthly code"], "\(record)")
        XCTAssertEqual(limits.map { finite($0["percent"]) }, [0.25, 1.0])
        XCTAssertEqual(str(limits[1]["title"]), "Code Monthly")
        XCTAssertTrue(S.sameInstant(limits[0]["resetsAt"], "2026-12-07T01:00:00Z"))
        XCTAssertTrue(S.sameInstant(limits[1]["resetsAt"], "2026-12-07T00:00:00Z"))
        XCTAssertEqual(box.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer key-env")

        // A recent answer stands in for a probe without --force.
        box.resetRequests()
        _ = box.collect(KimiCollector(), force: false)
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testLimitsShapes() {
        let limits = kimiLimits([
            "usage": ["limit": 10, "used": 5, "resetTime": "2026-12-07T00:00:00Z"],
            "limits": [
                ["window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"], "detail": ["limit": "100", "remaining": 40]],
                ["window": ["duration": 7, "timeUnit": "TIME_UNIT_DAY"], "detail": ["limit": 100, "used": 150]],
                ["name": "Named", "limit": 4, "used": 1],
                ["detail": ["limit": 0, "used": 1]],
                "junk",
            ],
        ])
        XCTAssertEqual(limits.map { str($0["label"]) }, ["Weekly limit", "Session (5-hour)", "Weekly (7-day)", "Named"])
        XCTAssertEqual(limits.map { finite($0["percent"]) }, [0.5, 0.6, 1.0, 0.25])
    }

    func testUntrustedEndpointGetsNoToken() {
        setenv("KIMI_API_KEY", "key-env", 1)
        setenv("KIMI_USAGE_URL", "https://example.test/usages", 1)
        box.route("example.test/usages", 200, ["usages": [:]])
        _ = box.collect(KimiCollector())
        XCTAssertNil(box.requests.first?.value(forHTTPHeaderField: "Authorization"))
        setenv("KIMI_USAGE_URL", "http://example.test/usages", 1)
        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["authHelpText"] as? String, "Kimi endpoint must use HTTPS")
    }

    func credentials(_ dir: String, access: String = "old-access", expiresIn: Double = -100) {
        box.writeJSON("\(dir)/kimi-code.json", [
            "access_token": access, "refresh_token": "refresh-1", "expires_at": Date().timeIntervalSince1970 + expiresIn,
            "scope": "kimi-code", "token_type": "Bearer", "extra": "kept",
        ])
    }

    func testRefreshUnderLease() throws {
        credentials(".kimi-code/credentials")
        let lease = box.home.appendingPathComponent(".kimi-code/oauth/kimi-code.lock")
        let sawLease = KimiTestFlag()
        box.routes.append((token, { request in
            sawLease.set(Paths.isDir(lease))
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertTrue(body.contains("grant_type=refresh_token") && body.contains("refresh_token=refresh-1")
                && body.contains("client_id=17e5f671-d194-4dfb-9706-5516cb48c098"), body)
            return (200, S.json(["access_token": "new-access", "refresh_token": "refresh-2", "expires_in": 3600]))
        }))
        box.route(usages, 200, ["usages": ["limit_5h": ["used_ratio": 0.5]]])
        let record = box.collect(KimiCollector())
        XCTAssertTrue(sawLease.value, "the refresh runs while the lease is held")
        XCTAssertFalse(Paths.exists(lease), "the lease is let go")
        XCTAssertEqual(S.limits(record).map { finite($0["percent"]) }, [0.5], "\(record)")
        let usageRequest = box.requests.first { $0.url!.absoluteString.hasSuffix(usages) }
        XCTAssertEqual(usageRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
        let file = box.home.appendingPathComponent(".kimi-code/credentials/kimi-code.json")
        let saved = readJSON(file)
        XCTAssertEqual(saved["access_token"] as? String, "new-access")
        XCTAssertEqual(saved["refresh_token"] as? String, "refresh-2")
        XCTAssertEqual(saved["extra"] as? String, "kept")
        XCTAssertGreaterThan(finite(saved["expires_at"]), Date().timeIntervalSince1970 + 3000)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let dirMode = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int
        XCTAssertEqual(dirMode, 0o700)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["kimi-code.json"])

        // The next run finds the fresh token and asks nobody for a new one.
        box.resetRequests()
        _ = box.collect(KimiCollector())
        XCTAssertFalse(box.requests.contains { $0.url!.absoluteString.hasSuffix(token) })
    }

    func testStaleLeaseIsTakenOver() {
        credentials(".kimi-code/credentials")
        let lease = box.home.appendingPathComponent(".kimi-code/oauth/kimi-code.lock")
        try! FileManager.default.createDirectory(at: lease, withIntermediateDirectories: true)
        var old = [timeval(tv_sec: Int(Date().timeIntervalSince1970) - 60, tv_usec: 0), timeval(tv_sec: Int(Date().timeIntervalSince1970) - 60, tv_usec: 0)]
        utimes(lease.path, &old)
        box.route(token, 200, ["access_token": "new-access", "refresh_token": "refresh-2", "expires_in": 3600])
        box.route(usages, 200, ["usages": [:]])
        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["usageStatusText"] as? String, "", "\(record)")
        XCTAssertEqual(readJSON(box.home.appendingPathComponent(".kimi-code/credentials/kimi-code.json"))["access_token"] as? String, "new-access")
        XCTAssertFalse(Paths.exists(lease))
    }

    static func leaseMtime(_ lease: URL) -> Double {
        var info = stat()
        guard stat(lease.path, &info) == 0 else { return 0 }
        return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    }

    func testLeaseHeartbeat() {
        credentials(".kimi-code/credentials")
        let lease = box.home.appendingPathComponent(".kimi-code/oauth/kimi-code.lock")
        let renewed = KimiTestFlag()
        box.routes.append((token, { _ in
            let first = Self.leaseMtime(lease)
            usleep(1_600_000)
            renewed.set(first > 0 && Self.leaseMtime(lease) > first)
            return (200, S.json(["access_token": "new-access", "refresh_token": "refresh-2", "expires_in": 3600]))
        }))
        box.route(usages, 200, ["usages": [:]])
        _ = box.collect(KimiCollector())
        XCTAssertTrue(renewed.value, "the lease is renewed while the refresh runs")
        XCTAssertFalse(Paths.exists(lease))
    }

    func testLostLeaseWritesNothing() {
        // Another process took the lease mid-refresh: the new token is not
        // written over whatever that process does, and its lease is left alone.
        credentials(".kimi-code/credentials")
        let lease = box.home.appendingPathComponent(".kimi-code/oauth/kimi-code.lock")
        box.routes.append((token, { _ in
            rmdir(lease.path)
            mkdir(lease.path, 0o700)
            return (200, S.json(["access_token": "new-access", "refresh_token": "refresh-2", "expires_in": 3600]))
        }))
        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["authHelpText"] as? String, "Kimi sign-in lock was lost; start Kimi and try again")
        XCTAssertEqual(readJSON(box.home.appendingPathComponent(".kimi-code/credentials/kimi-code.json"))["access_token"] as? String, "old-access")
        XCTAssertTrue(Paths.isDir(lease), "a lease that isn't ours is never removed")
    }

    func testBlockedLease() {
        // Something that isn't a directory blocks the lease for good: no wait,
        // no refresh.
        credentials(".kimi-code/credentials")
        box.write(".kimi-code/oauth/kimi-code.lock", "file")
        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["authHelpText"] as? String, "Kimi sign-in is busy; start Kimi and try again")
        XCTAssertEqual(record["usageStatusText"] as? String, "Kimi limits unavailable")
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testLegacyFlock() {
        credentials(".kimi/credentials")
        let lockFile = box.home.appendingPathComponent(".kimi/credentials/kimi-code.lock").path
        let heldByUs = KimiTestFlag()
        box.routes.append((token, { _ in
            let fd = open(lockFile, O_WRONLY | O_CREAT, 0o600)
            heldByUs.set(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0)
            close(fd)
            return (200, S.json(["access_token": "new-access", "refresh_token": "refresh-2", "expires_in": 60]))
        }))
        box.route(usages, 200, ["usages": [:]])
        _ = box.collect(KimiCollector())
        XCTAssertTrue(heldByUs.value, "the legacy refresh holds flock on kimi-code.lock")
        XCTAssertEqual(readJSON(box.home.appendingPathComponent(".kimi/credentials/kimi-code.json"))["access_token"] as? String, "new-access")
        XCTAssertFalse(Paths.exists(box.home.appendingPathComponent(".kimi/oauth")))
    }

    func testRefreshRefused() {
        credentials(".kimi-code/credentials")
        box.route(token, 401, ["error": "invalid_grant"])
        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["authHelpText"] as? String, "Kimi rejected the sign-in; sign in again with `kimi login`")
        XCTAssertEqual(readJSON(box.home.appendingPathComponent(".kimi-code/credentials/kimi-code.json"))["access_token"] as? String, "old-access")
    }

    func testTransportFailureAdvisesRetry() {
        setenv("KIMI_API_KEY", "key-env", 1)
        box.routes.append((usages, { _ in (S.unreachable, Data()) }))
        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["retryAdvised"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "Kimi limits unavailable")
    }

    func testWireSessionsAndRoutes() {
        box.write(".kimi-code/config.toml", """
        # Kimi Code config
        default_model = "kimi-code/kimi-for-coding"

        [providers.kimi]
        type = "kimi"

        [providers."zai-coding"]
        type = "openai"
        env = { ZAI_BASE_URL = "https://api.z.ai/api/coding/paas/v4", OTHER = 'x' }

        [models."kimi-code/kimi-for-coding"]
        provider = "kimi"
        model = "kimi-for-coding"
        tags = ["a", "b"]

        [models.glm]
        provider = "zai-coding"
        model = "glm-4.6"
        """)
        let now = Int(Date().timeIntervalSince1970 * 1000)
        func line(_ object: JSONObject) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
        let kimiUsage = line(["type": "usage.record", "time": now + 2, "agentId": "main", "model": "kimi-code/kimi-for-coding",
                              "usage": ["inputOther": 100, "output": 50, "inputCacheRead": 10, "inputCacheCreation": 0]])
        box.write(".kimi-code/sessions/ws1/s1/agents/main/wire.jsonl", [
            line(["type": "profile.bind", "modelAlias": "kimi-code/kimi-for-coding"]),
            line(["type": "turn.prompt", "time": now, "promptId": "p1", "origin": ["kind": "user"]]),
            line(["type": "llm.request", "modelAlias": "kimi-code/kimi-for-coding"]),
            kimiUsage,
            line(["type": "turn.prompt", "time": now + 3, "promptId": "p2", "origin": ["kind": "user"]]),
            line(["type": "turn.prompt", "time": now + 3, "promptId": "p3", "origin": ["kind": "shell"]]),
            line(["type": "llm.request", "modelAlias": "glm"]),
            line(["type": "usage.record", "time": now + 4, "agentId": "main", "model": "glm",
                  "usage": ["inputOther": 1000, "output": 1, "inputCacheRead": 0, "inputCacheCreation": 0]]),
            "{broken",
        ].joined(separator: "\n"))
        // A fork copies its source's records, then marks itself.
        box.write(".kimi-code/sessions/ws1/s2/agents/main/wire.jsonl", [kimiUsage, line(["type": "forked"])].joined(separator: "\n"))

        let record = box.collect(KimiCollector())
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")
        XCTAssertEqual(record["hasLocalStats"] as? Bool, true)
        XCTAssertEqual(number(record["totalPrompts"]), 1, "\(record)")
        XCTAssertEqual(number(record["totalSessions"]), 1)
        XCTAssertEqual(number(record["todayTotalTokens"]), 160)
        XCTAssertEqual(Array(obj(record["modelUsage"]).keys), ["kimi-code/kimi-for-coding"])

        let (zai, complete) = KimiCollector.harnessRows(owner: "zai")
        XCTAssertTrue(complete)
        XCTAssertEqual(zai.map(\.prompts), [1, 0])
        XCTAssertEqual(zai.map(\.inputTokens), [0, 1000])
        XCTAssertEqual(KimiCollector.harnessMatch().keys.sorted(), ["kimiCodeRoutes"])
    }

    func testKimiTOML() {
        let parsed = KimiTOML.parse("""
        title = "a \\"quoted\\" \\u00e9"
        n = 1_000
        [a.'b c'.d]
        e = true
        f.g = 'lit\\n'
        h = \"\"\"
        multi
        line\"\"\"
        arr = [1, [2, "]"],
          3]
        after = 2
        [[list]]
        skipped = 1
        """)
        XCTAssertEqual(parsed["title"] as? String, "a \"quoted\" é")
        XCTAssertEqual(parsed["n"] as? Int, 1000)
        let d = obj(obj(obj(parsed["a"])["b c"])["d"])
        XCTAssertEqual(d["e"] as? Bool, true)
        XCTAssertEqual(obj(d["f"])["g"] as? String, "lit\\n")
        XCTAssertEqual(d["h"] as? String, "multi\nline")
        XCTAssertEqual(d["after"] as? Int, 2)
        XCTAssertNil(parsed["list"])
    }
}

final class KimiTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set(_ v: Bool) { lock.lock(); flag = v; lock.unlock() }
}
