import Foundation
import AgentBarCore

/// Synthetic.
///
/// Local stats come from pi/omp sessions and opencode messages that ran on
/// the synthetic provider, and from Claude Code, MiniMax Code and Codex
/// sessions sent to Synthetic's API. The account's allowances (the rolling
/// five-hour request limit, the weekly credits, search and free tool calls)
/// come from Synthetic's documented GET https://api.synthetic.new/v2/quotas,
/// which doesn't count against them.
public struct SyntheticCollector: Collector {
    public let id = "synthetic"
    public let name = "Synthetic"
    public init() {}

    static let provider = "synthetic"
    static let apiBaseURL = "https://api.synthetic.new"
    static let authHelp = "Set SYNTHETIC_API_KEY, or sign in to Synthetic in pi, omp or opencode, to read its quotas."
    static let refusedHelp = "Synthetic rejected the API key. Set a current one in SYNTHETIC_API_KEY or sign in to Synthetic again."

    /// A plain finite JSON number, nil for anything else (booleans too).
    static func finiteNumber(_ value: Any?) -> Double? {
        guard let n = jsonNumber(value), n.isFinite else { return nil }
        return n
    }

    /// Synthetic serves Hugging Face models as "hf:org/model"; the model is
    /// the last part. An alias (syn:large:text) is kept whole.
    static func modelName(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("hf:") { value.removeFirst(3) }
        while value.hasSuffix("/") { value.removeLast() }
        let last = value.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        return last.isEmpty ? "synthetic" : last
    }

    // MARK: - Local stats

