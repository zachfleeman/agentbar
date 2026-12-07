import Foundation
import AgentBarCore

// Collect GitHub Copilot usage into one display-ready JSON record
//.
//
// GitHub exposes no supported personal-account usage API — the Copilot REST
// endpoints are organization- or enterprise-scoped — but the Copilot CLI keeps
// two local sources this collector reads. The primary one is the session store
// (~/.copilot/session-store.db): its assistant_usage_events table records every
// billed request with day, model, session, token split, and cost in nano AI
// units (1e9 nano units = 1 AI credit at 1 cent). The fallback, for CLI
// versions whose store predates that table, is the session transcript directory
// (~/.copilot/session-state/<id>/events.jsonl), whose shutdown events carry the
// same per-model token split and cost. The record prefers whichever source
// produced numbers, never both.
//
// The monthly meter is an allowance of AI credits: GitHub's own account-wide
// figure from the internal quota endpoint (the same one the editor plugins
// use), asked with a token from COPILOT_QUOTA_TOKEN, GH_TOKEN, GITHUB_TOKEN, or
// `gh auth token`. It names the plan, the allowance, and when it resets, and a
// failed check keeps the last answer, marked stale. An answer under 15 seconds
// old is reused rather than asked again (--force always asks), and `gh` is only
// run when GitHub is actually asked. Only when it can't be asked at all does a
// monthlyCredits budget from ~/.config/agentbar/agents/copilot.json give a local
// estimate, labeled as one, of this machine's CLI spend:
//
//   { "monthlyCredits": 1500, "remote": true }
//
// remote turns the quota probe off when false, and on even without a Copilot
// CLI home when true; by default it runs only where the CLI has been used.

public struct CopilotCollector: Collector {
    public let id = "copilot"
    public let name = "GitHub Copilot"
    public init() {}

    static let authHelp = "Run `gh auth login`, or set COPILOT_QUOTA_TOKEN, to show Copilot's monthly allowance."
    static let nanoPerCredit: Double = 1_000_000_000
    static let quotaURL = "https://api.github.com/copilot_internal/user"
    static let remoteTimeout: TimeInterval = 6

    // Plan names as the quota endpoint spells them.
    static let apiPlanLabels = [
        "individual": "Pro", "individual_pro": "Pro+", "business": "Business",
        "enterprise": "Enterprise", "free": "Free", "max": "Max",
    ]

    static let tokenKeys = ["inputTokens", "outputTokens", "cacheReadInputTokens", "cacheCreationInputTokens"]

