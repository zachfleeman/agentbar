import Foundation
import AgentBarCore

/// MiniMax Token Plan.
///
/// The 5-hour session and weekly windows come from MiniMax's Token Plan API
/// with the key MiniMax's own `mmx` CLI, opencode, or pi saved. Each
/// credential's last good limits are cached, so a failed check keeps showing
/// them, marked stale, rather than dropping the section.
///
/// Local stats come from MiniMax Code's own session files, and from pi/omp
/// and opencode sessions that ran on a MiniMax provider.
public struct MiniMaxCollector: Collector {
    public let id = "minimax"
    public let name = "MiniMax"
    public init() {}

    static let defaultBaseURL = "https://api.minimax.io"
    static let cnBaseURL = "https://api.minimaxi.com"
    static let authHelp = "Set MINIMAX_API_KEY, or sign in to MiniMax in opencode, to show Token Plan limits."
    static let authHelpBadKey = "MiniMax rejected the saved credentials. Set MINIMAX_API_KEY, or sign in to MiniMax again with `mmx` or opencode."
    /// The plan the quota endpoint describes: only a Token Plan has these windows.
    static let tierLabel = "Token Plan"
    /// The pi/omp and opencode provider names MiniMax bills, by region. Exact
    /// names: a custom gateway in front of MiniMax is not this account.
    static let providers = ["minimax", "minimax-cn", "minimax-coding-plan", "minimax-cn-coding-plan"]
    /// base_resp codes MiniMax answers a bad key with: 1004 is an
    /// authentication failure, 2049 an invalid API key.
    static let authStatusCodes: Set<Int> = [1004, 2049]
    /// The quota rows for MiniMax's media models ride on allowances of their
    /// own (video and image generation, speech, vision) and are not the
    /// coding plan.
    static let mediaModelWords = ["video", "image", "audio", "vision"]

    struct MiniMaxError: Error {
        var message: String
        var transport = false
        var rejected = false
        init(_ message: String, transport: Bool = false, rejected: Bool = false) {
            self.message = message; self.transport = transport; self.rejected = rejected
        }
    }

    // MARK: - Credentials

    static var mmxConfigDir: URL { Paths.expand(Env.get("MMX_CONFIG_DIR") ?? "~/.mmx") }