    static func piAgentDirs() -> [URL] {
        let home = Paths.home
        var dirs = [Env.get("PI_CODING_AGENT_DIR").map(Paths.expand) ?? home.appendingPathComponent(".pi/agent"),
                    home.appendingPathComponent(".omp/agent")]
        // `omp --profile=<name>` (and pi's equivalent) moves the agent tree
        // under <base>/profiles/<name>/.
        for base in [home.appendingPathComponent(".pi"), home.appendingPathComponent(".omp")] {
            let profiles = base.appendingPathComponent("profiles")
            guard let children = try? FileManager.default.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil) else { continue }
            dirs += children.filter(Paths.isDir).map { $0.appendingPathComponent("agent") }.sorted { $0.path < $1.path }
        }
        return dirs
    }

    /// pi, omp, and opencode name the provider alike. Exact match: opencode
    /// provider ids are free-form.
    static let billedHere: Accept = { provider, _, _ in provider == "synthetic" }

    static func runLocalScans(reuse: Bool) -> (JSONObject, Bool) {
        let stats = Stats()
        let (piRows, piComplete) = Pi.scan(pattern: #""provider"\s*:\s*"synthetic""#, accept: billedHere)
        // The closing quote makes the database's prefilter match the whole id.
        let (dbRows, dbComplete) = OpenCode.scan(providers: [provider + "\""], accept: billedHere)
        // Claude Code, MiniMax Code and Codex sent to Synthetic's host, or
        // Claude Code answered by an hf:/syn: model.
        let (routedRows, routedComplete) = Routed.scan(owner: "synthetic", reuse: reuse)
        for row in piRows + dbRows + routedRows { stats.addRow(row, model: modelName(row.model)) }
        return (stats.snapshot(), piComplete && dbComplete && routedComplete)
    }

    static func cachedLocalStats(_ maxAge: Double) -> JSONObject {
        // The digest covers every data path the scan reads. A forced scan
        // reads every Codex rollout again too.
        let sources = [Paths.home.path, OpenCode.db.path] + Pi.sessionRoots().map(\.path) + Routed.sources
        return cachedScan("synthetic", sources: sources, maxAge: maxAge, match: Routed.match) { runLocalScans(reuse: maxAge > 0) }.stats
    }

    // MARK: - Credentials

    static let piEnvReference = try! NSRegularExpression(pattern: #"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))"#)

    /// pi, omp and opencode keep {"synthetic": {"key": ...}}. pi's key may
    /// also be a $ENV_VAR reference, resolved here, or a !command, which
    /// stays pi's.
    static func storedKey(_ url: URL) -> String {
        let entry = obj(readJSON(url)[provider])
        let key = str(entry["key"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty || key.hasPrefix("!") { return "" }
        var resolved = key
        let env = ProcessInfo.processInfo.environment
        for match in piEnvReference.matches(in: key, range: NSRange(key.startIndex..., in: key)).reversed() {
            let group = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let nameRange = Range(group, in: key), let whole = Range(match.range, in: resolved) else { return "" }
            let value = env[String(key[nameRange])] ?? ""
            if value.isEmpty { return "" }
            resolved.replaceSubrange(whole, with: value)
        }
        return resolved.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func apiKey() -> String {
        if let explicit = Env.get("SYNTHETIC_API_KEY") { return explicit }
        // The key opencode keeps in its database, as the agents panel saves it.
        if let key = OpenCode.credentialKey("synthetic"), !key.isEmpty { return key }
        // The default pi and omp sign-ins, then opencode's, then each named
        // profile's: a profile's sessions are counted, so a sign-in made only
        // there must read its quotas too, without outranking the defaults.
        let agentDirs = piAgentDirs()
        var paths = agentDirs.prefix(2).map { $0.appendingPathComponent("auth.json") }
        paths.append(OpenCode.authFile)
        paths += agentDirs.dropFirst(2).map { $0.appendingPathComponent("auth.json") }
        for path in paths {
            let key = storedKey(path)
            if !key.isEmpty { return key }
        }
        return ""
    }

    // MARK: - Quotas

    static func usedFraction(_ used: Any?, _ maximum: Any?) -> Double? {
        guard let used = finiteNumber(used), let maximum = finiteNumber(maximum), maximum > 0 else { return nil }
        return max(0, min(1, used / maximum))
    }

    static func resetTime(_ value: Any?) -> String {
        let raw = str(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return !raw.isEmpty && ISOTime.parse(raw, assumeUTC: true) != nil ? raw : ""
    }

    static func requestWindow(_ label: String, _ payload: Any?, title: String? = nil) -> JSONObject? {
        let p = obj(payload)
        guard let percent = usedFraction(p["requests"], p["limit"]) else { return nil }
        var window: JSONObject = ["label": label, "percent": percent, "resetsAt": resetTime(p["renewsAt"])]
        if let title { window["title"] = title }
        return window
    }

    static func parseQuotas(_ payload: JSONObject) -> [JSONObject] {
        var limits: [JSONObject] = []
        // The rolling limit and the weekly credits regenerate a little at a
        // time. nextTickAt and nextRegenAt say when the next share comes back,
        // not when the window starts over, so they are no reset time: reading
        // them as one would zero a window that has only regained a sliver.
        let rolling = obj(payload["rollingFiveHourLimit"])
        if let remaining = finiteNumber(rolling["remaining"]), let maximum = finiteNumber(rolling["max"]), maximum > 0 {
            let limited = isJSONBool(rolling["limited"]) && (rolling["limited"] as? Bool) == true
            let percent = limited ? 1.0 : max(0, min(1, 1 - remaining / maximum))
            limits.append(["label": "Rolling (5h)", "percent": percent, "resetsAt": ""])
        }
        if let weekly = finiteNumber(obj(payload["weeklyTokenLimit"])["percentRemaining"]) {
            limits.append(["label": "Weekly credits", "percent": max(0, min(1, 1 - weekly / 100)), "resetsAt": ""])
        }
        // The documented bucket. Accounts on the credit system still receive
        // it, at zero, so it stands in only when neither of those parsed.
        if limits.isEmpty, let window = requestWindow("Subscription requests", payload["subscription"]) {
            limits.append(window)
        }
        for window in [requestWindow("Search (hourly)", obj(payload["search"])["hourly"], title: "Search"),
                       requestWindow("Free tool calls", payload["freeToolCalls"])] {
            if let window { limits.append(window) }
        }
        return limits
    }

    struct Probe {
        var ok = false
        var limits: [JSONObject] = []
        var helpText = ""
        var refused = false
        var transport = false
    }

    static func probeQuotas(_ key: String, _ baseURL: String) async -> Probe {
        // SYNTHETIC_API_BASE_URL moves the endpoint, never the key onto a
        // connection anyone on the way can read.
        guard HTTP.trustedEndpoint(baseURL) else {
            return Probe(helpText: "SYNTHETIC_API_BASE_URL must use HTTPS (plain HTTP only for loopback). Local Synthetic stats are still shown.")
        }
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        let request = HTTP.request(base + "/v2/quotas", headers: [
            "Authorization": "Bearer " + key,
            "Accept": "application/json",
            "User-Agent": "agentbar-agent-usage-synthetic/1.0",
        ])
        let payload: Any
        do {
            payload = try await HTTP.json(request, timeout: 10)
        } catch {
            if error.status == 401 || error.status == 403 { return Probe(helpText: refusedHelp, refused: true) }
            if error.status != 0 { return Probe(helpText: "Synthetic's quota endpoint returned status \(error.status). Local Synthetic stats are still shown.") }
            if error.transport {
                // A transport failure reached no server at all: no route, no DNS.
                return Probe(helpText: "Couldn't reach Synthetic's quota endpoint. Retrying shortly. Local Synthetic stats are still shown.", transport: true)
            }
            return Probe(helpText: "Synthetic returned an unreadable quota answer. Local Synthetic stats are still shown.")
        }
        let limits = (payload as? JSONObject).map(parseQuotas) ?? []
        if limits.isEmpty { return Probe(helpText: "Synthetic's quota endpoint returned no quotas. Local Synthetic stats are still shown.") }
        return Probe(ok: true, limits: limits)
    }

    struct Limits {
        var limits: [JSONObject] = []
        var usageStatusText = ""
        var authHelpText = ""
        var stale = false
        var fetchedAtMs: Int64 = 0
        var retryAdvised = false
    }

    static func collectLimits(_ key: String, _ baseURL: String, force: Bool) async -> Limits {
        var result = Limits()
        if key.isEmpty { return result }
        // One cache per key, so another key never shows this one's quotas.
        let cache = LimitsCache("synthetic", key)
        // force is a person asking for fresh numbers, so it skips the reuse window.
        if cache.fresh(force) {
            result.limits = cache.limits
            result.fetchedAtMs = cache.fetchedAt
            return result
        }
        let probe = await probeQuotas(key, baseURL)
        if probe.ok {
            result.limits = probe.limits
            result.fetchedAtMs = cache.save(probe.limits, onlyIfNewer: true)
            return result
        }
        // Last good numbers, marked stale, beat an empty section while the
        // check fails. A kept window whose reset has passed is untouched, not
        // unknown: it comes back at zero with no reset time until the next check.
        let (fallback, fetchedAt) = cache.kept()
        result.limits = fallback
        result.stale = !fallback.isEmpty
        result.fetchedAtMs = fetchedAt
        result.retryAdvised = probe.transport
        if probe.refused {
            result.usageStatusText = Status.signInExpired
            result.authHelpText = probe.helpText
        } else if fallback.isEmpty {
            result.usageStatusText = Status.limitsUnavailable("Synthetic")
            result.authHelpText = probe.helpText
        }
        return result
    }

    // MARK: - Record

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let stats = Self.cachedLocalStats(options.scanMaxAge)
        let key = Self.apiKey()
        let limits = await Self.collectLimits(key, Env.get("SYNTHETIC_API_BASE_URL") ?? Self.apiBaseURL, force: options.force)
        let inUse = number(stats["totalPrompts"]) > 0

        var record = baseRecord(id, name, [
            "ready": inUse || !key.isEmpty,
            // A key with no sessions here has no local stats to show.
            "hasLocalStats": number(stats["totalSessions"]) > 0 || inUse || !obj(stats["modelUsage"]).isEmpty,
            // The quotas answer names no plan.
            "tierLabel": "",
            "usageStatusText": limits.usageStatusText,
            "authHelpText": limits.authHelpText,
            "limits": limits.limits,
            "limitsStale": limits.stale,
            "limitsFetchedAt": limits.fetchedAtMs,
        ])
        if inUse && key.isEmpty {
            record["usageStatusText"] = Status.waitingForAuth
            record["authHelpText"] = Self.authHelp
        }
        if limits.retryAdvised { record["retryAdvised"] = true }
        record.merge(stats) { _, new in new }
        return record
    }
}