    /// `gh auth token --hostname github.com`, nil when gh isn't there or
    /// fails. Tests replace it so they never run the real gh. The token is
    /// never printed or kept.
    nonisolated(unsafe) public static var ghToken: @Sendable () -> String? = {
        // gh follows GH_HOST without --hostname, and an Enterprise token must
        // never go to api.github.com.
        guard let result = Shell.run("gh", ["auth", "token", "--hostname", "github.com"], timeout: remoteTimeout),
              result.status == 0, !result.timedOut else { return nil }
        let token = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Whether gh is installed. Tests replace it.
    nonisolated(unsafe) public static var ghInstalled: @Sendable () -> Bool = { Shell.which("gh") != nil }

    static func readConfig() -> JSONObject { readJSON(Paths.agentConfigDir.appendingPathComponent("copilot.json")) }

    static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    static func nextMonthStart(_ now: Date) -> Date {
        let parts = utc.dateComponents([.year, .month], from: now)
        let start = utc.date(from: parts)!
        return utc.date(byAdding: .month, value: 1, to: start)!
    }

    /// A cost from disk, 0 when it can't be trusted: like number(), an
    /// infinite or huge figure is a damaged field, not spend that fills the
    /// allowance on its own.
    static func positiveFloat(_ value: Any?) -> Double {
        guard pyTruthy(value) else { return 0 }
        var n: Double?
        if let x = jsonNumber(value) { n = x } else if isJSONBool(value) { n = 1 }
        else if let s = value as? String { n = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard let n, n.isFinite, n > 0, n < numberCeiling else { return 0 }
        return n
    }

    static func creditsFromNano(_ nano: Any?) -> Double { positiveFloat(nano) / nanoPerCredit }

    /// Map Copilot's token counts onto the panel's four disjoint buckets.
    ///
    /// Copilot's input count is the whole prompt, cache reads and writes
    /// included, and its output count already includes reasoning tokens. The
    /// buckets are disjoint, like the other collectors', so the cached part
    /// comes off input and reasoning is never added a second time.
    static func tokenSplit(_ prompt: Any?, _ output: Any?, _ cacheRead: Any?, _ cacheWrite: Any?) -> [String: Int] {
        let read = tokenCount(cacheRead), write = tokenCount(cacheWrite)
        return [
            "inputTokens": max(0, tokenCount(prompt) - read - write),
            "outputTokens": tokenCount(output),
            "cacheReadInputTokens": read,
            "cacheCreationInputTokens": write,
        ]
    }

    static func cleanName(_ value: Any?) -> String {
        guard pyTruthy(value) else { return "" }
        let text = (value as? String) ?? (value is NSNumber ? str(value) : sqliteText(value))
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A store or transcript timestamp as a moment.
    ///
    /// Accepts ISO-8601 (with or without Z; without a zone is UTC) and epoch
    /// seconds or milliseconds. As in localDay(), zero, a huge or negative
    /// number, NaN, a boolean, a date outside 2000-2100, and anything else
    /// collapse to nil; the caller falls back to the file's time or the local
    /// date.
    static func parseEventTime(_ raw: Any?) -> Date? {
        var value = raw
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            value = t
            if !t.isEmpty && t.allSatisfy(\.isNumber) {
                // ASCII digits only, and few enough to be a time.
                value = t.allSatisfy(\.isASCII) && t.count <= 20 ? NSNumber(value: Double(t) ?? 0) : nil
            }
        }
        guard let value, !(value is NSNull), (value as? String) != "", !isJSONBool(value) else { return nil }
        var parsed: Date?
        if let n = jsonNumber(value) ?? (value as? Double) ?? (value as? Int64).map(Double.init) {
            if number(NSNumber(value: n)) <= 0 { return nil }
            let seconds = n > 10_000_000_000 ? n / 1000 : n
            parsed = Date(timeIntervalSince1970: seconds)
        } else {
            parsed = ISOTime.parse(value as? String ?? str(value), assumeUTC: true)
        }
        guard let parsed else { return nil }
        let year = utc.component(.year, from: parsed)
        guard (2000...2100).contains(year) else { return nil }
        return parsed
    }

    static func monthKey(_ date: Date) -> String {
        let c = utc.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year!, c.month!)
    }

    static func utcMonthKey(_ value: Any?) -> String { parseEventTime(value).map(monthKey) ?? "" }

    static func blankStats() -> JSONObject { emptyStats().merging(["monthCredits": 0.0]) { _, new in new } }

    // MARK: - aggregate

    /// Running aggregate shared by both scans, on the shared stats fields.
    ///
    /// Unlike a pi or opencode reply, a Copilot prompt and the tokens it spent
    /// arrive apart (a transcript books a segment's tokens at its shutdown), so
    /// each is counted on its own, along with the month's spend.
    final class UsageTally {
        let stats = Stats()
        let currentUTCMonth = CopilotCollector.monthKey(Date())
        var monthCredits = 0.0

        var today: String { stats.today }

        // Tokens no prompt and no one session is known for: a segment's spend.
        func usage(_ model: String, _ day: String, _ tokens: [String: Int]) {
            stats.add(day: day, session: nil, model: model, input: tokens["inputTokens"] ?? 0, output: tokens["outputTokens"] ?? 0,
                      cacheRead: tokens["cacheReadInputTokens"] ?? 0, cacheWrite: tokens["cacheCreationInputTokens"] ?? 0, prompts: 0)
        }

        // The allowance window is the current UTC month, matching the reset
        // boundary; older spend belongs to windows that are already over.
        func spend(_ monthKey: String, _ credits: Double) {
            if monthKey == currentUTCMonth { monthCredits += credits }
        }

        func snapshot() -> JSONObject {
            var s = stats.snapshot()
            s["monthCredits"] = (monthCredits * 1_000_000).rounded() / 1_000_000
            return s
        }
    }

    // MARK: - store scan
    //
    // The session store's assistant_usage_events table records one row per
    // billed assistant request with day, model, session, the token split, and
    // the cost in total_nano_aiu. Rows stream through the tally rather than
    // being fetched, so lifetime totals cover the whole store at constant
    // memory. A row with no time is today's, and one whose time can't be
    // trusted counts nowhere.
    //
    // Current CLIs also say who started each request: initiator "user" is a
    // prompt typed into the session, and "agent" the follow-up calls the agent
    // made on its own. And a request GitHub served carries GitHub's usage
    // report, its copilot_usage_model and cost; one sent to a custom provider
    // (BYOK, COPILOT_PROVIDER_BASE_URL) has neither, so that provider billed
    // it, not Copilot, and it stays out of this record. A store from before
    // these columns counts every row as Copilot's, and its prompts can't be
    // told apart.

    /// The stats, and how many dated rows the store held: a store with none
    /// falls back on the transcripts.
    static func scanStore(_ db: CollectorSQLiteDB) -> (JSONObject, Int) {
        let tally = UsageTally()
        var rowsSeen = 0
        let columns = db.columns("assistant_usage_events")
        let knowsInitiator = columns.contains("initiator")
        let knowsBilling = columns.contains("copilot_usage_model")
        let optional = ["initiator", "agent_id", "copilot_usage_model"].filter(columns.contains)
        let extra = optional.map { ", " + $0 }.joined()
        func at(_ row: [Any?], _ name: String) -> Any? {
            guard let i = optional.firstIndex(of: name) else { return nil }
            return row[8 + i]
        }
        do {
            try db.each("SELECT session_id, model, created_at, total_nano_aiu, input_tokens,"
                        + " output_tokens, cache_read_tokens, cache_write_tokens" + extra
                        + " FROM assistant_usage_events") { row in
                let sessionID = cleanName(row[0])
                guard let day = localDay(sqliteValue(row[2])) else { return }
                rowsSeen += 1
                if knowsBilling && at(row, "copilot_usage_model") == nil && row[3] == nil { return }
                if knowsInitiator {
                    let typed = cleanName(at(row, "initiator")) == "user"
                        && !(optional.contains("agent_id") && !cleanName(at(row, "agent_id")).isEmpty)
                    tally.stats.addPrompts(day: day, session: sessionID.isEmpty ? "unknown" : sessionID, count: typed ? 1 : 0)
                } else {
                    tally.stats.addPrompts(day: day, session: sessionID.isEmpty ? "unknown" : sessionID)
                }
                tally.spend(utcMonthKey(sqliteValue(row[2])), creditsFromNano(sqliteValue(row[3])))
                let model = cleanName(row[1])
                tally.usage(model.isEmpty ? "copilot" : model, day,
                            tokenSplit(sqliteValue(row[4]), sqliteValue(row[5]), sqliteValue(row[6]), sqliteValue(row[7])))
            }
        } catch {
            return (blankStats(), 0)
        }
        // Without an initiator a row is a billed model request, and one prompt
        // can make many, so its count stays out of the panel's prompt totals.
        var stats = tally.snapshot()
        stats["hasPromptStats"] = knowsInitiator
        return (stats, rowsSeen)
    }

    // MARK: - transcript fallback
    //
    // A CLI whose store predates the assistant_usage_events table still writes
    // one events.jsonl per session, one {"type", "timestamp", "data"} event per
    // line:
    //
    // - user.message is a prompt. data.source marks messages a skill, a
    //   subagent, or the CLI itself injected; those are not the user's prompts.
    // - session.shutdown carries data.modelMetrics: per-model token usage and
    //   cost (totalNanoAiu), cumulative for the session across resumes. The
    //   growth since the previous shutdown is the usage of the segment that
    //   just ended, spread over the days that segment's replies landed on.
    // - assistant.message carries data.outputTokens per reply. It dates a
    //   segment's usage, and stands in for a segment still running with no
    //   shutdown yet.

    static func isPrompt(_ type: Any?, _ data: JSONObject) -> Bool {
        (type as? String) == "user.message" && ["", "user"].contains(cleanName(data["source"]))
    }

    static func shutdownMetrics(_ data: JSONObject) -> [(String, [String: Double])] {
        guard let metrics = data["modelMetrics"] as? JSONObject else { return [] }
        var totals: [(String, [String: Double])] = []
        for (model, value) in metrics.sorted(by: { $0.key < $1.key }) {
            guard let entry = value as? JSONObject else { continue }
            let usage = obj(entry["usage"])
            var t = tokenSplit(usage["inputTokens"], usage["outputTokens"], usage["cacheReadTokens"], usage["cacheWriteTokens"]).mapValues(Double.init)
            t["credits"] = creditsFromNano(entry["totalNanoAiu"])
            let name = cleanName(model)
            let key = name.isEmpty ? "copilot" : name
            if let i = totals.firstIndex(where: { $0.0 == key }) { totals[i].1 = t } else { totals.append((key, t)) }
        }
        return totals
    }

    /// Split a whole total in proportion to positive weights, summing exactly.
    static func apportion(_ total: Int, _ weights: [Int]) -> [Int] {
        let whole = weights.reduce(0, +)
        var shares: [Int] = []
        var given = 0, running = 0
        for weight in weights {
            running += weight
            // Python's // floors; totals and weights here are never negative.
            let share = total * running / whole - given
            shares.append(share)
            given += share
        }
        return shares
    }

    struct Reply { let model: String; let day: String; let month: String; let output: Int }

    /// Book one model's usage for a finished segment on the days it happened.
    ///
    /// A segment can span midnight, and its shutdown only reports totals.
    /// Output splits by each day's reply output, which the transcript records
    /// exactly. Input, cache, and cost split by reply count: every reply is one
    /// model call that resends the context, so calls, not output, track what
    /// was read.
    static func spreadSegment(_ tally: UsageTally, _ model: String, _ delta: [String: Int], _ credits: Double,
                              _ replies: [Reply], _ shutdownSlot: (String, String)) {
        var order: [String] = []
        var slots: [String: (day: String, month: String, calls: Int, output: Int)] = [:]
        for reply in replies where reply.model == model {
            let key = reply.day + "\0" + reply.month
            if slots[key] == nil { order.append(key); slots[key] = (reply.day, reply.month, 0, 0) }
            slots[key]!.calls += 1
            slots[key]!.output += reply.output
        }
        if order.isEmpty {
            let key = shutdownSlot.0 + "\0" + shutdownSlot.1
            order.append(key)
            slots[key] = (shutdownSlot.0, shutdownSlot.1, 1, 0)
        }
        let calls = order.map { slots[$0]!.calls }
        var outputs = order.map { slots[$0]!.output }
        if outputs.reduce(0, +) <= 0 { outputs = calls }
        var split: [String: [Int]] = [:]
        for key in tokenKeys { split[key] = apportion(delta[key] ?? 0, key == "outputTokens" ? outputs : calls) }
        let allCalls = Double(calls.reduce(0, +))
        for (index, key) in order.enumerated() {
            let slot = slots[key]!
            tally.usage(model, slot.day, Dictionary(uniqueKeysWithValues: tokenKeys.map { ($0, split[$0]![index]) }))
            tally.spend(slot.month, credits * Double(calls[index]) / allCalls)
        }
    }

    static func scanTranscript(_ eventFile: URL, _ sessionKey: String, _ tally: UsageTally) throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: eventFile.path)
        let sessionMtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let data = try Data(contentsOf: eventFile)

