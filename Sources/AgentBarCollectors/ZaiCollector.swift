import Foundation
import AgentBarCore

/// Z.ai GLM Coding Plan.
///
/// Rate limits and the plan tier come from Z.ai's coding-plan monitor
/// endpoint (…/api/monitor/usage/quota/limit), which reports the rolling
/// 5-hour and weekly token windows. That endpoint only answers for keys that
/// carry a Coding Plan; a generic pay-as-you-go key gets "no coding plan" and
/// the record shows local stats alone, which is no trouble.
///
/// Local stats come from pi/omp sessions, opencode's message stores, and
/// Claude Code / MiniMax Code / Codex sent to Z.ai or answered by a GLM model.
/// Both the scan and the probe are cached: the panel fires `--limits-only`
/// on every open, so a repeated open reuses a recent scan and never re-probes
/// Z.ai more than once every few seconds.
public struct ZaiCollector: Collector {
    public let id = "zai"
    public let name = "Z.ai"
    public init() {}

    static let authHelpNoKey = "Set ZAI_API_KEY (or add ~/.config/agentbar/agents/zai.json) to show Coding Plan limits."
    static let authHelpBadKey = "Z.ai rejected the saved API key. Update it in ~/.config/agentbar/agents/zai.json or ZAI_API_KEY."

    /// Global (Z.ai) vs China (Zhipu / BigModel) split the same API under two hosts.
    static let platforms = ["zai": "https://api.z.ai", "zhipu": "https://open.bigmodel.cn"]
    static let quotaPath = "/api/monitor/usage/quota/limit"
    /// Authentication failed (1000), no credential sent (1001), token expired
    /// (1003), two-factor authentication needed (1005).
    static let authErrorCodes: Set<String> = ["1000", "1001", "1003", "1005"]

    /// A key with no Coding Plan behind it (a pay-as-you-go account) gets the
    /// same answer every time, so it is asked again hourly rather than on
    /// every run; force asks at once, for someone who just subscribed.
    static let noPlanRecheckSeconds: Double = 3600

    /// The pi, omp and opencode provider ids for Z.ai's and Zhipu's APIs:
    /// pi's `zai` and `zai-coding-cn`, omp's `zai` and `zhipu-coding-plan`,
    /// and models.dev's (opencode's) `zai`, `zhipuai`, `zai-coding-plan` and
    /// `zhipuai-coding-plan`, plus `zhipu`. Exact names: a custom `zai-proxy`
    /// gateway is not this subscription.
    static let providers = ["zai", "zhipu", "zai-coding-cn", "zhipu-coding-plan", "zhipuai", "zai-coding-plan", "zhipuai-coding-plan"]

    /// Coding-plan limit windows are tagged by (unit, number); the monitor
    /// endpoint reports one CREDIT_LIMIT row per window (older responses used
    /// TOKENS_LIMIT).
    static let limitTypes: Set<String> = ["CREDIT_LIMIT", "TOKENS_LIMIT"]
    static let limitWindows: [[Double]: String] = [[3, 5]: "Session (5-hour)", [6, 1]: "Weekly (7-day)"]

    // MARK: - Credentials

