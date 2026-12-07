import Foundation
import AgentBarCore

/// OpenRouter.
///
/// Tier 1 (any API key): key usage comes from GET /api/v1/key, and the
/// balance from GET /api/v1/credits, asked with the management key when there
/// is one (OpenRouter documents it as management-key only, and an inference
/// key it refuses isn't asked again for a day); token stats come from the
/// local opencode database and pi/omp (and Kimchi) sessions whose assistant
/// messages ran on the openrouter provider, read-only, and Claude Code /
/// MiniMax Code / Codex sent to OpenRouter. Each key keeps its own last good
/// meter and balance, shown stale when a check fails. The key is
/// OPENROUTER_API_KEY, opencode's or pi/omp's saved OpenRouter login, or the
/// config file's. Without any, the local stats still show and the record
/// waits for auth.
///
/// Tier 2 (management key): when OPENROUTER_MANAGEMENT_KEY (or managementKey
/// in the config file) is set, the last-30-days token history comes from GET
/// /api/v1/activity instead of the local stores: account-global numbers that
/// cover every machine and client, grouped by day and model. A key that
/// can't do this fails visibly as 403 and the collector falls back to tier 1.
public struct OpenRouterCollector: Collector {
    public let id = "openrouter"
    public let name = "OpenRouter"
    public init() {}

    static let provider = "openrouter"
    static let authHelp = "Set OPENROUTER_API_KEY, or sign in to OpenRouter in opencode, pi or omp. For the 30-day history, add a management key as OPENROUTER_MANAGEMENT_KEY (openrouter.ai/settings/management-keys)."
    static let managementAuthHelp = "Replace OPENROUTER_MANAGEMENT_KEY (or managementKey in ~/.config/agentbar/agents/openrouter.json) with a working one from openrouter.ai/settings/management-keys."
    static let apiBase = "https://openrouter.ai/api/v1"

    /// How long an inference key /credits refused goes unasked: OpenRouter
    /// documents the endpoint as management-key only, so it answers the same
    /// until the key's permissions change.
    static let creditsRefusalSeconds: Double = 24 * 3600

    static let keyLimitPeriods = ["daily": "Daily", "weekly": "Weekly", "monthly": "Monthly"]

    static func modelName(_ raw: String) -> String {
        var value = raw.isEmpty ? "openrouter" : raw
        while value.hasSuffix("/") { value.removeLast() }
        let last = value.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        return last.isEmpty ? "openrouter" : last
    }

    // MARK: - Auth

    static func readConfig() -> JSONObject { readJSON(Paths.agentConfigDir.appendingPathComponent("openrouter.json")) }

