import Foundation
import AgentBarCore

// Collect OpenCode usage into one display-ready JSON record.
//
// Local stats come from pi/omp sessions that ran through an opencode provider
// and from opencode's own message database, both of its stores. Only the Zen
// and Go providers count: opencode runs on Anthropic or OpenAI belong to the
// claude and codex records. The limits are the Go plan's rolling, weekly, and
// monthly meters from OpenCode's usage endpoint.

private let AGENT_ID = "opencode"
private let AGENT_NAME = "OpenCode"

// The subscription meters live on the Zen "go" gateway; the plain gateway has
// no usage endpoint. Limits are per-account, so they come from the same key
// regardless of which provider id a given run used. A Console session asks
// Console's own endpoint for the same numbers.
private let API_BASE_URL = "https://opencode.ai"
private let USAGE_PATH = "/zen/go/v1/usage"
private let CONSOLE_USAGE_PATH = "/inference/go/v1/usage"
private let CONSOLE_ORG_HEADER = "x-opencode-org-id"
private let CONSOLE_EXPIRED_HELP = "OpenCode's Console session has expired. Run `opencode auth login` to refresh it."

// A key with no Go plan behind it (a Zen pay-as-you-go account) gets the same
// answer every time, so it is asked again hourly rather than on every run;
// --force asks at once, for someone who just subscribed.
private let NO_PLAN_RECHECK_SECONDS: Double = 3600

// The subscription has two provider ids: "opencode" for the plain Zen
// gateway and "opencode-go" for the Go plan. Both spend the same account and
// both appear in pi sessions and in opencode's own database.
private let PROVIDERS = ["opencode", "opencode-go"]

// Usage percentages arrive as 0-100; the record contract wants 0-1. An
// unreadable value returns -1 so the caller can drop the window.
private func fraction(_ value: Any?) -> Double {
    guard let parsed = Py.float(value) else { return -1 }
    let percent = parsed / 100
    return percent.isFinite ? percent : -1
}

func opencodeModelName(_ raw: String) -> String {
    // opencode stores the model as a {providerID, modelID} object in its own
    // database and as a plain string in pi sessions; the shared readers hand
    // back the id either way. A variant suffix such as ":high" names the
    // thinking level, not the model.
    var value = raw
    while value.hasSuffix("/") { value.removeLast() }
    value = value.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
    value = value.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
    if value.isEmpty { value = "opencode" }
    // The panel title-cases words but cannot produce all-caps acronyms.
    if value.prefix(3).lowercased() == "glm" { value = "GLM" + value.dropFirst(3) }
    return value
}

// Exact match: opencode provider ids are free-form, and a custom
// "opencode-local" gateway is not this subscription. Anthropic and OpenAI
// runs never match, so the claude and codex collectors keep those.
private func billedHere(_ provider: String, _ model: String, _ entry: JSONObject) -> Bool { PROVIDERS.contains(provider) }

/// One way of asking OpenCode for the Go meters.
private struct Credential {
    var token: String
    var url: String
    var headers: [String: String] = [:]
    var expired = false
}

