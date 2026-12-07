import Foundation
import AgentBarCore

// Collect Cursor usage into one display-ready JSON record
//.
//
// Cursor keeps no token counts on disk, so everything here comes from the same
// dashboard RPCs the Cursor CLI itself calls: the plan and the period meters
// from GetCurrentPeriodUsage and GetPlanInfo, tokens per model and per day from
// GetAggregatedUsageEvents. They are asked with the sign-in the Cursor CLI
// stores, or failing that the one the Cursor editor keeps in its state.vscdb
// (CursorAuth).

public struct CursorCollector: Collector {
    public let id = "cursor"
    public let name = "Cursor"
    public init() {}

    static let agentID = "cursor"
    static let authHelp = "Sign in to the Grok Build editor, or run `cursor-agent login`."
    static let apiBaseURL = "https://api2.cursor.sh"
    static let service = "aiserver.v1.DashboardService"
    static let requestTimeout: TimeInterval = 20
    static let recentDays = 7

    struct CursorError: Error, Sendable {
        let message: String
        var auth = false
        // Nothing answered at all, so the panel should try again soon.
        var transport = false
    }

    // Cursor reports whole percentages; the panel's meters take 0..1.
    static func fraction(_ value: Any?) -> Double { min(1.0, max(0.0, finite(value) / 100)) }

    // The Cursor CLI keeps its config beside auth.json and in ~/.cursor, the
    // editor under ~/Library/Application Support/Cursor (~/.config/Cursor on
    // Linux). Any of them means Cursor is used here, so a missing sign-in is
    // worth saying; without them the machine doesn't use Cursor at all.
    static func cursorInUse(_ authPath: URL) -> Bool {
        ([authPath.deletingLastPathComponent(), Paths.home.appendingPathComponent(".cursor")] + CursorAuth.editorDirs).contains(where: Paths.isDir)
    }

    // MARK: - record

    static func iso(_ epochMillis: Any?) -> String {
        let millis = number(epochMillis)
        if millis <= 0 { return "" }
        return ISOTime.string(Date(timeIntervalSince1970: Double(millis) / 1000))
    }

    // Dashboard numbers are account-global, not machine-local: every synced
    // device reports the same truth, so aggregation must not sum them. The
    // dashboard reports usage events, never prompt or session counts; the
    // panel keeps those numbers out of today's tooltip when hasPromptStats is
    // false.
    static func record(_ overrides: JSONObject = [:]) -> JSONObject {
        baseRecord(agentID, "Cursor", ["scope": "account", "hasPromptStats": false].merging(overrides) { _, new in new })
    }

    struct Client: Sendable {
        let token: String
        let baseURL: String

        init(token: String, baseURL: String) {
            self.token = token
            var url = baseURL
            while url.hasSuffix("/") { url.removeLast() }
            self.baseURL = url
        }

        func call(_ method: String, _ payload: JSONObject) async throws(CursorError) -> JSONObject {
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            let request = HTTP.request("\(baseURL)/\(CursorCollector.service)/\(method)", method: "POST", headers: [
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1",
                "Authorization": "Bearer \(token)",
                "x-cursor-client-type": "cli",
            ], body: body)
            let parsed: Any
            do {
                parsed = try await HTTP.json(request, timeout: CursorCollector.requestTimeout)
            } catch {
                if error.status == 401 || error.status == 403 { throw CursorError(message: CursorCollector.authHelp, auth: true) }
                if error.status != 0 { throw CursorError(message: "Cursor's dashboard returned status \(error.status).") }
                // A reply cut short came from a server that answered, so it is
                // no reason to ask the panel for a sooner retry.
                if error.cutShort { throw CursorError(message: "Cursor's dashboard cut its reply short.") }
                // No route, no DNS, refused, reset or timed out: nothing answered.
                if error.transport { throw CursorError(message: "Couldn't reach Cursor's dashboard. Retrying shortly.", transport: true) }
                throw CursorError(message: "Cursor's dashboard returned malformed JSON.")
            }
            guard let dict = parsed as? JSONObject else { throw CursorError(message: "Cursor's dashboard returned malformed JSON.") }
            return dict
        }

        func period() async throws(CursorError) -> JSONObject { try await call("GetCurrentPeriodUsage", [:]) }