    static func mmxConfig() -> JSONObject {
        let dir = mmxConfigDir
        let parsed = readJSON(dir.appendingPathComponent("config.json"))
        if !parsed.isEmpty { return parsed }
        // Older mmx releases documented YAML configuration. Only read the one
        // scalar we need, avoiding a YAML dependency.
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("config.yaml")),
              let text = String(data: data, encoding: .utf8) else { return [:] }
        for line in text.components(separatedBy: .newlines) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            if line[..<colon].trimmingCharacters(in: .whitespaces) == "api_key" {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                return ["api_key": value.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))]
            }
        }
        return [:]
    }

    static func nonEmptyString(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    static func configKey(_ config: JSONObject) -> String {
        // `api_key or apiKey`: an empty api_key gives way to apiKey.
        let raw = truthy(config["api_key"]) ? config["api_key"] : config["apiKey"]
        if let key = nonEmptyString(raw) { return key }
        if let oauth = config["oauth"] as? JSONObject, let token = nonEmptyString(oauth["access_token"]) { return token }
        return ""
    }

    /// Python's truthiness of a parsed JSON value.
    static func truthy(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: return false
        case let s as String: return !s.isEmpty
        case let n as NSNumber: return n.doubleValue != 0
        case let a as [Any]: return !a.isEmpty
        case let d as JSONObject: return !d.isEmpty
        default: return true
        }
    }

    /// The host mmx itself asks: its base_url, then the OAuth session's
    /// resource_url, then the region (MINIMAX_REGION over the saved one).
    static func configBaseURL(_ config: JSONObject) -> String {
        let oauth = config["oauth"] as? JSONObject ?? [:]
        for value in [config["base_url"], oauth["resource_url"]] {
            if let url = nonEmptyString(value) { return url }
        }
        // mmx refuses a region it doesn't know; here one just doesn't decide.
        for region in [Env.get("MINIMAX_REGION") as Any?, config["region"], oauth["region"]] {
            if let r = region as? String, r == "cn" || r == "global" { return r == "cn" ? cnBaseURL : defaultBaseURL }
        }
        return defaultBaseURL
    }

    static var piAgentDir: URL {
        Env.get("PI_CODING_AGENT_DIR").map(Paths.expand) ?? Paths.home.appendingPathComponent(".pi/agent")
    }

    /// (key, provider) for the first provider `url` holds a literal key for.
    static func savedKey(_ url: URL, _ providers: [String]) -> (String, String) {
        let parsed = readJSON(url)
        for provider in providers {
            guard let entry = parsed[provider] as? JSONObject else { continue }
            let value = ["key", "apiKey", "token"].lazy.map { entry[$0] }.first(where: truthy) ?? nil
            // A pi `$VAR` or `!command` entry is resolved by pi alone.
            if let key = nonEmptyString(value), !key.hasPrefix("!"), !key.hasPrefix("$") { return (key, provider) }
        }
        return ("", "")
    }

    static func regionHost(_ provider: String) -> String { provider.hasPrefix("minimax-cn") ? cnBaseURL : defaultBaseURL }

    /// (key, host). A key only answers on its own region's host, so the host
    /// follows wherever the key came from: mmx's region applies to mmx's key
    /// alone. MINIMAX_BASE_URL overrides any of them.
    static func credentials() -> (String, String) {
        let override = Env.get("MINIMAX_BASE_URL")
        if let envKey = Env.get("MINIMAX_API_KEY") {
            return (envKey, override ?? (Env.get("MINIMAX_REGION") == "cn" ? cnBaseURL : defaultBaseURL))
        }
        let config = mmxConfig()
        let mmxKey = configKey(config)
        if !mmxKey.isEmpty { return (mmxKey, override ?? configBaseURL(config)) }

        // The key opencode or pi signed in to MiniMax with; a China-region
        // provider's key only answers on the China host. opencode keeps a key
        // it's given in its database.
        for provider in providers {
            if let key = OpenCode.credentialKey(provider), !key.isEmpty { return (key, override ?? regionHost(provider)) }
        }
        for path in [OpenCode.authFile, piAgentDir.appendingPathComponent("auth.json"), Paths.home.appendingPathComponent(".omp/agent/auth.json")] {
            // Only the provider ids MiniMax bills: a key saved under any other
            // name belongs to a gateway, and is never sent to MiniMax.
            let (key, provider) = savedKey(path, providers)
            if !key.isEmpty { return (key, override ?? regionHost(provider)) }
        }
        return ("", override ?? defaultBaseURL)
    }

    // MARK: - Token Plan limits

    /// Booleans, NaN and infinity are no numbers the quota API meant.
    static func num(_ value: Any?) -> Double? {
        guard let n = jsonNumber(value), n.isFinite else { return nil }
        return n
    }

    static func resetAt(_ entry: JSONObject, _ endKey: String, _ remainsKey: String) -> String {
        if let end = num(entry[endKey]), end > 0, end < 253_402_300_800_000 {
            return ISOTime.string(Date(timeIntervalSince1970: end / 1000))
        }
        // Without an end time MiniMax still says how long the window has
        // left, which places its own reset rather than guessing one.
        if let remains = num(entry[remainsKey]), remains > 0, remains < 1e14 {
            return ISOTime.string(Date().addingTimeInterval(remains / 1000))
        }
        return ""
    }

    static func usedFraction(_ remaining: Any?) -> Double? {
        guard let percent = num(remaining) else { return nil }
        return max(0, min(1, 1 - percent / 100))
    }

    static func isMediaRow(_ row: JSONObject) -> Bool {
        let name = str(row["model_name"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return mediaModelWords.contains { name.contains($0) }
    }

    /// current_*_status per window: 1 normal, 2 exhausted, 3 unlimited.
    static let statusExhausted: Double = 2
    static let statusUnlimited: Double = 3

    /// The shape mmx shows as "not in plan": both windows unlimited with
    /// nothing allotted, a model the plan doesn't cover rather than a full one.
    static func notInPlan(_ row: JSONObject) -> Bool {
        num(row["current_interval_total_count"]) == 0 && num(row["current_weekly_total_count"]) == 0
            && num(row["current_interval_status"]) == statusUnlimited && num(row["current_weekly_status"]) == statusUnlimited
    }

    static func windowUsed(_ row: JSONObject, _ percentKey: String, _ statusKey: String) -> Double? {
        let status = num(row[statusKey])
        // MiniMax's own status outranks the percentage: an exhausted window
        // may omit it or keep a stale one, and an unlimited one has nothing
        // to fill.
        if status == statusExhausted { return 1 }
        if status == statusUnlimited { return nil }
        return usedFraction(row[percentKey])
    }

    static func quotaLimits(_ payload: JSONObject) throws(MiniMaxError) -> [JSONObject] {
        guard let all = payload["model_remains"] as? [Any] else { throw MiniMaxError("MiniMax returned no Token Plan quotas") }
        // "general" is the language/agent quota. Without it the first row
        // that isn't a media model's stands for the plan. A model outside the
        // plan is never it.
        let rows = all.compactMap { $0 as? JSONObject }.filter { !notInPlan($0) }
        guard let general = rows.first(where: { $0["model_name"] as? String == "general" }) ?? rows.first(where: { !isMediaRow($0) }) else {
            throw MiniMaxError("MiniMax returned no usable Token Plan quota")
        }
        var limits: [JSONObject] = []
        if let interval = windowUsed(general, "current_interval_remaining_percent", "current_interval_status") {
            limits.append(["label": "Session (5-hour)", "percent": interval, "resetsAt": resetAt(general, "end_time", "remains_time")])
        }
        if let weekly = windowUsed(general, "current_weekly_remaining_percent", "current_weekly_status") {
            limits.append(["label": "Weekly (7-day)", "percent": weekly, "resetsAt": resetAt(general, "weekly_end_time", "weekly_remains_time")])
        }
        if limits.isEmpty { throw MiniMaxError("MiniMax returned no percentage-based Token Plan quotas") }
        return limits
    }

    static func fetchQuota(_ apiKey: String, _ baseURL: String) async throws(MiniMaxError) -> JSONObject {
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        let endpoint = base + "/v1/token_plan/remains"
        // MINIMAX_BASE_URL and mmx's own base_url or resource_url move the
        // endpoint, never the key onto a connection anyone on the way can read.
        guard HTTP.trustedEndpoint(endpoint) else {
            throw MiniMaxError("The MiniMax endpoint must use HTTPS (plain HTTP only for loopback); the key was not sent.")
        }
        let request = HTTP.request(endpoint, headers: ["Authorization": "Bearer \(apiKey)", "Content-Type": "application/json"])
        let payload: Any
        do {
            payload = try await HTTP.json(request, timeout: 12)
        } catch {
            if error.status == 401 || error.status == 403 { throw MiniMaxError(authHelpBadKey, rejected: true) }
            if (300..<400).contains(error.status) {
                // A redirect would carry the bearer to whatever host it names.
                throw MiniMaxError("MiniMax's quota endpoint redirected elsewhere; the key was not sent on.")
            }
            if error.status != 0 { throw MiniMaxError("MiniMax's quota endpoint returned HTTP \(error.status).") }
            if error.transport {
                // No answer from any server: no route, no DNS, a timeout, a reset.
                throw MiniMaxError("Couldn't reach the MiniMax API. Retrying shortly.", transport: true)
            }
            throw MiniMaxError("MiniMax returned an invalid quota response.")
        }
        guard let body = payload as? JSONObject else { throw MiniMaxError("MiniMax returned an invalid quota response.") }
        if let baseResp = body["base_resp"] as? JSONObject, let code = num(baseResp["status_code"]), code != 0 {
            if authStatusCodes.contains(Int(code)) { throw MiniMaxError(authHelpBadKey, rejected: true) }
            var message = str(baseResp["status_msg"])
            if message.isEmpty { message = "MiniMax rejected the quota request" }
            throw MiniMaxError(String(message.prefix(200)))
        }
        return body
    }

    struct Limits {
        var limits: [JSONObject] = []
        var usageStatusText = ""
        var authHelpText = ""
        var retryAdvised = false
        var live = false
        var fetchedAtMs: Int64 = 0
    }

    /// Fresh limits when a probe is due, else the last known ones.
    static func collectLimits(_ apiKey: String, _ baseURL: String, force: Bool) async -> Limits {
        var result = Limits()
        // Keyed by the credential and the host it signs in to: another key, or
        // the same key in the other region, never shows this one's allowance.
        var host = baseURL
        while host.hasSuffix("/") { host.removeLast() }
        let cache = LimitsCache("minimax", host, apiKey)

        func reuse() -> Limits {
            result.limits = cache.limits
            result.live = true
            result.fetchedAtMs = cache.fetchedAt
            return result
        }
        // force is a person asking for fresh numbers, so it skips the reuse
        // window; the interval absorbs repeated panel opens, not a refresh press.
        if cache.fresh(force) { return reuse() }

        let outcome: ProbeLock.Outcome<Result<[JSONObject], MiniMaxError>> = await ProbeLock.with(cache) {
            if !force {
                // Another run may have probed while this one waited for the lock.
                cache.reload()
                if cache.fresh(force) { return .reused }
            }
            do throws(MiniMaxError) {
                let payload = try await fetchQuota(apiKey, baseURL)
                return .probed(.success(try quotaLimits(payload)))
            } catch {
                return .probed(.failure(error))
            }
        }
        let failure: MiniMaxError
        switch outcome {
        case .reused: return reuse()
        case .probed(.success(let limits)):
            result.limits = limits
            result.live = true
            result.fetchedAtMs = cache.save(limits)
            return result
        case .probed(.failure(let error)): failure = error
        }

        // A transport failure reached no server (typically the seconds after
        // login before the network is up), so ask the panel to retry sooner.
        // A kept window whose reset has passed comes back at zero.
        let (fallback, fetchedAt) = cache.kept()
        result.retryAdvised = failure.transport
        result.authHelpText = failure.message
        if !fallback.isEmpty {
            result.limits = fallback
            result.fetchedAtMs = fetchedAt
        }
        if failure.rejected {
            result.usageStatusText = Status.signInExpired
        } else if fallback.isEmpty {
            result.usageStatusText = Status.limitsUnavailable("MiniMax")
        }
        return result
    }

    // MARK: - Local stats

    static let billedHere: Accept = { provider, _, _ in MiniMaxCollector.providers.contains(provider) }

    static func scanSessions(reuse: Bool) -> (JSONObject, Bool) {
        let stats = Stats()
        // Every source runs, so one unreadable source still leaves the
        // others. MiniMax Code on MiniMax's own routes or a custom provider at
        // MiniMax's host, and Claude Code pointed at MiniMax or answered by a
        // MiniMax model.
        let (routedRows, routedComplete) = Routed.scan(owner: "minimax", reuse: reuse)
        for row in routedRows { stats.addRow(row, model: row.model.isEmpty ? "minimax" : row.model) }
        let pattern = #""provider"\s*:\s*"("# + providers.joined(separator: "|") + #")""#
        let (piRows, piComplete) = Pi.scan(pattern: pattern, accept: billedHere)
        // pi counts each assistant turn as the prompt that asked for it.
        for row in piRows { stats.addRow(row, model: row.model.isEmpty ? "minimax" : row.model) }
        // The database's prefilter matches every MiniMax provider id.
        let (dbRows, dbComplete) = OpenCode.scan(providers: ["minimax"], accept: billedHere)
        for row in dbRows {
            var model = row.model
            while model.hasSuffix("/") { model.removeLast() }
            let last = model.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            stats.addRow(row, model: last.isEmpty ? "minimax" : last)
        }
        return (stats.snapshot(), routedComplete && piComplete && dbComplete)
    }

    static func cachedLocalStats(_ maxAge: Double) -> JSONObject {
        // The digest covers every data path the scan reads.
        let sources = [OpenCode.db.path] + Pi.sessionRoots().map(\.path) + Routed.sources
        // A forced scan reads every Codex rollout again too.
        return cachedScan("minimax", sources: sources, maxAge: maxAge, match: Routed.match) { scanSessions(reuse: maxAge > 0) }.stats
    }

    // MARK: - Record

    /// Nobody using MiniMax here: an empty record, which the panel skips.
    /// With a key, a failed check keeps the last good limits, marked stale;
    /// without one, local usage still shows and the limits wait for a key.
    static func record(_ apiKey: String, _ baseURL: String, force: Bool, stats: JSONObject?) async -> JSONObject {
        var record = baseRecord("minimax", "MiniMax")
        if let stats { record.merge(stats) { _, new in new } }
        let hasStats = !obj(record["modelUsage"]).isEmpty || number(record["totalPrompts"]) > 0
        record["hasLocalStats"] = hasStats

        if apiKey.isEmpty {
            if hasStats {
                record["ready"] = true
                record["usageStatusText"] = Status.waitingForAuth
                record["authHelpText"] = authHelp
            }
            return record
        }

        let limits = await collectLimits(apiKey, baseURL, force: force)
        record["ready"] = true
        record["tierLabel"] = limits.limits.isEmpty ? "" : tierLabel
        record["limits"] = limits.limits
        record["limitsStale"] = !limits.limits.isEmpty && !limits.live
        record["limitsFetchedAt"] = limits.fetchedAtMs
        record["usageStatusText"] = limits.usageStatusText
        record["authHelpText"] = limits.authHelpText
        if limits.retryAdvised { record["retryAdvised"] = true }
        return record
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let stats = Self.cachedLocalStats(options.scanMaxAge)
        let (apiKey, baseURL) = Self.credentials()
        return await Self.record(apiKey, baseURL, force: options.force, stats: stats)
    }
}