        // Session totals as of the last shutdown, and the replies since then.
        var reported: [String: [String: Double]] = [:]
        var replies: [Reply] = []

        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let entry = parseJSON(Data(line)) as? JSONObject else { continue }
            let type = entry["type"]
            guard let eventData = entry["data"] as? JSONObject else { continue }

            // A line with no time is the file's; one whose time can't be
            // trusted counts nowhere, as in every other collector.
            let stamped = entry["timestamp"]
            var parsed = parseEventTime(stamped)
            if parsed == nil && stamped != nil && !(stamped is NSNull) { continue }
            if parsed == nil && sessionMtime > 0 { parsed = Date(timeIntervalSince1970: sessionMtime) }
            let day = parsed.map(Day.string) ?? tally.today
            let month = parsed.map(monthKey) ?? ""

            if isPrompt(type, eventData) {
                tally.stats.addPrompts(day: day, session: sessionKey)
            } else if (type as? String) == "assistant.message" {
                let model = cleanName(eventData["model"])
                replies.append(Reply(model: model.isEmpty ? "copilot" : model, day: day, month: month, output: tokenCount(eventData["outputTokens"])))
            } else if (type as? String) == "session.shutdown" {
                for (model, totals) in shutdownMetrics(eventData) {
                    let before = reported[model] ?? [:]
                    var delta: [String: Int] = [:]
                    for key in tokenKeys { delta[key] = max(0, Int(totals[key]! - (before[key] ?? 0))) }
                    spreadSegment(tally, model, delta, max(0.0, totals["credits"]! - (before["credits"] ?? 0)), replies, (day, month))
                    reported[model] = totals
                }
                // The shutdown totals already count these replies.
                replies.removeAll()
            }
        }
        for reply in replies {
            var bucket = emptyBucket()
            bucket["outputTokens"] = reply.output
            tally.usage(reply.model, reply.day, bucket)
        }
    }

    /// The stats, and whether every transcript was read: one that couldn't be
    /// leaves the totals short, so they must not be cached.
    static func scanTranscripts(_ root: URL) -> (JSONObject, Bool) {
        guard Paths.isDir(root) else { return (blankStats(), true) }
        let tally = UsageTally()
        var complete = true
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return (blankStats(), false) }
        for name in names.sorted() {
            let dir = root.appendingPathComponent(name)
            guard Paths.isDir(dir) else { continue }
            let file = dir.appendingPathComponent("events.jsonl")
            guard Paths.isFile(file) else { continue }
            do { try scanTranscript(file, name, tally) } catch { complete = false }
        }
        return (tally.snapshot(), complete)
    }

    // MARK: - scan

    /// The stats, and whether they are complete: a store that is there but
    /// could not be read leaves only the transcripts, which newer CLIs may not
    /// write.
    static func directScan(_ home: URL) -> (JSONObject, Bool) {
        let store = home.appendingPathComponent("session-store.db")
        let db = CollectorSQLiteDB(store, timeoutMs: 5000)
        // A file that isn't a database only says so when it is first read.
        guard let db, (try? db.exec("SELECT 1 FROM sqlite_master LIMIT 1")) != nil else {
            let (stats, complete) = scanTranscripts(home.appendingPathComponent("session-state"))
            return (stats, complete && !Paths.exists(store))
        }
        if (try? db.tables())?.contains("assistant_usage_events") == true {
            let (stats, rowsSeen) = scanStore(db)
            if rowsSeen > 0 { return (stats, true) }
        }
        // A store without the usage table, or one that is still empty, falls
        // back to the transcripts exactly like a store-less machine.
        return scanTranscripts(home.appendingPathComponent("session-state"))
    }

    // MARK: - remote quota

    static func envToken() -> String {
        for name in ["COPILOT_QUOTA_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"] {
            if let value = Env.get(name) { return value }
        }
        return ""
    }

    /// Who `gh` is signed in to github.com as, from its hosts.yml.
    ///
    /// Read as plain lines rather than YAML: only the host's own `user:` key
    /// matters, and reading it costs no process, so a reused answer never has
    /// to run `gh` to know whose it is. (gh keeps ~/.config/gh on macOS too.)
    static func ghUser() -> String {
        let config = Env.get("GH_CONFIG_DIR").map(Paths.expand) ?? Paths.xdgConfigHome.appendingPathComponent("gh")
        guard let data = try? Data(contentsOf: config.appendingPathComponent("hosts.yml")),
              let text = String(data: data, encoding: .utf8) else { return "" }
        var inHost = false
        var childIndent: Int?
        for line in text.components(separatedBy: "\n") {
            let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.isEmpty || stripped.hasPrefix("#") { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            if indent == 0 {
                inHost = stripped == "github.com:"
                childIndent = nil
                continue
            }
            if !inHost { continue }
            if childIndent == nil { childIndent = indent }
            if indent == childIndent && stripped.hasPrefix("user:") {
                return String(stripped.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            }
        }
        return ""
    }

    /// Who the quota is asked as, and the token when it is already in hand.
    ///
    /// Environment first, so a user can scope exactly what this sees, then the
    /// `gh` CLI's own credential store. An exported token keys by itself (the
    /// limits cache hashes whatever it is keyed by). gh keys by the account its
    /// hosts.yml names, and its token is only fetched when GitHub is asked; a
    /// hosts.yml without a user falls back to fetching it now. Nothing here is
    /// ever stored or logged.
    static func githubCredential() -> (identity: String, token: String) {
        let token = envToken()
        if !token.isEmpty { return (token, token) }
        let user = ghInstalled() ? ghUser() : ""
        if !user.isEmpty { return ("gh:github.com:\(user)", "") }
        if let token = ghToken() { return (token, token) }
        return ("", "")
    }

    /// A quota amount as GitHub sends it, or nil when it isn't a readable one.
    static func quotaAmount(_ value: Any?) -> Double? {
        if isJSONBool(value) { return nil }
        let amount: Double?
        if let n = jsonNumber(value) { amount = n }
        else if let s = value as? String { amount = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        else { return nil }
        guard let amount, amount.isFinite, amount >= 0 else { return nil }
        return amount
    }

    /// Ask GitHub for the account-wide credit balance.
    static func askQuota(_ token: String) async -> JSONObject {
        let request = HTTP.request(quotaURL, headers: [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "User-Agent": "agentbar",
        ])
        let payload: Any
        do {
            payload = try await HTTP.json(request, timeout: remoteTimeout, limit: 2_000_000)
        } catch {
            if error.status != 0 { return ["available": false, "reason": "http-\(error.status)"] }
            // No route, no DNS, refused, reset or timed out: nothing answered.
            if error.transport { return ["available": false, "reason": "unreachable"] }
            // A reply that came back cut short or unreadable is still an answer
            // from GitHub.
            return ["available": false, "reason": "bad-payload"]
        }
        guard let body = payload as? JSONObject else { return ["available": false, "reason": "bad-payload"] }
        guard let snapshot = (body["quota_snapshots"] as? JSONObject)?["premium_interactions"] as? JSONObject else {
            return ["available": false, "reason": "no-quota"]
        }

        // Under token-based billing the snapshot counts AI credits directly;
        // only the local store and transcripts count in nano units. GitHub's
        // snapshot says what is left, as remaining, quota_remaining or
        // percent_remaining, so the amount used is the entitlement less that; a
        // credits_used amount is still read first where one is sent. A limited
        // allowance needs both amounts: one missing or unreadable would pass
        // for no meter or an untouched allowance and replace the last good
        // answer, so it is a failed check instead.
        let unlimited = GrokCollector.isTrue(snapshot["unlimited"])
        let entitlement = quotaAmount(snapshot["entitlement"])
        var used = quotaAmount(snapshot["credits_used"])
        if used == nil, let entitlement {
            let remaining = quotaAmount(snapshot["remaining"]) ?? quotaAmount(snapshot["quota_remaining"])
            if let remaining {
                used = max(0, entitlement - remaining)
            } else if let percentRemaining = quotaAmount(snapshot["percent_remaining"]) {
                used = entitlement * max(0, 100 - percentRemaining) / 100
            }
        }
        if !unlimited && (entitlement == nil || used == nil) { return ["available": false, "reason": "bad-payload"] }
        let plan = str(body["copilot_plan"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return [
            "available": true,
            "unlimited": unlimited,
            "entitlement": entitlement ?? 0.0,
            "used": used ?? 0.0,
            "resetsAt": str(body["quota_reset_date_utc"]),
            "planLabel": apiPlanLabels[plan] ?? "",
        ]
    }

    /// The live quota, or the last good one marked stale.
    ///
    /// Every failure is soft: a missing token, an offline machine, or a
    /// changed payload keeps the last answer this account got, marked stale, or
    /// leaves the record on its local stats rather than failing the whole
    /// collection. Each account keeps its own cache, so a machine signed in to
    /// another account never shows the last one's allowance.
    static func fetchRemoteQuota(_ force: Bool) async -> JSONObject {
        var (identity, token) = githubCredential()
        if identity.isEmpty { return ["available": false, "reason": "no-token"] }
        let prefix = "gh:github.com:"
        let accountName = identity.hasPrefix(prefix) ? String(identity.dropFirst(prefix.count)) : ""

        // The cache keeps GitHub's answer itself rather than meter rows: the
        // meter is drawn from it at print time, budget and reset date included.
        let cache = LimitsCache("copilot", identity)
        let cached = cache.data
        // A panel opened and shut repeatedly must not turn into a request (and
        // a gh process) per flick, so an answer this recent is the answer.
        if pyTruthy(cached["available"]) && cache.fresh(force, allowEmpty: true) {
            return openQuota(cached.merging(["stale": false, "accountName": accountName]) { _, new in new })
        }

        // hosts.yml still naming the account while `gh auth token` fails is gh
        // or its credential store having a bad moment, not a sign-out (signing
        // out drops the account from hosts.yml), so that account's last
        // allowance stands, stale, like any other failed check.
        if token.isEmpty { token = ghToken() ?? "" }
        var quota: JSONObject
        if token.isEmpty {
            quota = ["available": false, "reason": "no-token"]
        } else {
            quota = await askQuota(token)
        }
        if pyTruthy(quota["available"]) {
            quota["stale"] = false
            quota["fetchedAtMs"] = cache.save([], extra: quota)
            quota["accountName"] = accountName
            return quota
        }
        if pyTruthy(cached["available"]) {
            return openQuota(cached.merging(["stale": true, "failure": str(quota["reason"]), "accountName": accountName]) { _, new in new })
        }
        if !accountName.isEmpty { quota["accountName"] = accountName }
        return quota
    }

    // A kept answer describes its own allowance window and nothing after it:
    // once GitHub's reset date passes, its usage is back at zero and the next
    // reset is unknown until GitHub is asked again. One without a reset date
    // is kept as it is.
    static func openQuota(_ cached: JSONObject) -> JSONObject {
        var quota = cached
        if let resets = parseEventTime(str(cached["resetsAt"])), resets <= Date() {
            quota["used"] = 0.0
            quota["resetsAt"] = ""
        }
        return quota
    }

    // What went wrong asking GitHub, and what to do about it.
    static func quotaTrouble(_ reason: String) -> String {
        if reason == "unreachable" { return "Couldn't reach GitHub's Copilot quota endpoint. Retrying shortly." }
        if reason == "no-token" { return "The gh CLI didn't hand over its GitHub token; check `gh auth status`." }
        if reason == "http-401" || reason == "http-403" { return "GitHub refused the token for Copilot's quota. " + authHelp }
        if reason.hasPrefix("http-") { return "GitHub's Copilot quota endpoint returned status \(reason.dropFirst(5))." }
        return "GitHub's Copilot quota endpoint sent no allowance."
    }

    // MARK: - allowance

    /// The monthly allowance meter.
    ///
    /// The live figure from the quota endpoint counts every machine, editor,
    /// and agent on the entitlement, plan included. When it can't be asked, a
    /// monthlyCredits budget from the configuration gives a local estimate of
    /// this machine's CLI spend, labeled as such; without one there is no
    /// meter.
    static func allowanceLimits(_ monthCredits: Double, _ config: JSONObject, _ remote: JSONObject, _ now: Date, _ hasStats: Bool) -> JSONObject {
        var result: JSONObject = [
            "limits": [JSONObject](), "tierLabel": "", "accountName": "", "usageStatusText": "", "authHelpText": "",
            "limitsStale": false, "limitsFetchedAt": Int64(0), "retryAdvised": false,
        ]
        let failure = str(remote["failure"]), plainReason = str(remote["reason"])
        let reason = failure.isEmpty ? plainReason : failure
        result["retryAdvised"] = reason == "unreachable"

        if pyTruthy(remote["available"]) {
            result["tierLabel"] = str(remote["planLabel"])
            result["accountName"] = str(remote["accountName"])
            let stale = pyTruthy(remote["stale"])
            if stale {
                result["authHelpText"] = quotaTrouble(reason) + " Showing the last known allowance."
                // A refused token is a sign-in to redo, kept allowance or not.
                if reason == "http-401" || reason == "http-403" { result["usageStatusText"] = Status.signInExpired }
            }
            let entitlement = finite(remote["entitlement"])
            if pyTruthy(remote["unlimited"]) || entitlement <= 0 { return result }
            // GitHub's own reset date, or none: a kept window that has reset
            // has no known next one.
            let parsed = parseEventTime(str(remote["resetsAt"]))
            result["limits"] = [[
                "label": "Monthly allowance",
                "percent": min(1.0, finite(remote["used"]) / entitlement),
                "resetsAt": parsed.flatMap { $0 > now ? ISOTime.string($0) : nil } ?? "",
            ] as JSONObject]
            result["limitsStale"] = stale
            result["limitsFetchedAt"] = stamp(remote["fetchedAtMs"])
            return result
        }

        if reason == "no-token" {
            result["usageStatusText"] = Status.waitingForAuth
            result["authHelpText"] = authHelp
        } else if reason == "http-401" || reason == "http-403" {
            result["usageStatusText"] = Status.signInExpired
            result["authHelpText"] = quotaTrouble(reason)
        } else if !reason.isEmpty && reason != "disabled" {
            result["usageStatusText"] = Status.limitsUnavailable("Copilot")
            result["authHelpText"] = quotaTrouble(reason)
        }

        // A budget must not advertise a meter on a machine the CLI has never
        // touched: the estimate needs local numbers to mean anything. Its
        // window is the calendar month in UTC, the boundary GitHub documents
        // for Copilot's allowance.
        if let budget = jsonNumber(config["monthlyCredits"]), !isJSONBool(config["monthlyCredits"]), budget > 0, hasStats {
            result["limits"] = [[
                "label": "Monthly allowance (est.)",
                "percent": min(1.0, monthCredits / budget),
                "resetsAt": ISOTime.string(nextMonthStart(now)),
            ] as JSONObject]
        }
        return result
    }

    // MARK: - record

    static var homeDir: URL {
        Paths.expand(Env.get("COPILOT_HOME") ?? "~/.copilot").resolvingSymlinksInPath()
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let home = Self.homeDir
        // The digest covers the one data path the scan reads, the CLI's home.
        let (stats, _) = cachedScan(id, sources: [home.path], maxAge: options.scanMaxAge) { Self.directScan(home) }

        let config = Self.readConfig()
        let now = Date()

        // The quota probe hands a GitHub token to GitHub, so it only runs where
        // the Copilot CLI has been used, or where the configuration asks for
        // it. A machine with gh signed in but no Copilot stays an empty record.
        var remote: JSONObject = ["available": false, "reason": "disabled"]
        let setting = config["remote"]
        let explicitlyOn = GrokCollector.isTrue(setting)
        let explicitlyOff = isJSONBool(setting) && !(setting as! NSNumber).boolValue
        if explicitlyOn || (!explicitlyOff && Paths.isDir(home)) {
            remote = await Self.fetchRemoteQuota(options.force)
        }

        let monthCredits = finite(stats["monthCredits"])
        let hasStats = number(stats["totalPrompts"]) > 0 || monthCredits > 0
        let allowance = Self.allowanceLimits(monthCredits, config, remote, now, hasStats)
        let limits = allowance["limits"] as? [JSONObject] ?? []
        let ready = number(stats["totalPrompts"]) > 0 || !limits.isEmpty

        var record = baseRecord(id, name, [
            "ready": ready,
            // A store of custom-provider requests alone leaves nothing of
            // Copilot's.
            "hasLocalStats": number(stats["totalSessions"]) > 0 || !obj(stats["modelUsage"]).isEmpty,
            "hasPromptStats": !(isJSONBool(stats["hasPromptStats"]) && !(stats["hasPromptStats"] as! NSNumber).boolValue),
            "tierLabel": allowance["tierLabel"]!,
            "usageStatusText": allowance["usageStatusText"]!,
            "authHelpText": allowance["authHelpText"]!,
            "limits": limits,
            "limitsStale": allowance["limitsStale"]!,
            "limitsFetchedAt": allowance["limitsFetchedAt"]!,
        ])
        if !str(allowance["accountName"]).isEmpty { record["accountName"] = allowance["accountName"] }
        // The first probe after login often fires before the network is up.
        if allowance["retryAdvised"] as? Bool == true { record["retryAdvised"] = true }
        for key in ["todayPrompts", "todaySessions", "todayTotalTokens", "totalPrompts", "totalSessions", "activeDays"] {
            record[key] = number(stats[key])
        }
        record["todayTokensByModel"] = stats["todayTokensByModel"] ?? [String: Int]()
        record["recentDays"] = stats["recentDays"] ?? [JSONObject]()
        record["modelUsage"] = stats["modelUsage"] ?? [String: Any]()
        record["activeDates"] = stats["activeDates"] ?? [String]()
        return record
    }
}