        // nil when the plan couldn't be asked, so the last known one stands.
        func planInfo() async -> JSONObject? {
            guard let answer = try? await call("GetPlanInfo", [:]) else { return nil }
            return answer["planInfo"] as? JSONObject ?? [:]
        }

        func aggregations(_ start: Int64, _ end: Int64) async throws(CursorError) -> [Any] {
            let rows = try await call("GetAggregatedUsageEvents", ["startDate": String(start), "endDate": String(end)])["aggregations"]
            return rows as? [Any] ?? []
        }
    }

    // MARK: - tokens

    typealias DayUsage = [String: [String: Int]]

    /// The last `count` local days, oldest first, as (date, startMs, endMs).
    static func dayWindows(_ today: Date, _ count: Int) -> [(String, Int64, Int64)] {
        let cal = Calendar.current
        let midnight = cal.startOfDay(for: today)
        return (0..<count).reversed().map { offset in
            // Each midnight converts on its own: a day that springs forward or
            // falls back is 23 or 25 hours long, never a fixed 24.
            let start = cal.date(byAdding: .day, value: -offset, to: midnight)!
            let end = cal.date(byAdding: .day, value: 1, to: start)!
            return (Day.string(start), Int64((start.timeIntervalSince1970 * 1000).rounded(.down)), Int64((end.timeIntervalSince1970 * 1000).rounded(.down)))
        }
    }

    /// One day's aggregations under the token names every collector prints.
    static func summarizeDay(_ rows: [Any]) -> DayUsage {
        var usage: DayUsage = [:]
        for item in rows {
            guard let row = item as? JSONObject else { continue }
            let intent = str(row["modelIntent"])
            let model = intent.isEmpty ? "cursor" : intent
            var bucket = usage[model] ?? emptyBucket()
            // Connect's JSON writes 64-bit counts as strings, so number()
            // rather than the strict tokenCount().
            bucket["inputTokens"]! += number(row["inputTokens"])
            bucket["outputTokens"]! += number(row["outputTokens"])
            bucket["cacheReadInputTokens"]! += number(row["cacheReadTokens"])
            bucket["cacheCreationInputTokens"]! += number(row["cacheWriteTokens"])
            usage[model] = bucket
        }
        return usage
    }

    static func summarizeUsage(_ days: [(String, DayUsage)]) -> JSONObject {
        var recent: [JSONObject] = []
        var activeDates: [String] = []
        var modelUsage: DayUsage = [:]
        var todayByModel: [String: Int] = [:]
        for (index, (day, usage)) in days.enumerated() {
            var tokens = 0
            for (model, bucket) in usage {
                var carried = modelUsage[model] ?? emptyBucket()
                for (name, value) in bucket { carried[name, default: 0] += value }
                modelUsage[model] = carried
                tokens += bucket.values.reduce(0, +)
            }
            recent.append(["date": day, "messageCount": tokens])
            if tokens > 0 { activeDates.append(day) }
            if index == days.count - 1 {
                todayByModel = usage.mapValues { $0.values.reduce(0, +) }.filter { $0.value > 0 }
            }
        }
        return [
            "hasLocalStats": !modelUsage.isEmpty,
            "todayTotalTokens": todayByModel.values.reduce(0, +),
            "todayTokensByModel": todayByModel,
            "recentDays": recent,
            "activeDays": activeDates.count,
            "activeDates": activeDates,
            "modelUsage": modelUsage,
        ]
    }

    static func dayUsage(_ value: Any?) -> DayUsage {
        var usage: DayUsage = [:]
        for (model, bucket) in obj(value) {
            guard let b = bucket as? JSONObject else { continue }
            usage[model] = b.mapValues { number($0) }
        }
        return usage
    }

    // The token scan is cached per account rather than per data path: Cursor's
    // numbers live on its dashboard, and the account is who they belong to.
    static func statsCache(_ key: String) -> URL {
        Paths.cacheRoot.appendingPathComponent("\(agentID)-scan-\(sha1Hex(key)).json")
    }

