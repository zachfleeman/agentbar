import Foundation
import AgentBarCore

/// Ollama Cloud.
///
/// Local token stats from pi and omp sessions, opencode's message stores,
/// Codex's `--oss` rollouts and Claude Code's transcripts that ran on the
/// `ollama-cloud` provider (or on a cloud model through the local daemon), and
/// the account's 5-hour session and 7-day weekly limits (or the monthly
/// included credits) from Ollama's balance endpoint.
///
/// GET /api/balance (docs.ollama.com/api/balance) answers a legacy plan with
/// `included.session` / `included.weekly` ({remaining_percent 0..100,
/// resets_at}) and a current plan with `included.balance_usd`,
/// `allowance_usd` and `period.until`. /api/usage only reports token and cost
/// history, never the limits.
public struct OllamaCollector: Collector {
    public let id = "ollama"
    public let name = "Ollama Cloud"
    public init() {}

    static let provider = "ollama-cloud"
    static let balanceEndpoint = "https://ollama.com/api/balance"
    static let meEndpoint = "https://ollama.com/api/me"
    static let authHelpNoKey = "Set OLLAMA_API_KEY, or sign in to pi with an Ollama Cloud key, to show the account limits."
    static let authHelpBadKey = "Ollama Cloud rejected the API key. Update OLLAMA_API_KEY or ~/.config/agentbar/agents/ollama.json, or sign in to pi again. Local stats are still shown."

    static func readConfig() -> JSONObject { readJSON(Paths.agentConfigDir.appendingPathComponent("ollama.json")) }

    static var piAgentDir: URL {
        Env.get("PI_CODING_AGENT_DIR").map(Paths.expand) ?? Paths.home.appendingPathComponent(".pi/agent")
    }

