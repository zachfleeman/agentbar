import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

// Port of upstream test/agent-usage-agy-test.sh, plus local stats and the
// macOS browser shim.
final class AgyTests: XCTestCase {
    typealias S = SandboxKMAO
    let TIER = "v1internal:loadCodeAssist"
    let SUMMARY = "v1internal:retrieveUserQuotaSummary"
    let QUOTA = "v1internal:retrieveUserQuota"
    var box: S!

    override func tearDown() { box?.finish() }

    /// A fresh machine signed in to agy through its token file (the
    /// Keychain service is moved off the real one).
    func machine(agyScript: String? = nil, expiry: String? = nil) {
        box?.finish()
        box = S()
        setenv("AGY_DIR", box.home.appendingPathComponent("agy").path, 1)
        if let agyScript { box.script("agy", agyScript) }
        box.writeJSON("agy/antigravity-oauth-token", [
            "auth_method": "consumer",
            "id_token": S.jwt(["email": "me@example.com"]),
            "token": ["access_token": "token-main", "refresh_token": "refresh-main", "expiry": expiry ?? S.isoIn(3600)],
        ])
    }

    func agy(_ routes: [(String, Any)]) -> JSONObject {
        box.routes = []
        box.resetRequests()
        for (suffix, body) in routes {
            if let status = body as? Int { box.route(suffix, status, ["error": "x"]) } else { box.route(suffix, 200, body) }
        }
        return box.collect(AgyCollector())
    }

    func titles(_ record: JSONObject) -> [String] { S.limits(record).map { str($0["title"]) } }

    func testCloudCodeFallbacks() {
        // Ultra summary has only Claude/GPT; fallback reads Gemini's 5-hour
        // bucket from retrieveUserQuota and ignores Claude/GPT and tab_* entries.
        machine()
        let early = S.isoIn(2 * 3600), late = S.isoIn(4 * 3600)
        var record = agy([
            (TIER, ["paidTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"], "cloudaicompanionProject": "aicode-consumers"]),
            (SUMMARY, ["groups": [["displayName": "Claude and GPT models", "buckets": [
                ["bucketId": "3p-5h", "window": "5h", "remainingFraction": 1.0],
                ["bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.9],
            ]]]]),
            (QUOTA, ["buckets": [
                ["modelId": "claude-opus-5-5-high", "remainingFraction": 0.2, "resetTime": early],
                ["modelId": "tab_flash_lite_preview", "remainingFraction": 0.1, "resetTime": early],
                ["modelId": "gemini-2.5-flash", "remainingFraction": 0.93, "resetTime": late],
                ["modelId": "gemini-4-hydrogen-sonar", "remainingFraction": 0.85, "resetTime": early],
                ["modelId": "models/gemini-2.5-pro", "remainingFraction": 0.85, "resetTime": late],
            ]]),
        ])
        var limits = S.limits(record)
        XCTAssertEqual(titles(record), ["Session", "Claude/GPT Weekly"], "\(record)")
        XCTAssertEqual(limits.map { S.round3($0["percent"]) }, [0.15, 0.1])
        XCTAssertTrue(S.sameInstant(limits[0]["resetsAt"], early))
        XCTAssertEqual(str(limits[1]["resetsAt"]), "")
        XCTAssertEqual(record["tierLabel"] as? String, "Ultra")
        XCTAssertEqual(record["accountName"] as? String, "me@example.com")
        let quotaBodies = box.requests.filter { $0.url!.absoluteString.hasSuffix(QUOTA) }.map { parseJSON($0.httpBody ?? Data()) as? JSONObject ?? [:] }
        XCTAssertEqual(quotaBodies.map { str($0["project"]) }, ["aicode-consumers"])
        XCTAssertEqual(box.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer token-main")

        // A transient 500 on retrieveUserQuota preserves the cached Gemini limit
        // as stale rather than overwriting it with empty limits.
        record = agy([
            (TIER, ["paidTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"]]),
            (SUMMARY, ["groups": [["displayName": "Claude and GPT models", "buckets": [["window": "5h", "remainingFraction": 1.0]]]]]),
            (QUOTA, 500),
        ])
        XCTAssertEqual(record["limitsStale"] as? Bool, true, "\(record)")
        XCTAssertEqual(S.limits(record).map { S.round3($0["percent"]) }, [0.15, 0.1])

        // An untouched Gemini bucket (0% used) drops Google's rolling now+5h reset.
        machine()
        record = agy([
            (TIER, ["paidTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"]]),
            (SUMMARY, ["groups": [["displayName": "Claude and GPT models", "buckets": [["window": "5h", "remainingFraction": 1.0]]]]]),
            (QUOTA, ["buckets": [["modelId": "gemini-3-flash", "remainingFraction": 1.0, "resetTime": S.isoIn(5 * 3600)]]]),
        ])
        limits = S.limits(record)
        XCTAssertEqual(titles(record), ["Session"])
        XCTAssertEqual(finite(limits[0]["percent"]), 0)
        XCTAssertEqual(str(limits[0]["resetsAt"]), "")