    /// The last scan of this account, for runs that fetch no fresh tokens.
    ///
    /// Another account's scan never stands in for this one's. A scan from an
    /// earlier day is moved onto this week's dates, and its today figures are
    /// cleared, since nothing in it happened today.
    static func carriedStats(_ key: String, _ today: Date) -> JSONObject {
        var stats: JSONObject = ["hasLocalStats": false]
        stats.merge(emptyStats()) { _, new in new }
        let cached = readJSON(statsCache(key))
        guard let previous = cached["stats"] as? JSONObject else { return stats }
        for name in Array(stats.keys) where previous[name] != nil { stats[name] = previous[name] }
        if str(cached["scanDate"]) != Day.string(today) || !(cached["scanDate"] is String) {
            let week = dayWindows(today, recentDays).map(\.0)
            var keptDays: [String: DayUsage] = [:]
            for item in arr(previous["days"]) {
                guard let pair = item as? [Any], pair.count == 2, pair[1] is JSONObject else { continue }
                keptDays[str(pair[0])] = dayUsage(pair[1])
            }
            if !keptDays.isEmpty {
                // Summed again over the new week, so the day that fell out
                // leaves the model totals and active days along with the chart.
                let has = stats["hasLocalStats"]
                stats.merge(summarizeUsage(week.map { ($0, keptDays[$0] ?? [:]) })) { _, new in new }
                stats["hasLocalStats"] = has
            } else {
                var counts: [String: Any] = [:]
                for row in arr(stats["recentDays"]) {
                    guard let r = row as? JSONObject else { continue }
                    counts[str(r["date"])] = r["messageCount"] ?? 0
                }
                stats["recentDays"] = week.map { ["date": $0, "messageCount": counts[$0] ?? 0] as JSONObject }
                let active = arr(stats["activeDates"]).compactMap { $0 as? String }.filter(week.contains)
                stats["activeDates"] = active
                stats["activeDays"] = active.count
            }
            stats["todayTotalTokens"] = 0
            stats["todayTokensByModel"] = [String: Int]()
        }
        return stats
    }

    // This week's tokens: a scan of this account recent enough to reuse, else
    // a fresh one, else the last one when the fetch fails.
    static func weekStats(_ client: Client, _ today: Date, _ key: String, _ maxAge: Double) async -> JSONObject {
        // cachedScan's scan is synchronous and the dashboard is not: the first
        // call answers from the cache or says it missed, the second keeps a
        // fresh scan.
        var missed = false
        let (cachedStats, _) = cachedScan(agentID, sources: [key], maxAge: maxAge) { missed = true; return ([:], false) }
        var stats = cachedStats
        if missed {
            let windows = dayWindows(today, recentDays)
            let fetched: [Int: DayUsage]
            do {
                fetched = try await withThrowingTaskGroup(of: (Int, DayUsage).self) { group in
                    for (index, window) in windows.enumerated() {
                        group.addTask {
                            do { return (index, summarizeDay(try await client.aggregations(window.1, window.2))) }
                            catch { throw error }
                        }
                    }
                    var out: [Int: DayUsage] = [:]
                    for try await (index, usage) in group { out[index] = usage }
                    return out
                }
            } catch {
                return carriedStats(key, today)
            }
            let days = windows.enumerated().map { ($0.element.0, fetched[$0.offset] ?? [:]) }
            var fresh = emptyStats()
            fresh.merge(summarizeUsage(days)) { _, new in new }
            // Each day's usage is kept too, so a scan carried past midnight can
            // be summed again over the new week.
            fresh["days"] = days.map { [$0.0, $0.1] as [Any] }
            stats = cachedScan(agentID, sources: [key], maxAge: maxAge) { (fresh, true) }.stats
        }
        stats.removeValue(forKey: "days")
        return stats
    }

    // MARK: - limits

    // One section of the period reply. Connect's JSON leaves an empty message
    // out (or sends null), so a missing section is a plan with nothing in it;
    // one of another type is a reply this doesn't read, which must not pass
    // for no meters and replace the known limits.
    static func usageSection(_ period: JSONObject, _ key: String) throws(CursorError) -> JSONObject {
        let section = period[key]
        if section == nil || section is NSNull { return [:] }
        guard let dict = section as? JSONObject else {
            throw CursorError(message: "Cursor's dashboard sent usage in a form this doesn't read.")
        }
        return dict
    }