func opencodeAuthKey(_ path: URL) -> String {
    // Unreadable, not JSON, or nested past the parser's depth: no key here.
    guard let data = try? Data(contentsOf: path), let parsed = parseJSON(data) as? JSONObject else { return "" }
    // Only the subscription's own provider ids: a custom gateway named like
    // "opencode-local" holds a key for somewhere else, never to be sent here.
    // An entry is an {type, key} object, or the key as a plain string. A pi
    // `$VAR` or `!command` entry is resolved by pi alone, never sent.
    for provider in PROVIDERS where parsed.keys.contains(provider) {
        var entry = parsed[provider]
        if let object = entry as? JSONObject { entry = object["key"] }
        if let key = (entry as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty,
           !key.hasPrefix("!"), !key.hasPrefix("$") {
            return key
        }
    }
    return ""
}

private func piAgentDir() -> URL {
    if let configured = Env.get("PI_CODING_AGENT_DIR") { return Paths.expand(configured) }
    return Paths.home.appendingPathComponent(".pi/agent")
}

/// The active credentials opencode V2 keeps in its database: Go keys, and
/// the Console session it signs the opencode integration in with.
//
// OpenCode.credentialKey(_:) gives one key per integration; this reads every
// active row of both, Go first and newest first, and the Console OAuth
// session with its workspace, as upstream does.
private func readStoreCredentials(_ db: URL) -> ([String], Credential?) {
    var keys: [String] = []
    var console: Credential?
    guard Paths.isFile(db),
          let rows = ReadOnlyDB.query(db, "SELECT integration_id, value FROM credential WHERE active = 1 AND integration_id IN ('opencode-go', 'opencode')"
              + " ORDER BY integration_id = 'opencode-go' DESC, time_updated DESC") else { return (keys, console) }
    for row in rows {
        // Not JSON, or nested past the parser's depth: skip this row alone.
        guard let text = row[1] as? String, let value = parseJSON(Data(text.utf8)) as? JSONObject else { continue }
        let type = value["type"] as? String
        let key = Py.textOr(value["key"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let access = Py.textOr(value["access"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if type == "key" && !key.isEmpty {
            keys.append(key)
        } else if type == "oauth" && console == nil && !access.isEmpty {
            // Console traffic is scoped to a workspace, and a wrong one is a hard
            // 403, so the header only goes out when the id is there.
            let org = Py.textOr((value["metadata"] as? JSONObject)?["orgID"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let expires = number(value["expires"])
            let expired = 0 < expires && Double(expires) <= Date().timeIntervalSince1970 * 1000
            console = Credential(token: access, url: API_BASE_URL + CONSOLE_USAGE_PATH, headers: org.isEmpty ? [:] : [CONSOLE_ORG_HEADER: org], expired: expired)
        }
    }
    return (keys, console)
}

private func credentialCandidates() -> [Credential] {
    // An explicit key wins, then opencode's own credential stores, then pi's:
    // pi drives the same Zen subscription and records it under the same
    // provider ids, so a machine that codes through pi never signs the
    // opencode CLI in. The Console session is the implicit one, so it comes
    // last. Which one the endpoint accepts isn't knowable from here, so a
    // refused one only hands over to the next.
    let (storeKeys, console) = readStoreCredentials(OpenCode.db)
    var tokens = ["OPENCODE_API_KEY", "OPENCODE_GO_API_KEY"].map { (ProcessInfo.processInfo.environment[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    tokens += storeKeys
    tokens.append(opencodeAuthKey(OpenCode.authFile))
    tokens.append(opencodeAuthKey(piAgentDir().appendingPathComponent("auth.json")))
    tokens.append(opencodeAuthKey(Paths.home.appendingPathComponent(".omp/agent/auth.json")))
    var candidates: [Credential] = []
    for token in tokens where !token.isEmpty && !candidates.contains(where: { $0.token == token }) {
        candidates.append(Credential(token: token, url: API_BASE_URL + USAGE_PATH))
    }
    if let console { candidates.append(console) }
    return candidates
}

private func resetFromSeconds(_ value: Any?) -> String {
    let seconds = number(value)
    // Further out than a date goes: no reset time to show.
    guard seconds > 0, seconds < 250_000_000_000 else { return "" }
    return ISOTime.string(Date().addingTimeInterval(Double(seconds)))
}

private func isoReset(_ value: Any?) -> String {
    // Only an ISO time is a reset time; an epoch, a list or garbage is none.
    guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
          ISOTime.parse(text, assumeUTC: true) != nil, !text.allSatisfy({ $0.isNumber }) else { return "" }
    return text
}

// The live endpoint nests the windows under "usage" with "percent" and
// "resetsAt"; another deployment spells them "<window>Usage" with
// "usagePercent" and "resetInSec". Both are read, so the collector doesn't
// depend on which one answers.
func opencodeParseUsage(_ payload: JSONObject) -> [JSONObject] {
    let usage = payload["usage"] as? JSONObject ?? payload
    var limits: [JSONObject] = []
    for (name, label) in [("rolling", "Rolling (5h)"), ("weekly", "Weekly (7-day)"), ("monthly", "Monthly")] {
        guard let window = usage[name] as? JSONObject ?? payload[name + "Usage"] as? JSONObject else { continue }
        var percent = fraction(window.keys.contains("percent") ? window["percent"] : window["usagePercent"])
        if percent < 0 { continue }
        // A rate-limited window is spent until it resets, whatever it reads.
        if Py.textOr(window["status"]) == "rate-limited" { percent = 1.0 }
        let iso = isoReset(window["resetsAt"])
        limits.append(["label": label, "percent": max(0, min(1, percent)), "resetsAt": iso.isEmpty ? resetFromSeconds(window["resetInSec"]) : iso])
    }
    return limits
}

private struct OpenCodeProbe {
    var ok = false
    var limits: [JSONObject] = []
    var helpText = ""
    var transport = false
    var refused = false
    var noPlan = false
}

private func probeLimits(_ credential: Credential) async -> OpenCodeProbe {
    var headers = [
        "Authorization": "Bearer " + credential.token,
        "Accept": "application/json",
        // Cloudflare answers a default client signature with a 1010 before the
        // request reaches the API, so identify the collector instead.
        "User-Agent": "agentbar-agent-usage-opencode/1.0",
    ]
    headers.merge(credential.headers) { _, new in new }
    var payload: Any?
    do throws(HttpError) {
        payload = try await HTTP.json(HTTP.request(credential.url, headers: headers), timeout: 10)
    } catch {
        if error.transport {
            return OpenCodeProbe(helpText: "Couldn't reach OpenCode's usage endpoint. Retrying shortly. Local OpenCode stats are still shown.", transport: true)
        }
        // A refused credential may just be the wrong one for this account, so
        // the next way in still gets its turn.
        if error.status == 401 {
            return OpenCodeProbe(helpText: "OpenCode rejected the saved key. Reconnect OpenCode Go with /connect in the TUI, or set OPENCODE_API_KEY.", refused: true)
        }
        // A key without a Go plan behind it: Zen pay-as-you-go has no meters,
        // which is no trouble at all.
        if error.status == 403 { return OpenCodeProbe(noPlan: true) }
        if error.status != 0 {
            return OpenCodeProbe(helpText: "OpenCode's usage endpoint returned status \(error.status). Local OpenCode stats are still shown.")
        }
        payload = nil
    }
    guard let body = payload as? JSONObject, !body.isEmpty else {
        return OpenCodeProbe(helpText: "OpenCode's usage endpoint returned no data. Local OpenCode stats are still shown.")
    }
    let limits = opencodeParseUsage(body)
    if limits.isEmpty {
        return OpenCodeProbe(helpText: "OpenCode's usage endpoint returned no quota windows. Local OpenCode stats are still shown.")
    }
    return OpenCodeProbe(ok: true, limits: limits)
}

private struct OpenCodeLimits {
    var limits: [JSONObject] = []
    var tierLabel = ""
    var usageStatusText = ""
    var authHelpText = ""
    var retryAdvised = false
    var stale = false
    var fetchedAtMs: Int64 = 0
    var signedIn = false
}

private func collectLimits(_ force: Bool) async -> OpenCodeLimits {
    var result = OpenCodeLimits()
    // No key at all is a Zen user paying as they go, or someone who only runs
    // opencode locally: local stats stand alone, with nothing to fix.
    let candidates = credentialCandidates()
    if candidates.isEmpty { return result }
    result.signedIn = true

    // Limits only ever show for a Go plan, so a tier follows them.
    func answer(_ limits: [JSONObject], _ fetchedAt: Int64, _ stale: Bool) -> OpenCodeLimits {
        // Stale says limits were kept past a failed check, so none kept is none stale.
        result.limits = limits
        result.tierLabel = limits.isEmpty ? "" : "Go"
        result.stale = stale && !limits.isEmpty
        result.fetchedAtMs = limits.isEmpty ? 0 : fetchedAt
        return result
    }

    var refused: (probe: OpenCodeProbe, fallback: [JSONObject], fetchedAt: Int64, expired: Bool)?
    var noPlan = false
    for candidate in candidates {
        let cache = LimitsCache(AGENT_ID, candidate.token)
        let fallback = cache.limits, fetchedAt = cache.fetchedAt

        // A key already known to have no Go plan isn't asked again for a while.
        if isJSONBool(cache.data["noPlan"]) && (cache.data["noPlan"] as! NSNumber).boolValue && !force
            && cache.youngerThan(NO_PLAN_RECHECK_SECONDS) {
            noPlan = true
            continue
        }

        // A recent answer stands in for a probe; --force skips the wait.
        if cache.fresh(force) { return answer(fallback, fetchedAt, false) }

        let probe = await probeLimits(candidate)
        if probe.ok { return answer(probe.limits, cache.save(probe.limits, onlyIfNewer: true), false) }

        if probe.noPlan {
            // The windows of a plan that's gone mean nothing now, so they go too.
            cache.save([], onlyIfNewer: true, extra: ["noPlan": true])
            noPlan = true
            continue
        }

        if probe.refused {
            // Keep the first refusal that still has open windows, so a later
            // credential without a cache can't blank them. A lapsed Console
            // session is what to fix, whichever refusal is kept.
            let expired = candidate.expired || (refused?.expired ?? false)
            if refused == nil || (refused!.fallback.isEmpty && !fallback.isEmpty) {
                refused = (probe, fallback, fetchedAt, expired)
            } else {
                refused!.expired = expired
            }
            continue
        }

        // Last good numbers, marked stale, beat an empty limits section while
        // the probe is down. A key that already said it has no plan makes an
        // outage on another one no news.
        result.retryAdvised = probe.transport
        _ = answer(fallback, fetchedAt, true)
        if !fallback.isEmpty {
            result.authHelpText = probe.helpText
        } else if !noPlan {
            result.usageStatusText = Status.limitsUnavailable(AGENT_NAME)
            result.authHelpText = probe.helpText
        }
        return result
    }

    // A working key without a Go plan is the answer: the other ways in only
    // failed to say the same.
    if noPlan { return result }

    // Every way in was refused: an account problem, not an outage. Keep any
    // still-open numbers, but say a new sign-in is needed.
    guard let refused else { return result }
    _ = answer(refused.fallback, refused.fetchedAt, true)
    result.usageStatusText = Status.signInExpired
    result.authHelpText = refused.expired ? CONSOLE_EXPIRED_HELP : refused.probe.helpText
    return result
}

public struct OpenCodeCollector: Collector {
    public let id = AGENT_ID
    public let name = AGENT_NAME
    public init() {}

    static func runLocalScans() -> (JSONObject, Bool) {
        // pi and omp can spend the subscription without opencode's CLI ever
        // running, so its own database cannot be the only source. A
        // subscription burned entirely through opencode leaves no pi session
        // files, but opencode records the same per message in its own database.
        let stats = Stats()
        let (piRows, piComplete) = Pi.scan(pattern: #""provider"\s*:\s*"opencode(-go)?""#, accept: billedHere)
        let (dbRows, dbComplete) = OpenCode.scan(providers: PROVIDERS, accept: billedHere)
        for row in piRows + dbRows { stats.addRow(row, model: opencodeModelName(row.model)) }
        return (stats.snapshot(), piComplete && dbComplete)
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        // --force rescans everything and rewrites the cache. --limits-only
        // only needs the limits probe fresh, so it may reuse a scan for far
        // longer than a normal run, whose short window exists purely to dedup
        // concurrent collector runs. The digest covers every data path the
        // scan reads: the opencode DB and the pi/omp session roots.
        let sources = [OpenCode.db.path] + Pi.sessionRoots().map(\.path)
        let (stats, _) = cachedScan(AGENT_ID, sources: sources, maxAge: options.scanMaxAge, Self.runLocalScans)
        let limits = await collectLimits(options.force)

        // Nobody uses OpenCode here: no usage and no credential leave a record
        // the panel skips.
        var record = baseRecord(AGENT_ID, AGENT_NAME, [
            "ready": number(stats["totalPrompts"]) > 0 || !limits.limits.isEmpty || limits.signedIn,
            // A sign-in with no sessions here has no local stats to show.
            "hasLocalStats": number(stats["totalSessions"]) > 0 || number(stats["totalPrompts"]) > 0 || !obj(stats["modelUsage"]).isEmpty,
            "tierLabel": limits.tierLabel,
            "usageStatusText": limits.usageStatusText,
            "authHelpText": limits.authHelpText,
            "limits": limits.limits,
            "limitsStale": limits.stale,
            "limitsFetchedAt": limits.fetchedAtMs,
        ])
        record.merge(stats) { _, new in new }
        if limits.retryAdvised { record["retryAdvised"] = true }
        return record
    }
}