    static func opencodeKey(_ url: URL) -> String {
        guard let entry = readJSON(url)["openrouter"] as? JSONObject else { return "" }
        return str(entry["key"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// PI_CODING_AGENT_DIR moves pi's agent dir, as pi itself reads it.
    static var piAgentDir: URL {
        Env.get("PI_CODING_AGENT_DIR").map(Paths.expand) ?? Paths.home.appendingPathComponent(".pi/agent")
    }

    /// pi/omp keep a key they were given with /login in auth.json. Only a
    /// literal key is taken: a `$VAR` or `!command` entry is resolved by pi alone.
    static func piKey(_ url: URL) -> String {
        let key = opencodeKey(url)
        return key.hasPrefix("!") || key.hasPrefix("$") ? "" : key
    }

    /// Explicit key or an opencode, pi or omp login wins; the config file is
    /// the last resort for headless runs without any.
    static func apiKey(_ config: JSONObject) -> String {
        for candidate in [
            { Env.get("OPENROUTER_API_KEY") ?? "" },
            { OpenCode.credentialKey("openrouter") ?? "" },
            { opencodeKey(OpenCode.authFile) },
            { piKey(piAgentDir.appendingPathComponent("auth.json")) },
            { piKey(Paths.home.appendingPathComponent(".omp/agent/auth.json")) },
            { str(config["apiKey"]).trimmingCharacters(in: .whitespacesAndNewlines) },
        ] as [() -> String] {
            let key = candidate()
            if !key.isEmpty { return key }
        }
        return ""
    }

    /// A management key unlocks /activity (30-day account history). A normal
    /// inference key answers /key + /credits only and fails /activity with
    /// 403 -- never send it there speculatively, just skip tier 2.
    static func managementKey(_ config: JSONObject) -> String {
        Env.get("OPENROUTER_MANAGEMENT_KEY") ?? str(config["managementKey"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - API

    /// What a request brought back instead of an answer. `transport`: no
    /// server answered at all (the one failure worth a sooner retry).
    /// `authCode`: the key was refused (401/403). 403 from /activity with an
    /// inference key is the expected tier-1 signal, not a broken setup --
    /// callers decide what a refusal means. Each error has its own identity,
    /// so "the refused one is the management key's" can be told apart.
    struct ORError: Error, Equatable {
        enum Kind: Equatable { case other, transport, auth(Int) }
        let id = UUID()
        var kind: Kind
        var message: String
        init(_ message: String, _ kind: Kind = .other) { self.message = message; self.kind = kind }
        static func auth(_ code: Int) -> ORError { ORError("OpenRouter refused the key (status \(code))", .auth(code)) }
        var isAuth: Bool { if case .auth = kind { return true }; return false }
        var authCode: Int { if case .auth(let code) = kind { return code }; return 0 }
        var isTransport: Bool { kind == .transport }
        static func == (a: ORError, b: ORError) -> Bool { a.id == b.id }
    }

    static func apiGet(_ path: String, _ key: String) async -> Result<JSONObject, ORError> {
        let request = HTTP.request(apiBase + path, headers: ["Authorization": "Bearer " + key, "Accept": "application/json"])
        do {
            let payload = try await HTTP.json(request, timeout: 15)
            return .success(payload as? JSONObject ?? [:])
        } catch {
            if error.status == 401 || error.status == 403 { return .failure(.auth(error.status)) }
            if error.status != 0 { return .failure(ORError("OpenRouter's API returned status \(error.status).")) }
            if error.transport {
                // A server that stalls on its headers or body times out the
                // read itself; that is a network failure like any other.
                return .failure(ORError("Couldn't reach the OpenRouter API. Retrying shortly.", .transport))
            }
            return .failure(ORError("OpenRouter returned an invalid response."))
        }
    }

    // MARK: - Tier 2: /activity

    /// /activity names its day as a date, sometimes with a time after it.
    /// Anything that isn't one files under no day rather than a made-up one.
    static func activityDay(_ value: Any?) -> String {
        let text = String(str(value).trimmingCharacters(in: .whitespacesAndNewlines).prefix(10))
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, (1...2).contains(parts[1].count), (1...2).contains(parts[2].count),
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return "" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let comps = DateComponents(year: y, month: m, day: d)
        guard comps.isValidDate(in: cal) else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// OpenRouter's money field: a number or numeric text, nil when it's
    /// neither (or not finite). A missing value reads as 0, as `float(None or 0)`.
    static func orDollars(_ value: Any?) -> Double? {
        if isJSONBool(value) { return nil }
        if value == nil || value is NSNull { return 0 }
        if let n = jsonNumber(value) { return n.isFinite ? n : nil }
        if let s = value as? String {
            if s.isEmpty { return 0 }
            guard let n = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), n.isFinite else { return nil }
            return n
        }
        return nil
    }

    /// Fold /activity rows into the panel's stats.
    ///
    /// One row per (date, endpoint): prompt tokens count as input, and
    /// completion tokens, reasoning among them, as output (thinking is
    /// generated, so it is output, as the collector contract has it). The
    /// billing API reports tokens, never prompt or session counts, so
    /// hasPromptStats stays false and the panel keeps those numbers out of
    /// today's tooltip.
    static func summarizeActivity(_ items: [Any], today: Date = Date()) -> JSONObject {
        let todayDate = Day.string(today)
        let recentDates = Day.window(ending: today, count: 7)
        var recent = Dictionary(uniqueKeysWithValues: recentDates.map { ($0, 0) })
        let spendDates = Day.window(ending: today, count: SPEND_DAYS)
        var spendCosts = Dictionary(uniqueKeysWithValues: spendDates.map { ($0, 0.0) })
        var todayByModel: [String: Int] = [:]
        var modelUsage: [String: [String: Int]] = [:]
        var activeDates = Set<String>()

        for case let raw as JSONObject in items {
            let day = activityDay(raw["date"])
            if spendCosts[day] != nil { spendCosts[day]! += max(0, orDollars(raw["usage"]) ?? 0) }
            var slug = str(raw["model_permaslug"])
            if slug.isEmpty { slug = str(raw["model"]) }
            let model = modelName(slug)
            let prompt = number(raw["prompt_tokens"])
            // Reasoning is part of the completion count, as in OpenRouter's
            // usage (its own AI SDK provider reads text = completion -
            // reasoning), so it is never added again; a row naming reasoning
            // alone still counts it.
            let output = max(number(raw["completion_tokens"]), number(raw["reasoning_tokens"]))
            let total = prompt + output
            if total <= 0 { continue }
            var bucket = modelUsage[model] ?? emptyBucket()
            bucket["inputTokens"]! += prompt
            bucket["outputTokens"]! += output
            modelUsage[model] = bucket
            if !day.isEmpty { activeDates.insert(day) }
            if recent[day] != nil { recent[day]! += total }
            if day == todayDate { todayByModel[model, default: 0] += total }
        }

        var summary: JSONObject = [
            "todayTokensByModel": todayByModel,
            "todayTotalTokens": todayByModel.values.reduce(0, +),
            "recentDays": recentDates.map { ["date": $0, "messageCount": recent[$0]!] as JSONObject },
            "activeDays": activeDates.count,
            "activeDates": activeDates.sorted(),
            "modelUsage": modelUsage,
        ]
        // The account's own rated spend for each of the last 30 days.
        let days = spendDates.map { (spendCosts[$0]! * 10000).rounded() / 10000 }
        if days.contains(where: { $0 != 0 }) {
            summary["spend"] = ["amount": (days.reduce(0, +) * 10000).rounded() / 10000, "cap": 0.0, "currency": "USD",
                                "days": days, "estimated": false] as JSONObject
        }
        return summary
    }

    /// Tier 2: 30-day account history via management key, or nil.
    ///
    /// Returns (stats, transportFailed). Stats are nil when there is no
    /// management key or the key is refused -- the caller then falls back to
    /// the local scan. The answer is a stats source like the local scan, so
    /// it is reused on the same schedule; when /activity can't be reached,
    /// today's last answer stands in for it.
    static func activityStats(_ key: String, maxAge: Double) async -> (JSONObject?, Bool) {
        guard !key.isEmpty else { return (nil, false) }
        let scanDate = Day.today
        let cache = LimitsCache("openrouter", key, kind: "activity").url
        let cached = readJSON(cache)
        let kept = str(cached["scanDate"]) == scanDate ? cached["stats"] as? JSONObject : nil
        if let kept, ageBelow(Double(stamp(cached["fetchedAtMs"])) / 1000, maxAge) { return (kept, false) }

        let payload: JSONObject
        switch await apiGet("/activity", key) {
        case .success(let p): payload = p
        case .failure(let error):
            if error.isAuth { return (nil, false) }
            warn("activity lookup failed (\(error.message))", collector: "openrouter")
            return (kept, error.isTransport)
        }
        guard let items = payload["data"] as? [Any] else { return (kept, false) }
        var stats = emptyStats()
        stats.merge(summarizeActivity(items)) { _, new in new }
        do {
            try writeJSON(cache, ["schemaVersion": 1, "scanDate": scanDate, "fetchedAtMs": nowMs(), "stats": stats] as JSONObject)
        } catch {
            warn("could not write activity cache (\(error))", collector: "openrouter")
        }
        return (stats, false)
    }

    // MARK: - Local stats

    /// pi, omp, and opencode name the provider alike. Exact match: a custom
    /// gateway named like OpenRouter is not this account.
    static let billedHere: Accept = { provider, _, _ in provider == "openrouter" }

    /// Kimchi's harness keeps pi-format sessions of its own, and one run with
    /// `--provider openrouter` is OpenRouter's. KIMCHI_CODING_AGENT_DIR moves
    /// it, as the CLI itself reads it.
    static var kimchiSessionsRoot: URL {
        (Env.get("KIMCHI_CODING_AGENT_DIR").map(Paths.expand) ?? Paths.home.appendingPathComponent(".config/kimchi/harness"))
            .appendingPathComponent("sessions")
    }

    static var piRoots: [URL] { Pi.sessionRoots() + [kimchiSessionsRoot] }

    static func scanLocal(_ stats: Stats, reuse: Bool) -> Bool {
        // Every source always runs, so one failing still leaves the others' numbers.
        // The closing quote makes the database's prefilter match the whole id.
        let (dbRows, dbComplete) = OpenCode.scan(providers: [provider + "\""], accept: billedHere)
        for row in dbRows { stats.addRow(row, model: modelName(row.model)) }
        let (piRows, piComplete) = Pi.scan(pattern: #""provider"\s*:\s*"openrouter""#, roots: piRoots, accept: billedHere)
        for row in piRows { stats.addRow(row, model: modelName(row.model)) }
        // DeepSeek Harness's pi-ai openrouter route (upstream scan_dsh) has
        // no Swift reader yet; see docs in the port report.
        // Claude Code pointed at OpenRouter's Anthropic-compatible API, and
        // MiniMax Code's custom providers (its OpenRouter preset among them).
        let (routedRows, routedComplete) = Routed.scan(owner: "openrouter", reuse: reuse)
        for row in routedRows { stats.addRow(row, model: modelName(row.model)) }
        return dbComplete && piComplete && routedComplete
    }

    static var scanSources: [String] { [OpenCode.db.path] + piRoots.map(\.path) + Routed.sources }

    /// Local stats, and whether they cover every source. Concurrent runs wait
    /// for one scan instead of each reading the whole database.
    static func cachedLocalStats(_ maxAge: Double) -> (JSONObject, Bool) {
        let result = cachedScan("openrouter", sources: scanSources, maxAge: maxAge, match: Routed.match) {
            let stats = Stats()
            // A forced scan reads every Codex rollout again too.
            let complete = scanLocal(stats, reuse: maxAge > 0)
            return (stats.snapshotWithSpend(), complete)
        }
        return (result.stats, result.complete)
    }

    // MARK: - Billing

    /// OpenRouter answers `limit: null` for a key without a credit limit,
    /// which has no meter. An answer missing the limit, or one naming a limit
    /// without a readable remainder, says nothing about the allowance, so it
    /// is a failed check that keeps the last good meter rather than an empty
    /// one that would replace it. limit_reset names how often the limit
    /// starts over (daily, weekly, monthly), not when, so it labels the meter
    /// rather than giving it a reset time.
    static func keyLimitMeter(_ info: JSONObject) throws(ORError) -> [JSONObject] {
        guard info.keys.contains("limit") else { throw ORError("OpenRouter answered /key without a credit limit.") }
        let limit = info["limit"]
        if limit == nil || limit is NSNull { return [] }
        let remaining = info["limit_remaining"]
        let unreadable = ORError("OpenRouter answered /key with an unreadable credit limit.")
        guard !isJSONBool(limit), !isJSONBool(remaining), let lim = pyFloat(limit), let rawRem = pyFloat(remaining) else { throw unreadable }
        let rem = max(0, rawRem)
        guard lim.isFinite, rem.isFinite else { throw unreadable }
        if lim <= 0 { return [] }
        let period = keyLimitPeriods[str(info["limit_reset"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
        let label = period.map { "\($0) key limit" } ?? "Key limit"
        return [["label": label, "title": label, "percent": min(1.0, (lim - min(rem, lim)) / lim), "resetsAt": ""]]
    }

    /// Python's float(): a number, or text that reads as one (inf and nan
    /// included, which the caller then refuses).
    static func pyFloat(_ value: Any?) -> Double? {
        if let n = jsonNumber(value) { return n }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    /// Balance: total purchased minus total used, or nil for an account that
    /// never bought credits. An answer missing either total says nothing
    /// about the balance, so it is a failed check that keeps the last good
    /// one, not an empty balance that would replace it.
    static func creditsBalance(_ credits: JSONObject) throws(ORError) -> JSONObject? {
        let present = { (k: String) in credits[k] != nil && !(credits[k] is NSNull) }
        guard present("total_credits"), present("total_usage"),
              let totalCredits = orDollars(credits["total_credits"]), let totalUsage = orDollars(credits["total_usage"]) else {
            throw ORError("OpenRouter answered /credits without a balance.")
        }
        if totalCredits <= 0 { return nil }
        let r6 = { (x: Double) in (x * 1e6).rounded() / 1e6 }
        return ["remaining": r6(max(0, totalCredits - totalUsage)), "funded": r6(totalCredits),
                "spent": r6(max(0, totalUsage)), "currency": "USD", "estimated": false]
    }

    /// One endpoint's answer as (part, error). Each credential keeps its own
    /// last good answer, so another key never shows this one's numbers: the
    /// key's meter as openrouter-limits-<key>, the balance beside it as
    /// openrouter-credits-<key>.
    ///
    /// Opening and shutting the panel must not turn into three API calls per
    /// flick, so a probe this recent is reused; force, a person pressing
    /// refresh, skips it. A fresh answer replaces the cached one, and a
    /// failed one falls back on it. part is nil when nothing was ever
    /// fetched. A key with no credit limit has an empty meter, and its answer
    /// is reused all the same.
    static func probe(_ endpoint: String, _ key: String, kind: String, force: Bool,
                      parse: (JSONObject) throws(ORError) -> JSONObject) async -> (JSONObject?, ORError?) {
        let cache = LimitsCache("openrouter", key, kind: kind)
        var kept: JSONObject? = nil
        if cache.fetchedAt > 0 {
            var k = cache.data
            k["fetchedAtMs"] = cache.fetchedAt
            kept = k
        }
        if let kept, cache.fresh(force, allowEmpty: true) { return (kept, nil) }
        var part: JSONObject
        switch await apiGet(endpoint, key) {
        case .failure(let error): return (kept, error)
        case .success(let payload):
            do { part = try parse(payload["data"] as? JSONObject ?? [:]) } catch { return (kept, error) }
        }
        // Refreshes can overlap (the panel's own and a sooner retry), so an
        // answer only replaces one fetched before it.
        let limits = part.removeValue(forKey: "limits") as? [JSONObject] ?? []
        cache.save(limits, onlyIfNewer: true, extra: part)
        return (cache.data, nil)
    }

    struct Billing {
        var limits: [JSONObject] = []
        var limitsStale = false
        var limitsFetchedAt: Int64 = 0
        var usageStatusText = ""
        var authHelpText = ""
        var balance: JSONObject? = nil
        var retryAdvised = false
    }

    /// The key-limit meter and the balance, each kept past a failed check.
    ///
    /// The meter describes an inference key's own credit limit, so with only
    /// a management key there is none to show; the balance is the account's,
    /// and an inference key reads it only where OpenRouter still lets it.
    static func collectBilling(key: String, manager: String, force: Bool) async -> Billing {
        var result = Billing()
        var parts: [String: JSONObject?] = [:]
        var errors: [(String, ORError)] = []
        let meterParse: (JSONObject) throws(ORError) -> JSONObject = { data throws(ORError) in ["limits": try keyLimitMeter(data)] }
        let creditsParse: (JSONObject) throws(ORError) -> JSONObject = { data throws(ORError) in
            ["balance": try creditsBalance(data) ?? NSNull()]
        }
        if !key.isEmpty {
            let (part, error) = await probe("/key", key, kind: "limits", force: force, parse: meterParse)
            parts["key"] = .some(part)
            if let error { errors.append(("key", error)) }
        }
        // OpenRouter documents /credits as management-key only, answering
        // another key 403 "Only management keys can perform this operation".
        // So the management key asks when there is one, and an inference key
        // alone asks until it is refused that way, which is no balance for
        // this key, not a refused key: /key says whether the key itself still
        // works. The refusal is kept, so the next refreshes don't ask again. A
        // management key that is refused itself (revoked, or no management key
        // at all) leaves the inference key to ask; when that key has no
        // balance either, the management key's refusal stands, with its last
        // good balance kept.
        var error: ORError? = nil
        var managerError: ORError? = nil
        if !manager.isEmpty {
            let (part, e) = await probe("/credits", manager, kind: "credits", force: force, parse: creditsParse)
            parts["credits"] = .some(part)
            error = e
            managerError = e
        }
        if !key.isEmpty && (manager.isEmpty || error?.isAuth == true) {
            let managed: (JSONObject?, ORError?) = ((parts["credits"] ?? nil), error)
            let refusal = LimitsCache("openrouter", key, kind: "credits")
            let refusedMark = refusal.data["refused"]
            if isJSONBool(refusedMark) && (refusedMark as? Bool) == true && refusal.youngerThan(creditsRefusalSeconds) {
                (parts["credits"], error) = (.some(managed.0), managed.1)
            } else {
                let (part, e) = await probe("/credits", key, kind: "credits", force: force, parse: creditsParse)
                (parts["credits"], error) = (.some(part), e)
                if let e, e.authCode == 403 {
                    refusal.save([], extra: ["refused": true])
                    (parts["credits"], error) = (.some(managed.0), managed.1)
                }
            }
        }
        if let error { errors.append(("credits", error)) }

        let meter = parts["key"] ?? nil
        if let meter {
            // A kept window whose reset has passed is an untouched allowance,
            // not an unknown one. The key meter only ever names a period, so
            // this guards a cache written by a meter that carries a reset time.
            result.limits = openLimits(meter["limits"])
        }
        let credits = parts["credits"] ?? nil
        if let balance = credits?["balance"] as? JSONObject { result.balance = balance }
        let kept = parts.values.compactMap { $0 }
        if !kept.isEmpty { result.limitsFetchedAt = kept.map { stamp($0["fetchedAtMs"]) }.min()! }
        // Anything that didn't come back fresh marks the record stale, kept
        // or not; the panel shows the kept numbers' age on hover.
        result.limitsStale = !errors.isEmpty
        result.retryAdvised = errors.contains { $0.1.isTransport }

        let refused = errors.map(\.1).filter(\.isAuth)
        let keyError = errors.first { $0.0 == "key" }?.1
        let creditsError = errors.first { $0.0 == "credits" }?.1
        if !refused.isEmpty, let managerError, refused == [managerError] {
            // Only the management key was refused; the inference key, if any,
            // still works, so the help names the key to replace.
            result.usageStatusText = Status.signInExpired
            result.authHelpText = "OpenRouter refused the management key. " + managementAuthHelp
        } else if !refused.isEmpty {
            result.usageStatusText = Status.signInExpired
            result.authHelpText = "OpenRouter refused the API key. " + authHelp
        } else if let keyError, meter == nil {
            result.usageStatusText = Status.limitsUnavailable("OpenRouter")
            result.authHelpText = keyError.message
        } else if let creditsError, credits == nil {
            result.usageStatusText = Status.balanceUnavailable
            result.authHelpText = creditsError.message
        } else if let first = errors.first {
            result.authHelpText = first.1.message
        }
        return result
    }

    // MARK: - Record

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let config = Self.readConfig()
        let key = Self.apiKey(config)
        let manager = Self.managementKey(config)
        let maxAge = options.scanMaxAge

        if key.isEmpty && manager.isEmpty {
            // No key anywhere: there is no balance or meter to read, but what
            // pi, omp and opencode spent through OpenRouter here is still
            // OpenRouter's usage, and no other collector counts it. With none,
            // OpenRouter isn't used here and the panel skips it.
            let (stats, complete) = Self.cachedLocalStats(maxAge)
            if number(stats["totalPrompts"]) <= 0 && obj(stats["modelUsage"]).isEmpty { return baseRecord(id, name) }
            var record = baseRecord(id, name, ["ready": true, "hasLocalStats": complete,
                                               "usageStatusText": Status.waitingForAuth, "authHelpText": Self.authHelp])
            record.merge(stats) { _, new in new }
            return record
        }

        // Tier 2 first: with a management key the 30-day account history
        // covers every machine and client. Without one (or a refused one)
        // fall back to the local scan below.
        let (managed, activityUnreachable) = await Self.activityStats(manager, maxAge: maxAge)
        var stats: JSONObject
        let complete: Bool
        let hasPromptStats: Bool
        if let managed {
            stats = managed
            complete = true
            hasPromptStats = false
            // Tier-2 numbers are account-global (billing API): every synced
            // device reports the same truth, so aggregation must merge them by
            // widest value, not sum them. Tier 1 is machine-local instead.
            stats["scope"] = "account"
        } else {
            (stats, complete) = Self.cachedLocalStats(maxAge)
            hasPromptStats = true
        }
        let hasData = number(stats["totalPrompts"]) > 0 || !obj(stats["modelUsage"]).isEmpty

        let billing = await Self.collectBilling(key: key, manager: manager, force: options.force)

        var record = baseRecord(id, name, [
            "ready": true,
            "tierLabel": "Prepaid",
            "hasLocalStats": complete,
            "hasPromptStats": hasPromptStats,
            "limits": billing.limits,
            "limitsStale": billing.limitsStale,
            "limitsFetchedAt": billing.limitsFetchedAt,
            "usageStatusText": billing.usageStatusText,
            "authHelpText": billing.authHelpText,
        ])
        // Usually the seconds after login before the network is up; the
        // panel tries once more soon instead of waiting out its interval.
        if billing.retryAdvised || activityUnreachable { record["retryAdvised"] = true }
        record.merge(stats) { _, new in new }
        let hasBalance = !(billing.balance ?? [:]).isEmpty
        if hasBalance { record["balance"] = billing.balance! }
        // A key nothing has been spent through, with no credits bought and no
        // limit set, has nothing to show: the machine doesn't use OpenRouter yet.
        if !hasData && !hasBalance && billing.limits.isEmpty && billing.usageStatusText.isEmpty && !billing.limitsStale {
            record["ready"] = false
            record["tierLabel"] = ""
        }
        return record
    }
}