        // A summary that already carries a Gemini group never asks retrieveUserQuota.
        machine()
        record = agy([
            (TIER, ["paidTier": ["id": "g1-pro-tier", "name": "Google AI Pro"]]),
            (SUMMARY, ["groups": [["displayName": "Gemini Models", "buckets": [["window": "5h", "remainingFraction": 0.75, "resetTime": early]]]]]),
        ])
        XCTAssertEqual(S.limits(record).map { S.round3($0["percent"]) }, [0.25])
        XCTAssertTrue(box.requests.filter { $0.url!.absoluteString.hasSuffix(QUOTA) }.isEmpty)

        // A 404 on retrieveUserQuota degrades cleanly to the summary's limits.
        machine()
        record = agy([
            (TIER, ["paidTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"]]),
            (SUMMARY, ["groups": [["displayName": "Claude and GPT models", "buckets": [["window": "5h", "remainingFraction": 1.0]]]]]),
            (QUOTA, 404),
        ])
        XCTAssertEqual(record["tierLabel"] as? String, "Ultra")
        XCTAssertTrue(S.limits(record).isEmpty)
        XCTAssertEqual(record["usageStatusText"] as? String, "")

        // A refused sign-in with nothing else to try is a sign-in to repair.
        machine()
        record = agy([(TIER, 401)])
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["authHelpText"] as? String, "Google refused the Antigravity sign-in `agy` keeps. Start `agy` to sign in again.")

        // A lapsed token with a refresh token behind it pauses the limits.
        machine(expiry: S.isoIn(-3600))
        record = agy([])
        XCTAssertEqual(record["usageStatusText"] as? String, "Limits paused")
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testAgyCLI() {
        // When the official agy CLI is installed, limits come from `agy -p
        // /usage` without direct HTTP calls to Google's private API, even if
        // the cached access token has lapsed; epoch-0 reset times are dropped.
        let early = S.isoIn(2 * 3600), week = S.isoIn(3 * 86400), threeP = S.isoIn(23 * 3600)
        let payload: JSONObject = ["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": [
            ["name": "Gemini Models", "buckets": [
                ["id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.48, "reset_time": week],
                ["id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.94, "reset_time": early],
            ]],
            ["name": "Claude and GPT models", "buckets": [
                ["id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.185, "reset_time": threeP],
                ["id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"],
            ]],
        ]]]]
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        machine(agyScript: "cat <<'JSON'\n\(json)\nJSON", expiry: S.isoIn(-3600))
        var record = agy([])
        let limits = S.limits(record)
        XCTAssertEqual(titles(record), ["Session", "Weekly", "Claude/GPT Weekly"], "\(record)")
        XCTAssertEqual(limits.map { S.round3($0["percent"]) }, [0.06, 0.52, 0.815])
        XCTAssertTrue(S.sameInstant(limits[0]["resetsAt"], early) && S.sameInstant(limits[1]["resetsAt"], week) && S.sameInstant(limits[2]["resetsAt"], threeP))
        XCTAssertTrue(box.requests.isEmpty)
        XCTAssertEqual(record["limitsStale"] as? Bool, false)

        // An auth failure from agy keeps cached limits stale and never falls
        // back to Google's private API with agy's OAuth token.
        box.script("agy", #"printf '{"status":"ERROR","error":"unauthenticated: please sign in"}'; exit 1"#)
        record = agy([(TIER, [:]), (SUMMARY, [:])])
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(S.limits(record).count, 3)
        XCTAssertTrue(box.requests.isEmpty)

        // A sign-in prompt must never reach the browser: the probe puts
        // `open` (macOS) and `xdg-open` (Linux) shims ahead on PATH.
        box.script("open", #": > "$HOME/browser-opened""#)
        box.script("xdg-open", #": > "$HOME/browser-opened""#)
        box.script("agy", "open https://example.test/; xdg-open https://example.test/; echo 'Authentication required. Please visit the URL to log in:' >&2; exit 1")
        record = agy([])
        XCTAssertFalse(Paths.exists(box.home.appendingPathComponent("browser-opened")))
        XCTAssertEqual(record["usageStatusText"] as? String, "Sign-in expired")
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(record["retryAdvised"] as? Bool, false)

        // A network failure reported by agy schedules a retry.
        box.script("agy", #"printf '{"status":"ERROR","error":"dial tcp: lookup failed"}'; exit 1"#)
        record = agy([])
        XCTAssertEqual(record["retryAdvised"] as? Bool, true)
        XCTAssertEqual(record["limitsStale"] as? Bool, true)

        // Unreadable CLI output keeps the previous limits.
        box.script("agy", #"printf '\377'"#)
        record = agy([])
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
        XCTAssertEqual(S.limits(record).count, 3)
        XCTAssertEqual(record["retryAdvised"] as? Bool, false)
        XCTAssertTrue(box.requests.isEmpty)

        // A local agy failure still lets a lapsed omp sign-in renew and answer.
        let ompCredential = String(decoding: try! JSONSerialization.data(withJSONObject: [
            "type": "oauth", "access": "omp-lapsed", "refresh": "omp-refresh", "expires": 1, "email": "me@example.com",
        ]), as: UTF8.self)
        box.sqlite(".omp/agent/agent.db", [
            ("CREATE TABLE auth_credentials (provider TEXT, credential_type TEXT, disabled_cause TEXT, data TEXT)", []),
            ("INSERT INTO auth_credentials VALUES ('google-antigravity', 'oauth', NULL, ?)", [ompCredential]),
        ])
        let ompPayload = String(decoding: try! JSONSerialization.data(withJSONObject: ["reports": [[
            "provider": "google-antigravity", "metadata": ["email": "me@example.com"], "limits": [
                ["label": "Gemini Models", "window": ["id": "weekly", "resetsAt": week], "amount": ["usedFraction": 0.4]],
            ],
        ]]]), as: UTF8.self)
        box.script("omp", "cat <<'JSON'\n\(ompPayload)\nJSON")
        box.script("agy", #"printf "garbage"; exit 1"#)
        record = agy([])
        XCTAssertEqual(titles(record), ["Weekly"], "\(record)")
        XCTAssertEqual(S.limits(record).map { S.round3($0["percent"]) }, [0.4])
        XCTAssertTrue(S.sameInstant(S.limits(record)[0]["resetsAt"], week))
        XCTAssertEqual(record["limitsStale"] as? Bool, false)
    }

    func testLocalStats() {
        machine()
        try? FileManager.default.removeItem(at: box.home.appendingPathComponent("agy/antigravity-oauth-token"))
        let now = Int(Date().timeIntervalSince1970 * 1000)
        box.write("agy/history.jsonl", """
        {"display":"hi","timestamp":\(now),"workspace":"/w","type":"prompt","conversationId":"child"}
        {"display":"again","timestamp":\(now),"workspace":"/w","type":"prompt"}
        {"display":"undated","timestamp":0}
        not json
        """)
        let modified = ISOTime.string(Date()).replacingOccurrences(of: "T", with: " ")
        box.sqlite(box.home.appendingPathComponent("agy/conversation_summaries.db").path, [
            ("CREATE TABLE conversation_summaries (conversation_id TEXT, last_modified_time datetime, parent_conversation_id TEXT NOT NULL DEFAULT '')", []),
            ("INSERT INTO conversation_summaries VALUES ('parent', ?, '')", [modified]),
            ("INSERT INTO conversation_summaries VALUES ('child', '0001-01-01 00:00:00+00:00', 'parent')", []),
            ("INSERT INTO conversation_summaries VALUES ('other', '0001-01-01 00:00:00+00:00', '')", []),
        ])
        let stamp = ISOTime.string(Date())
        box.write("agy/brain/parent/.system_generated/logs/transcript.jsonl", """
        {"type":"step","content":"Switched via `Model Selection` to Gemini 3.8 Flash (High). Done"}
        {"type":"step","created_at":"\(stamp)","usage":{"prompt_token_count":100,"cached_content_token_count":40,"candidates_token_count":10,"thoughts_token_count":5}}
        {"type":"step","created_at":"\(stamp)","model":"gemini_4 hydrogen (high)","input_tokens":7,"output_tokens":3,"cache_read_tokens":2}
        {"type":"step","created_at":true,"usage":{"prompt_token_count":true}}
        """)
        let record = box.collect(AgyCollector())
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["hasLocalStats"] as? Bool, true)
        XCTAssertEqual(number(record["totalPrompts"]), 2)
        XCTAssertEqual(number(record["todayPrompts"]), 2)
        // parent (child rolls into it) and other.
        XCTAssertEqual(number(record["totalSessions"]), 2)
        let usage = obj(record["modelUsage"])
        XCTAssertEqual(Set(usage.keys), ["gemini-3.8-flash-high", "gemini-4-hydrogen-high"], "\(usage)")
        XCTAssertEqual(obj(usage["gemini-3.8-flash-high"]) as NSDictionary,
                       ["inputTokens": 60, "outputTokens": 15, "cacheReadInputTokens": 40, "cacheCreationInputTokens": 0] as NSDictionary)
        XCTAssertEqual(number(record["todayTotalTokens"]), 127)
        // Signed in nowhere: waiting for auth, with local stats shown.
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")
    }

    func testNothingHere() {
        machine()
        try? FileManager.default.removeItem(at: box.home.appendingPathComponent("agy"))
        let record = box.collect(AgyCollector())
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertEqual(record["name"] as? String, "Gemini")
        XCTAssertTrue(box.requests.isEmpty)
    }

    func testKeyringDecoding() {
        XCTAssertEqual(normalizeTierLabel("Google AI Ultra", "g1-ultra-tier"), "Ultra")
        XCTAssertEqual(normalizeTierLabel("", "standard-tier"), "Standard")
        XCTAssertEqual(normalizeTierLabel("Google AI Something"), "Something")
        XCTAssertEqual(agyModelKey("Gemini 3.8 Flash (High)"), "gemini-3.8-flash-high")
        XCTAssertNil(agyParseTime("0001-01-01T00:00:00Z"))
        XCTAssertNil(agyParseTime(true))
        XCTAssertNotNil(agyParseTime("1764600000"))
    }
}