    static func readEnvFile(_ url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            // Unreadable, or not UTF-8: no keys from it.
            return [:]
        }
        var values: [String: String] = [:]
        let quotes = CharacterSet(charactersIn: "'\"")
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export ") { line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces) }
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            values[key] = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: quotes)
        }
        return values
    }

    static func readConfig() -> JSONObject { readJSON(Paths.agentConfigDir.appendingPathComponent("zai.json")) }

    static var piAgentDir: URL {
        Env.get("PI_CODING_AGENT_DIR").map(Paths.expand) ?? Paths.home.appendingPathComponent(".pi/agent")
    }

    /// pi/omp keep a key they were given with /login in auth.json. Only a
    /// literal key is taken: a `$VAR` or `!command` entry is resolved by pi alone.
    static func authJSONKey(_ url: URL, _ provider: String) -> String {
        guard let entry = readJSON(url)[provider] as? JSONObject else { return "" }
        let key = str(entry["key"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return key.hasPrefix("!") || key.hasPrefix("$") ? "" : key
    }

    /// (apiKey, platform), platform a `platforms` key.
    static func credentials() -> (String, String) {
        let config = readConfig()
        // An explicit config file wins, then live env, then whatever omp/pi stored.
        var key = str(config["apiKey"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var platform = str(config["platform"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func orPlatform(_ p: String) -> String { platform.isEmpty ? p : platform }

        if key.isEmpty {
            if let env = Env.get("ZAI_API_KEY") {
                key = env; platform = orPlatform("zai")
            } else if let env = Env.get("ZHIPU_API_KEY") ?? Env.get("ZHIPUAI_API_KEY") {
                key = env; platform = orPlatform("zhipu")
            }
        }
        if key.isEmpty {
            for envPath in [Paths.home.appendingPathComponent(".omp/agent/.env"), piAgentDir.appendingPathComponent(".env")] {
                let values = readEnvFile(envPath)
                if let v = values["ZAI_API_KEY"], !v.isEmpty { key = v; platform = orPlatform("zai"); break }
                let zhipu = [values["ZHIPU_API_KEY"], values["ZHIPUAI_API_KEY"]].compactMap { $0 }.first { !$0.isEmpty }
                if let zhipu { key = zhipu; platform = orPlatform("zhipu"); break }
            }
        }
        // The key opencode keeps for Z.ai or Zhipu, as the agents panel saves it.
        if key.isEmpty {
            if let found = OpenCode.credentialKey("zai"), !found.isEmpty { key = found; platform = orPlatform("zai") }
            else if let found = OpenCode.credentialKey("zhipuai"), !found.isEmpty { key = found; platform = orPlatform("zhipu") }
        }
        if key.isEmpty {
            for authPath in [piAgentDir.appendingPathComponent("auth.json"), Paths.home.appendingPathComponent(".omp/agent/auth.json")] {
                let zai = authJSONKey(authPath, "zai")
                if !zai.isEmpty { key = zai; platform = orPlatform("zai"); break }
                let zhipu = authJSONKey(authPath, "zhipu")
                if !zhipu.isEmpty { key = zhipu; platform = orPlatform("zhipu"); break }
            }
        }
        if platforms[platform] == nil { platform = "zai" }
        return (key, platform)
    }

    // MARK: - Coding-plan limits

    static func isoFromMs(_ value: Any?) -> String {
        guard var ts = jsonNumber(value) ?? (value as? String).flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
              ts.isFinite, ts > 0 else { return "" }
        // The field is milliseconds, but a plain-seconds epoch is accepted
        // too rather than rendered as a date 1000x in the future.
        if ts < 1e12 { ts *= 1000 }
        guard ts < 253_402_300_800_000 else { return "" }
        return ISOTime.string(Date(timeIntervalSince1970: ts / 1000))
    }

    struct Probe {
        var ok = false
        var limits: [JSONObject] = []
        var tierLabel = ""
        var detail = ""
        var transport = false
        var keyRejected = false
        var noPlan = false
    }

    /// Probe the monitor endpoint. The endpoint answers HTTP 200 even when the
    /// key has no plan, carrying {"success": false, "msg": "…coding plan…"}
    /// instead of a data payload.
    static func fetchLimits(_ apiKey: String, _ platform: String) async -> Probe {
        let request = HTTP.request(platforms[platform]! + quotaPath, headers: [
            // This endpoint takes the raw token, not a Bearer prefix.
            "Authorization": apiKey,
            "Accept-Language": "en-US,en",
            "Content-Type": "application/json",
        ])
        let body: Any
        do {
            body = try await HTTP.json(request, timeout: 15)
        } catch {
            if error.status == 401 || error.status == 403 { return Probe(detail: authHelpBadKey, keyRejected: true) }
            if error.status != 0 { return Probe(detail: "Z.ai's monitor endpoint returned HTTP \(error.status). Local stats are still shown.") }
            if error.transport {
                // No answer from any server: no route, no DNS, a timeout, a reset.
                return Probe(detail: "Couldn't reach Z.ai's monitor endpoint. Retrying shortly. Local stats are still shown.", transport: true)
            }
            return Probe(detail: "Z.ai returned an invalid monitor response. Local stats are still shown.")
        }

        let bodyObj = body as? JSONObject
        guard let data = bodyObj?["data"] as? JSONObject, let items = data["limits"] as? [Any] else {
            let msg = String(str(bodyObj?["msg"]).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            let code = str(bodyObj?["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            // Z.ai names a refused credential in the body under HTTP 200, with
            // the authentication codes of docs.z.ai/api-reference/api-code.
            if authErrorCodes.contains(code) { return Probe(detail: authHelpBadKey, keyRejected: true) }
            if msg.lowercased().contains("coding plan") { return Probe(noPlan: true) }
            return Probe(detail: (msg.isEmpty ? "Z.ai's monitor endpoint returned no limits" : msg) + ". Local stats are still shown.")
        }

        var limits: [JSONObject] = []
        for case let item as JSONObject in items {
            guard let type = item["type"] as? String, limitTypes.contains(type) else { continue }
            let unit = jsonNumber(item["unit"]), count = jsonNumber(item["number"])
            guard let unit, let count, let label = limitWindows[[unit, count]] else {
                // A window Z.ai adds later would vanish silently otherwise.
                warn("unmapped limit window (unit=\(str(item["unit"])), number=\(str(item["number"])))", collector: "zai")
                continue
            }
            // A missing or unparseable percentage is skipped: a false 0% meter
            // reads as a fresh allowance, which is worse than showing one
            // fewer window.
            guard let raw = jsonNumber(item["percentage"]), raw.isFinite else { continue }
            limits.append(limitEntry(label, raw / 100, isoFromMs(item["nextResetTime"])))
        }
        if limits.isEmpty { return Probe(detail: "Z.ai's monitor endpoint returned no limits. Local stats are still shown.") }
        let tier = String(str(data["level"]).trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        let label = tier.isEmpty ? "" : tier.prefix(1).uppercased() + tier.dropFirst().lowercased()
        return Probe(ok: true, limits: limits, tierLabel: label)
    }

    struct Limits {
        var limits: [JSONObject] = []
        var tierLabel = ""
        var usageStatusText = ""
        var authHelpText = ""
        var retryAdvised = false
        var live = false
        var fetchedAtMs: Int64 = 0
    }

    /// Fresh limits when a probe is due, else the last known ones. Reuses a
    /// recent probe so repeated panel opens do not spam the endpoint, and
    /// keeps the last known limits as the answer of record when a later
    /// probe fails.
    static func collectLimits(_ apiKey: String, _ platform: String, force: Bool) async -> Limits {
        var result = Limits()
        // Keyed by who the numbers belong to: another key, or the same key on
        // the other host, never shows this one's allowance.
        let cache = LimitsCache("zai", platform, apiKey)

        func reuse() -> Limits {
            result.limits = cache.limits
            result.tierLabel = str(cache.data["tierLabel"])
            result.live = true
            result.fetchedAtMs = cache.limits.isEmpty ? 0 : cache.fetchedAt
            return result
        }
        func noPlan() -> Bool { isJSONBool(cache.data["noWindows"]) && (cache.data["noWindows"] as? Bool) == true }
        func standsIn() -> Bool {
            // force is a person asking for fresh numbers, so it skips the reuse
            // window. A key without a plan is an answer too, and stands in longer.
            if noPlan() && !force && cache.youngerThan(noPlanRecheckSeconds) { return true }
            return cache.fresh(force, allowEmpty: true)
        }

        if standsIn() { return reuse() }

        // flock is held across the probe, so concurrent runs ask Z.ai once.
        let outcome: ProbeLock.Outcome<Probe> = await ProbeLock.with(cache) {
            if !force {
                // Another run may have probed while this one waited for the lock.
                cache.reload()
                if standsIn() { return .reused }
            }
            return .probed(await fetchLimits(apiKey, platform))
        }
        guard case .probed(let probe) = outcome else { return reuse() }
        if probe.ok {
            let fetchedAt = cache.save(probe.limits, extra: ["tierLabel": probe.tierLabel])
            result.limits = probe.limits
            result.tierLabel = probe.tierLabel
            result.live = true
            result.fetchedAtMs = fetchedAt
            return result
        }
        // A working key without a Coding Plan is a pay-as-you-go account: Z.ai
        // has no limits to show for it, which is no trouble. The windows kept
        // from a plan that has since lapsed go with it, so a later failed
        // check can't bring them back.
        if probe.noPlan {
            cache.save([], extra: ["tierLabel": "", "noWindows": true])
            result.live = true
            return result
        }

        // A transport failure reached no server (typically the seconds after
        // login before the network is up), so ask the panel to retry sooner.
        if probe.transport { result.retryAdvised = true }
        // A kept window whose reset has passed comes back at zero: the
        // allowance it measured has been renewed, so it is untouched.
        let (fallback, fetchedAt) = cache.kept()
        result.limits = fallback
        result.tierLabel = str(cache.data["tierLabel"])
        result.fetchedAtMs = fetchedAt
        if probe.keyRejected {
            result.usageStatusText = Status.signInExpired
            result.authHelpText = probe.detail
        } else if !fallback.isEmpty {
            result.authHelpText = probe.detail
        } else if !noPlan() {
            // A key that last said it has no plan has no limits to lose, so a
            // failed recheck is no news.
            result.usageStatusText = Status.limitsUnavailable("Z.ai")
            result.authHelpText = probe.detail
        }
        return result
    }

    // MARK: - Local stats

    static let billedHere: Accept = { provider, _, _ in ZaiCollector.providers.contains(provider.lowercased()) }

    /// Z.ai turns from pi/omp sessions, opencode's stores, Claude Code's
    /// transcripts (pointed at Z.ai, or answered by a GLM model), MiniMax
    /// Code's custom providers at Z.ai's hosts and Codex routed there, and
    /// whether every source was read (safe to cache).
    static func scanSessions(reuse: Bool) -> (JSONObject, Bool) {
        let stats = Stats()
        let pattern = #""provider"\s*:\s*"("# + providers.joined(separator: "|") + #")""#
        let (piRows, piComplete) = Pi.scan(pattern: pattern, accept: billedHere)
        // The closing quote makes the database's prefilter match the whole id.
        let (dbRows, dbComplete) = OpenCode.scan(providers: providers.map { $0 + "\"" }, accept: billedHere)
        let (routedRows, routedComplete) = Routed.scan(owner: "zai", reuse: reuse)
        for row in piRows + dbRows + routedRows { stats.addRow(row, model: row.model.isEmpty ? "glm" : row.model) }
        var snapshot = stats.snapshot()
        snapshot["hasLocalStats"] = !stats.modelUsage.isEmpty
        return (snapshot, piComplete && dbComplete && routedComplete)
    }

    static func cachedLocalStats(_ maxAge: Double) -> JSONObject {
        // The digest covers every data path the scan reads.
        let sources = Pi.sessionRoots().map(\.path) + [OpenCode.db.path] + Routed.sources
        // A forced scan reads every Codex rollout again too.
        return cachedScan("zai", sources: sources, maxAge: maxAge, match: Routed.match) { scanSessions(reuse: maxAge > 0) }.stats
    }

    // MARK: - Record

    public func collect(_ options: CollectOptions) async -> JSONObject {
        var record = baseRecord(id, name)
        record.merge(Self.cachedLocalStats(options.scanMaxAge)) { _, new in new }

        let (apiKey, platform) = Self.credentials()
        if apiKey.isEmpty {
            // Z.ai in use here without a key to ask for its limits; a machine
            // that has never used it is simply skipped.
            if record["hasLocalStats"] as? Bool == true {
                record["ready"] = true
                record["usageStatusText"] = Status.waitingForAuth
                record["authHelpText"] = Self.authHelpNoKey
            }
            return record
        }

        let limits = await Self.collectLimits(apiKey, platform, force: options.force)
        record["ready"] = true
        record["limits"] = limits.limits
        record["limitsStale"] = !limits.limits.isEmpty && !limits.live
        record["limitsFetchedAt"] = limits.fetchedAtMs
        record["tierLabel"] = limits.tierLabel
        record["usageStatusText"] = limits.usageStatusText
        record["authHelpText"] = limits.authHelpText
        if limits.retryAdvised { record["retryAdvised"] = true }
        return record
    }
}