    // PlanInfo.included_usage_period says whether the included allowance runs
    // on the billing cycle or resets each week, at included_usage_resets_at.
    // The enum may arrive as its number or its name, prefixed or not.
    static func weeklyIncluded(_ plan: JSONObject?) -> Bool {
        let value = plan?["includedUsagePeriod"]
        if isJSONBool(value) { return false }
        if let n = jsonNumber(value) { return n == 2 }
        if let s = value as? String {
            return ["WEEKLY", "INCLUDED_USAGE_PERIOD_WEEKLY"].contains(s.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        }
        return false
    }

    // The weekly reset as an epoch in milliseconds, like billingCycleEnd; one
    // small enough to be seconds is read as seconds rather than as 1970.
    static func weeklyReset(_ value: Any?) -> String {
        let stamp = number(value)
        return iso(stamp > 0 && stamp < 100_000_000_000 ? stamp * 1000 : stamp)
    }

    /// Cursor's own percentages, never a percentage derived from spend.
    ///
    /// The dollar figures do not divide into the allowance: bonus usage the
    /// providers hand out is spend without an allowance behind it, so
    /// totalSpend/limit reads well past 100% while Cursor's own meters do not.
    ///
    /// Every meter runs on the billing cycle, unless the plan says its included
    /// allowance is weekly. The included total is the Monthly (or Weekly) row;
    /// the model meters and the on-demand budget are titled after it, so the
    /// panel attaches them to that row rather than showing four rows that each
    /// read "Monthly". The on-demand budget always runs on the billing cycle.
    static func summarizeLimits(_ period: JSONObject, _ planInfo: JSONObject? = nil) throws(CursorError) -> [JSONObject] {
        let plan = try usageSection(period, "planUsage")
        let spend = try usageSection(period, "spendLimitUsage")
        let resetsAt = iso(period["billingCycleEnd"])
        var window = "Monthly", includedResetsAt = resetsAt
        if weeklyIncluded(planInfo) {
            window = "Weekly"
            includedResetsAt = weeklyReset(planInfo?["includedUsageResetsAt"])
        }
        var limits: [JSONObject] = []
        for (label, title, key) in [("Included total", window, "totalPercentUsed"),
                                    ("Auto models", "Auto models \(window)", "autoPercentUsed"),
                                    ("Named models", "Named models \(window)", "apiPercentUsed")] where plan.keys.contains(key) {
            limits.append(["label": label, "title": title, "percent": fraction(plan[key]), "resetsAt": includedResetsAt])
        }
        let limitCents = number(spend["individualLimit"])
        if limitCents > 0 {
            let usedCents = number(spend["individualUsed"])
            var entry = onDemandNames(Double(usedCents), Double(limitCents))
            entry["percent"] = min(1.0, Double(usedCents) / Double(limitCents))
            entry["resetsAt"] = resetsAt
            entry["onDemandLimitCents"] = limitCents
            limits.append(entry)
        }
        return limits
    }

    // The on-demand meter names its dollars, so a kept one that resets to
    // zero is renamed with the spend it now stands at.
    static func onDemandNames(_ usedCents: Double, _ limitCents: Double) -> JSONObject {
        let label = "On-demand $\(String(format: "%.2f", usedCents / 100)) / $\(String(format: "%.2f", limitCents / 100))"
        return ["label": label, "title": "\(label) Monthly"]
    }

    // The kept limits as they read now: one whose billing cycle has ended is
    // back at zero, with the next cycle's reset unknown until a check
    // succeeds, and an on-demand meter among them is renamed for its spend of
    // zero.
    static func keptLimits(_ cache: LimitsCache) -> [JSONObject] {
        let raw = arr(cache.data["limits"]).compactMap { $0 as? JSONObject }
        var kept: [JSONObject] = []
        for (entry, opened) in zip(raw, cache.limits) {
            let cents = number(entry["onDemandLimitCents"])
            var item = opened
            if cents > 0 && pyTruthy(entry["resetsAt"]) && !pyTruthy(opened["resetsAt"]) {
                item.merge(onDemandNames(0, Double(cents))) { _, new in new }
            }
            kept.append(item)
        }
        return kept
    }

    // MARK: - assembly

    static func scan(apiBaseURL: String, authPath: URL, limitsOnly: Bool, stateDB: URL? = nil, force: Bool = false) async -> JSONObject {
        let token = CursorAuth.token(authPath: authPath, stateDB: stateDB)
        if token.isEmpty {
            if cursorInUse(authPath) {
                return record(["ready": true, "usageStatusText": Status.waitingForAuth, "authHelpText": authHelp])
            }
            return record()
        }

        let client = Client(token: token, baseURL: apiBaseURL)
        let accountName = CursorAuth.accountName(token, stateDB: stateDB)
        let key = JWT.accountKey(token)
        let cache = LimitsCache(agentID, key)
        let kept = keptLimits(cache)
        let fetchedAt = cache.fetchedAt
        let keptTier = str(cache.data["tierLabel"])
        let today = Date()
        // --limits-only runs while a meter is near its limit, which can last
        // hours, so the tokens it carries are only so old before they are
        // fetched again.
        let scanAge = CollectOptions(force: force, limitsOnly: limitsOnly).scanMaxAge

        // A failed check keeps the last good limits, marked stale so the panel
        // gives their age on hover, and the week of tokens already on disk.
        func failed(_ status: String, _ detail: String, retry: Bool = false) -> JSONObject {
            var r = record([
                "ready": true,
                "tierLabel": keptTier,
                "usageStatusText": status,
                "authHelpText": detail + (kept.isEmpty ? "" : " Showing the last known limits."),
                "limits": kept,
                "limitsStale": true,
                "limitsFetchedAt": kept.isEmpty ? 0 : fetchedAt,
            ])
            if !accountName.isEmpty { r["accountName"] = accountName }
            if retry { r["retryAdvised"] = true }
            r.merge(carriedStats(key, today)) { _, new in new }
            return r
        }

        // CURSOR_API_ENDPOINT moves the endpoint, never the sign-in onto a
        // connection anyone on the way can read.
        if !HTTP.trustedEndpoint(apiBaseURL) {
            return failed(kept.isEmpty ? Status.limitsUnavailable("Cursor") : "", "CURSOR_API_ENDPOINT must use HTTPS (plain HTTP only for loopback).")
        }

        if JWT.lapsed(token) {
            return failed(Status.limitsPaused,
                          "Cursor's access token has lapsed. Open the Grok Build editor, or run `cursor-agent`, to renew it; signing in again is not needed.")
        }

        // A panel opened and shut repeatedly must not turn into a request per
        // flick, so an answer this recent is the answer, even one with no
        // meters.
        if cache.fresh(force, allowEmpty: true) {
            var r = record(["ready": true, "tierLabel": keptTier, "limits": kept, "limitsFetchedAt": fetchedAt])
            if !accountName.isEmpty { r["accountName"] = accountName }
            r.merge(await weekStats(client, today, key, scanAge)) { _, new in new }
            return r
        }

        let plan: JSONObject?
        let limits: [JSONObject]
        do {
            let period = try await client.period()
            plan = await client.planInfo()
            // Only the plan says the included allowance is weekly, and the
            // week's reset with it, so one last known weekly keeps its limits,
            // stale, rather than reading them as Monthly on the billing cycle.
            if plan == nil && GrokCollector.isTrue(cache.data["weekly"]) {
                throw CursorError(message: "Cursor's plan couldn't be checked.")
            }
            limits = try summarizeLimits(period, plan)
        } catch let error as CursorError {
            if error.auth { return failed(Status.signInExpired, "Cursor refused the saved sign-in. " + authHelp) }
            return failed(kept.isEmpty ? Status.limitsUnavailable("Cursor") : "", error.message, retry: error.transport)
        } catch {
            warn("\(type(of: error))", collector: "cursor")
            return failed(kept.isEmpty ? Status.limitsUnavailable("Cursor") : "", "Cursor's usage check failed.")
        }

        let tier = plan == nil ? keptTier : str(plan!["planName"])
        let weekly = plan == nil ? GrokCollector.isTrue(cache.data["weekly"]) : weeklyIncluded(plan)
        // The cache only backs later runs; failing to keep it never costs this
        // run's live answer.
        var r = record(["ready": true, "tierLabel": tier, "limits": limits,
                        "limitsFetchedAt": cache.save(limits, extra: ["tierLabel": tier, "weekly": weekly])])
        if !accountName.isEmpty { r["accountName"] = accountName }
        r.merge(await weekStats(client, today, key, scanAge)) { _, new in new }
        return r
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let base = Env.get("CURSOR_API_ENDPOINT") ?? Self.apiBaseURL
        return await Self.scan(apiBaseURL: base, authPath: CursorAuth.authPath, limitsOnly: options.limitsOnly, force: options.force)
    }
}