    static func apiKey() -> String {
        if let env = Env.get("OLLAMA_API_KEY") { return env }
        let configured = str(readConfig()["apiKey"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty { return configured }
        // pi and omp store the Ollama Cloud key they signed in with; either
        // one proves the account, and the balance endpoint accepts the same
        // key. Only a literal key is taken: a `$VAR` or `!command` entry is
        // resolved by pi alone.
        for authPath in [piAgentDir.appendingPathComponent("auth.json"), Paths.home.appendingPathComponent(".omp/agent/auth.json")] {
            let entry = readJSON(authPath)[provider] as? JSONObject
            let key = str(entry?["key"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !key.hasPrefix("!") && !key.hasPrefix("$") { return key }
        }
        return ""
    }

    // MARK: - Local scan
    //
    // The `ollama-cloud` provider is the Ollama Cloud API. A cloud-tagged
    // model ("glm-4.6:cloud", "gpt-oss:120b-cloud") reached through the local
    // daemon's `ollama` provider runs on Ollama's servers too, so it counts
    // here; the local collector leaves exactly those out. Codex's `--oss`
    // rollouts name the same `ollama` provider, and count here on the same
    // models. Claude Code pointed at ollama.com, or answering with a
    // cloud-tagged model, is Ollama's too, as is a MiniMax Code custom
    // provider at ollama.com.

    static let billedByOllamaCloud: Accept = { provider, model, _ in
        provider == "ollama-cloud" || (provider == "ollama" && Routing.cloudModel(model))
    }

    /// Ollama model ids carry a version tag ("deepseek-v4-pro:0813"); merge
    /// tags so the chart groups by model, not by release.
    static func modelName(_ raw: String) -> String {
        let value = raw.isEmpty ? "ollama" : raw
        return value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? value
    }

    static func scanSessions(modelPrefix: String, reuse: Bool) -> (JSONObject, Bool) {
        let stats = Stats()
        let (piRows, piComplete) = Pi.scan(pattern: #""provider"\s*:\s*"ollama(-cloud)?""#, accept: billedByOllamaCloud)
        // The database's prefilter matches both provider ids.
        let (dbRows, dbComplete) = OpenCode.scan(providers: ["ollama"], accept: billedByOllamaCloud)
        // Codex rollouts come with them, by its route owner: the `--oss`
        // daemon's cloud-tagged models, a model_providers entry named
        // `ollama-cloud`, or one whose base_url is ollama.com.
        let (routedRows, routedComplete) = Routed.scan(owner: "ollama", reuse: reuse)
        for row in piRows + dbRows + routedRows {
            let model = modelName(row.model)
            if !modelPrefix.isEmpty && !model.lowercased().hasPrefix(modelPrefix) { continue }
            stats.addRow(row, model: model)
        }
        return (stats.snapshotWithSpend(), piComplete && dbComplete && routedComplete)
    }

    /// The digest covers every data path the scan reads. A scan only answers
    /// for the model filter it applied, and the endpoints those were sent to.
    static func cachedLocalStats(_ maxAge: Double, modelPrefix: String) -> JSONObject {
        let sources = Pi.sessionRoots().map(\.path) + [OpenCode.db.path] + Routed.sources
        var match: JSONObject = ["modelPrefix": modelPrefix]
        match.merge(Routed.match) { _, new in new }
        return cachedScan("ollama", sources: sources, maxAge: maxAge, match: match) {
            scanSessions(modelPrefix: modelPrefix, reuse: maxAge > 0)
        }.stats
    }

    // MARK: - Limits

    /// A plain finite JSON number, nil for anything else (booleans too).
    static func amount(_ value: Any?) -> Double? {
        guard let n = jsonNumber(value), n.isFinite else { return nil }
        return n
    }

    static func clampFraction(_ value: Double) -> Double { value.isFinite && value >= 0 ? min(1, value) : -1 }

    /// The reset time as Ollama gave it, "" unless it is ISO text.
    static func resetTime(_ value: Any?) -> String {
        let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !raw.isEmpty && ISOTime.parse(raw, assumeUTC: true) != nil ? raw : ""
    }

    static func balanceLimits(_ payload: Any) -> [JSONObject] {
        guard let included = obj(payload)["included"] as? JSONObject else { return [] }
        var out: [JSONObject] = []
        for (key, label) in [("session", "Session (5-hour)"), ("weekly", "Weekly (7-day)")] {
            guard let window = included[key] as? JSONObject else { continue }
            // remaining_percent runs 0..100 and says what is left, not what is used.
            let remaining = amount(window["remaining_percent"]).map { clampFraction($0 / 100) } ?? -1
            if remaining >= 0 {
                out.append(["label": label, "percent": 1.0 - remaining, "resetsAt": resetTime(window["resets_at"])])
            }
        }
        if let balance = amount(included["balance_usd"]), let allowance = amount(included["allowance_usd"]), allowance > 0 {
            out.append([
                "label": "Included credits",
                "title": "Monthly",
                "percent": max(0.0, min(1.0, (allowance - balance) / allowance)),
                "resetsAt": (included["period"] as? JSONObject).map { resetTime($0["until"]) } ?? "",
            ])
        }
        return out
    }

    /// The credits bought apart from the plan: purchased.balance_usd, what's
    /// left of them unexpired. The answer says how much remains but not how
    /// much was bought, so the balance shows the remaining figure alone. A
    /// plan that never bought any, or used them up, has none to show, and
    /// that is no alarm while the plan's included credits still serve.
    static func purchasedBalance(_ payload: Any) -> JSONObject? {
        guard let purchased = obj(payload)["purchased"] as? JSONObject,
              let remaining = amount(purchased["balance_usd"]), remaining > 0 else { return nil }
        return ["remaining": remaining, "funded": 0, "spent": 0, "currency": "USD", "estimated": false]
    }

    static func keptBalance(_ cache: LimitsCache) -> JSONObject? { cache.data["balance"] as? JSONObject }

    struct Probe {
        var ok = false
        var limits: [JSONObject] = []
        var balance: JSONObject? = nil
        var helpText = ""
        var auth = false
        var transport = false
    }

    static func probeLimits(_ key: String) async -> Probe {
        let request = HTTP.request(balanceEndpoint, headers: ["Authorization": "Bearer " + key, "Accept": "application/json"])
        let payload: Any
        do {
            payload = try await HTTP.json(request, timeout: 10)
        } catch {
            if error.status == 401 || error.status == 403 { return Probe(helpText: authHelpBadKey, auth: true) }
            if error.status != 0 { return Probe(helpText: "Ollama's balance endpoint returned status \(error.status). Local stats are still shown.") }
            if error.transport {
                // A transport failure reached no server at all (no route, no
                // DNS). Any real answer, an error status included, is a server
                // we should stop pestering; this is not.
                return Probe(helpText: "Couldn't reach Ollama's balance endpoint. Retrying shortly. Local stats are still shown.", transport: true)
            }
            return Probe(helpText: "Ollama's balance endpoint returned an invalid answer. Local stats are still shown.")
        }
        let out = balanceLimits(payload)
        let balance = purchasedBalance(payload)
        if out.isEmpty && balance == nil {
            return Probe(helpText: "Ollama's balance endpoint returned no limits. Local stats are still shown.")
        }
        return Probe(ok: true, limits: out, balance: balance)
    }

    /// The plan Ollama names for the key, "" when it names none, nil when it
    /// couldn't be asked.
    static func probePlan(_ key: String) async -> String? {
        let request = HTTP.request(meEndpoint, method: "POST", headers: ["Authorization": "Bearer " + key, "Accept": "application/json"])
        guard let payload = try? await HTTP.json(request, timeout: 10) else { return nil }
        // Ollama's UserResponse tags the field `plan`; Go's decoder takes
        // either case, so `Plan` is read too.
        let p = obj(payload)
        var plan = str(p["plan"])
        if plan.isEmpty { plan = str(p["Plan"]) }
        plan = String(plan.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        return plan.isEmpty ? "" : plan.prefix(1).uppercased() + plan.dropFirst()
    }

    struct Limits {
        var limits: [JSONObject] = []
        var tierLabel = ""
        var usageStatusText = ""
        var authHelpText = ""
        var live = false
        var fetchedAtMs: Int64 = 0
        var balance: JSONObject? = nil
        var retryAdvised = false
    }

    static func collectLimits(_ key: String, force: Bool) async -> Limits {
        var result = Limits()
        if key.isEmpty {
            result.usageStatusText = Status.waitingForAuth
            result.authHelpText = authHelpNoKey
            return result
        }
        // A panel that is opened and shut repeatedly must not turn into a
        // request per flick, so recent probe results are reused for a short
        // window, and kept as the answer of record when a later probe fails.
        // Keyed by the credential: another key never shows this one's
        // allowance or plan.
        let cache = LimitsCache("ollama", key)
        let cachedPlan = str(cache.data["plan"])

        // force is a person asking for fresh numbers, so it skips the reuse
        // window entirely.
        if cache.fresh(force, allowEmpty: keptBalance(cache) != nil) {
            result.limits = cache.limits
            result.tierLabel = cachedPlan
            result.live = true
            result.fetchedAtMs = cache.fetchedAt
            result.balance = keptBalance(cache)
            return result
        }

        let probe = await probeLimits(key)
        if probe.ok {
            // A plan lookup that failed keeps the plan last named, rather
            // than blanking a label the account still has.
            let plan = await probePlan(key) ?? cachedPlan
            let fetchedAt = cache.save(probe.limits, onlyIfNewer: true, extra: ["plan": plan, "balance": probe.balance ?? NSNull()])
            result.limits = probe.limits
            result.tierLabel = plan
            result.live = true
            result.fetchedAtMs = fetchedAt
            result.balance = probe.balance
            return result
        }

        // The first probe after login often fires before DHCP has handed out
        // a route. Ask the panel to try again sooner than its regular interval.
        if probe.transport { result.retryAdvised = true }
        result.authHelpText = probe.helpText
        let fallback = cache.kept().limits
        let balance = keptBalance(cache)
        if !fallback.isEmpty || !(balance ?? [:]).isEmpty {
            result.limits = fallback
            result.tierLabel = cachedPlan
            result.fetchedAtMs = cache.fetchedAt
            result.balance = balance
        }
        if probe.auth {
            result.usageStatusText = Status.signInExpired
        } else if fallback.isEmpty && (balance ?? [:]).isEmpty {
            result.usageStatusText = Status.limitsUnavailable("Ollama")
        }
        return result
    }

    // MARK: - Record

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let modelPrefix = str(Self.readConfig()["modelPrefix"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stats = Self.cachedLocalStats(options.scanMaxAge, modelPrefix: modelPrefix)
        let hasStats = !obj(stats["modelUsage"]).isEmpty

        let key = Self.apiKey()
        var record = baseRecord(id, name, ["hasLocalStats": hasStats])
        record.merge(stats) { _, new in new }

        // A machine with neither a key nor any Ollama Cloud sessions doesn't
        // use it, and the panel skips the record; that is no trouble to report.
        if !key.isEmpty || hasStats {
            let limits = await Self.collectLimits(key, force: options.force)
            let hasBalance = !(limits.balance ?? [:]).isEmpty
            record["ready"] = true
            record["tierLabel"] = limits.tierLabel
            record["usageStatusText"] = limits.usageStatusText
            record["authHelpText"] = limits.authHelpText
            record["limits"] = limits.limits
            record["limitsStale"] = (!limits.limits.isEmpty || hasBalance) && !limits.live
            record["limitsFetchedAt"] = limits.fetchedAtMs
            if hasBalance { record["balance"] = limits.balance! }
            if limits.retryAdvised { record["retryAdvised"] = true }
        }
        return record
    }
}
