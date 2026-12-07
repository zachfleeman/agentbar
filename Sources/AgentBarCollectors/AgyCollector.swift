import Foundation
import AgentBarCore

// Collect Google Antigravity usage into one display-ready JSON record
//.
//
// The id is agy, the name the default-agent tooling knows the CLI by, so the
// record and the default agent agree on which agent this is.
//
// Local stats come from Antigravity's history log, conversation summaries, and
// conversation transcripts under ~/.gemini/antigravity-cli/, and from the
// Antigravity answers pi, omp, OpenClaw, and opencode's Antigravity plugin
// recorded; no other collector counts those. When the `agy` CLI is installed
// and signed in, limits come from `agy -p /usage --output-format json` so the
// official CLI handles auth, token refresh, and Google's API itself. For omp,
// pi, or opencode sign-ins (or when `agy` is absent), the plan and limits come
// from the Google Cloud Code API (v1internal:loadCodeAssist,
// v1internal:retrieveUserQuotaSummary, and v1internal:retrieveUserQuota when
// the summary omits Gemini), with a lapsed omp sign-in asked through
// `omp usage`. Credential stores are only ever read.
//
// macOS: agy keeps its sign-in in the login Keychain (generic password,
// service `gemini`, account `antigravity`; Linux: Secret Service with the
// same attributes), written by go-keyring, which stores the JSON as
// `go-keyring-base64:<base64>`. Without a Keychain item, agy keeps the same
// sign-in in a file of its own.

private let AGENT_ID = "agy"
// The panel names the subscription, as it does Claude and Grok; Antigravity is
// the harness that codes on it.
private let AGENT_NAME = "Gemini"
private let AUTH_HELP = "Run `agy` to sign in, or sign in to Antigravity in omp, pi, or opencode."
// How each source of a sign-in is named when it needs attention.
private let SOURCE_NAMES = ["agy": "`agy`", "omp": "omp", "pi": "pi", "opencode": "opencode"]
private let DEFAULT_CLOUD_CODE_URL = "https://daily-cloudcode-pa.googleapis.com"

private func appRoot() -> URL {
    if let dir = ProcessInfo.processInfo.environment["AGY_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir) }
    return Paths.home.appendingPathComponent(".gemini/antigravity-cli")
}

// Times on disk are untrusted: a boolean, an epoch at or below zero, one too
// large for a date, NaN, or text that isn't ISO is no time at all, and the
// row it dates stays undated rather than taking the record down.
func agyParseTime(_ value: Any?) -> Date? {
    if value == nil || value is NSNull || isJSONBool(value) { return nil }
    if let s = value as? String, s.isEmpty { return nil }
    let parsed: Date?
    if let n = jsonNumber(value) ?? (value as? String).flatMap({ s in s.allSatisfy { $0.isASCII && $0.isNumber } ? Double(s) : nil }) {
        guard n > 0, n.isFinite else { return nil }
        let seconds = n > 1e12 ? n / 1000 : n
        guard seconds < 253_402_300_800 else { return nil }
        parsed = Date(timeIntervalSince1970: seconds)
    } else {
        parsed = ISOTime.parse(Py.str(value), assumeUTC: true)
    }
    // Go's zero time and Unix epoch 0 mark an unset timestamp, not dated activity.
    guard let parsed, parsed.timeIntervalSince1970 > 0 else { return nil }
    return parsed
}

private func agyLocalDay(_ value: Any?) -> String {
    guard let parsed = agyParseTime(value) else { return "" }
    // No agent wrote a row before 2000 or after 2100: a time out there is a
    // damaged stamp (a stray 1 reads as 1970), not activity to date.
    let year = Calendar.current.component(.year, from: parsed)
    return (2000...2100).contains(year) ? Day.string(parsed) : ""
}

/// One sign-in to Antigravity: agy's own or a harness's.
struct AgyLogin: Equatable {
    var source: String
    var accessToken: String
    var expiresAt: Double
    var refresh: String
    var authMethod = "consumer"
    var email: String
    var tier = ""
}

private func emailOf(_ idToken: Any?) -> String { Py.textOr(JWT.claims(idToken as? String)["email"]) }

/// The Keychain service agy's sign-in lives under. AGENTBAR_AGY_KEYCHAIN_SERVICE
/// moves it, so tests never read this account's login Keychain.
private var keychainService: String { Env.get("AGENTBAR_AGY_KEYCHAIN_SERVICE") ?? "gemini" }

/// go-keyring's macOS encodings of a stored secret.
private func decodeKeyring(_ raw: String) -> Data? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("go-keyring-base64:") { return Data(base64Encoded: String(text.dropFirst("go-keyring-base64:".count))) }
    if text.hasPrefix("go-keyring-encoded:") {
        let hex = Array(text.dropFirst("go-keyring-encoded:".count).utf8)
        guard hex.count % 2 == 0 else { return nil }
        var out = Data()
        var i = 0
        while i < hex.count {
            guard let byte = UInt8(String(decoding: hex[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }
    return Data(text.utf8)
}

// The sign-in agy keeps in the Keychain: its access token, when that lapses,
// whether a refresh token stands behind it, and which kind of account it is.
// Without a Keychain item, agy keeps the same sign-in in a file of its own.
func agyLogin() -> AgyLogin? {
    var data: JSONObject?
    if let secret = Keychain.password(service: keychainService, account: "antigravity"), let decoded = decodeKeyring(secret) {
        data = parseJSON(decoded) as? JSONObject
    }
    if data == nil {
        let file = readJSON(appRoot().appendingPathComponent("antigravity-oauth-token"))
        data = file.isEmpty ? nil : file
    }
    guard let data else { return nil }
    let token = data["token"] as? JSONObject ?? [:]
    let expires = agyParseTime(Py.truthy(token["expiry"]) ? token["expiry"] : data["expiry"])
    let rawTier = Py.textOr(data["user_tier"]).trimmingCharacters(in: .whitespacesAndNewlines)
    let email = Py.textOr(data["id_token_email"])
    return AgyLogin(
        source: "agy",
        accessToken: Py.textOr(Py.truthy(token["access_token"]) ? token["access_token"] : data["access_token"]),
        expiresAt: expires?.timeIntervalSince1970 ?? 0,
        refresh: Py.textOr(Py.truthy(token["refresh_token"]) ? token["refresh_token"] : data["refresh_token"]),
        authMethod: Py.truthy(data["auth_method"]) ? Py.str(data["auth_method"]) : "consumer",
        email: email.isEmpty ? emailOf(data["id_token"]) : email,
        tier: rawTier.isEmpty ? "" : normalizeTierLabel(rawTier)
    )
}

// omp, pi, and opencode's Antigravity plugin sign in with the same Google
// client agy uses, so the access tokens they keep reach the same plan and
// quota. Each refreshes its own token while it runs; these are only ever
// read, never refreshed or written back.
private func harnessLogin(_ source: String, _ raw: Any?) -> AgyLogin? {
    guard let data = raw as? JSONObject else { return nil }
    let type = data.keys.contains("type") ? data["type"] : "oauth"
    guard type as? String == "oauth", let access = data["access"] as? String, !access.isEmpty else { return nil }
    return AgyLogin(source: source, accessToken: access, expiresAt: agyParseTime(data["expires"])?.timeIntervalSince1970 ?? 0,
                    refresh: Py.textOr(data["refresh"]), email: Py.textOr(data["email"]))
}

private func ompLogins() -> [AgyLogin] {
    let database = Paths.home.appendingPathComponent(".omp/agent/agent.db")
    guard Paths.isFile(database),
          let rows = ReadOnlyDB.query(database, "SELECT data FROM auth_credentials WHERE provider = 'google-antigravity' "
              + "AND credential_type = 'oauth' AND disabled_cause IS NULL") else { return [] }
    return rows.compactMap { row in
        guard let text = row[0] as? String else { return nil }
        return harnessLogin("omp", parseJSON(Data(text.utf8)))
    }
}

private func piAgentDir() -> URL {
    if let dir = ProcessInfo.processInfo.environment["PI_CODING_AGENT_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir) }
    return Paths.home.appendingPathComponent(".pi/agent")
}

private func piLogins() -> [AgyLogin] {
    harnessLogin("pi", readJSON(piAgentDir().appendingPathComponent("auth.json"))["google-antigravity"]).map { [$0] } ?? []
}

// opencode files the Antigravity plugin's sign-in under its "google"
// provider, which other Google sign-ins share, so it only counts alongside
// the plugin's own accounts file.
private func opencodeLogins() -> [AgyLogin] {
    guard Paths.isFile(Paths.xdgConfigHome.appendingPathComponent("opencode/antigravity-accounts.json")) else { return [] }
    return harnessLogin("opencode", readJSON(OpenCode.authFile)["google"]).map { [$0] } ?? []
}

private func logins() -> [AgyLogin] {
    (agyLogin().map { [$0] } ?? []) + ompLogins() + piLogins() + opencodeLogins()
}

// Which Google account a sign-in belongs to, so the limits kept for it are
// its own: the email when the sign-in names one, otherwise its refresh token,
// which outlives the access tokens it mints. Only a digest of either names
// the cache file.
private func limitsCache(_ entry: AgyLogin?) -> LimitsCache? {
    guard let entry else { return nil }
    let identity = [entry.email, entry.refresh, entry.accessToken].first { !$0.isEmpty } ?? ""
    return identity.isEmpty ? nil : LimitsCache(AGENT_ID, identity)
}

private func tokenFresh(_ entry: AgyLogin, _ now: Double) -> Bool {
    !entry.accessToken.isEmpty && (entry.expiresAt == 0 || entry.expiresAt > now)
}

func normalizeTierLabel(_ name: String, _ tierID: String = "") -> String {
    for word in ["ultra", "pro", "free"] where tierID.lowercased().contains(word) || name.lowercased().contains(word) {
        return word.capitalized
    }
    if name.lowercased().hasPrefix("google ai ") { return String(name.dropFirst(10)).trimmingCharacters(in: .whitespaces) }
    if !name.isEmpty { return name }
    let base = tierID.replacingOccurrences(of: "-tier", with: "")
    return base.prefix(1).uppercased() + base.dropFirst().lowercased()
}

// A paid tier names the plan; without one, the current tier does.
private func extractTier(_ data: Any?) -> String {
    guard let data = data as? JSONObject else { return "" }
    for key in ["paidTier", "currentTier"] {
        guard let tier = data[key] as? JSONObject else { continue }
        let name = Py.textOr(tier["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tierID = Py.textOr(tier["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty || !tierID.isEmpty { return normalizeTierLabel(name, tierID) }
    }
    return ""
}

// How much of a bucket is spent, or nil when its fraction isn't a number.
// A bucket's remainder is either a fraction or an amount, which gives no
// share of the whole to show unless it's zero, and either arrives even when
// it is zero. Proto3 JSON leaves zero values out of answers without that
// choice, so a bucket with a reset time and neither has none left: fully
// spent. A disabled bucket counts against nothing.
private func used(_ bucket: JSONObject) -> Double? {
    if isJSONBool(bucket["disabled"]) && (bucket["disabled"] as! NSNumber).boolValue { return nil }
    let remaining = Py.either(bucket, "remainingFraction", "remaining_fraction")
    let amount = Py.either(bucket, "remainingAmount", "remaining_amount")
    if remaining == nil, let amount {
        let zero = (!isJSONBool(amount) && jsonNumber(amount) == 0) || amount as? String == "0"
        return zero ? 1.0 : nil
    }
    if remaining == nil && !resetOf(bucket).isEmpty { return 1.0 }
    guard let fraction = Py.float(remaining), fraction.isFinite else { return nil }
    return (max(0, min(1, 1 - fraction)) * 10000).rounded() / 10000
}

private func resetOf(_ bucket: JSONObject) -> String {
    let raw = Py.truthy(bucket["resetTime"]) ? bucket["resetTime"] : bucket["reset_time"]
    return agyParseTime(raw).map(ISOTime.string) ?? ""
}

// The quota summary is asked for the project the plan's answer names, as agy
// and omp ask it, its id given as a string or as {id}; an answer naming none
// leaves the body empty.
private func projectBody(_ data: Any?) -> JSONObject {
    var project = (data as? JSONObject)?["cloudaicompanionProject"]
    if let p = project as? JSONObject { project = p["id"] }
    guard let id = (project as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return [:] }
    return ["project": id]
}

// Whether an answer's `key` is a list, or not there at all.
private func listed(_ data: JSONObject, _ key: String) -> Bool {
    data[key] == nil || data[key] is NSNull || data[key] is [Any]
}

// The Gemini group's 5-hour and weekly buckets are the plan's own limits; the
// other groups (Claude and GPT models) are scoped allowances, shown once
// they have been touched. An answer that lists its buckets without groups
// lists the Gemini ones. One without a Gemini group never lets those other
// groups stand in for Gemini — collectLimits falls back to retrieveUserQuota
// for Gemini's own 5-hour bucket. An answer of another shape (not an object,
// an error, groups or the Gemini buckets that aren't a list) is nil, a failed
// check rather than a plan without quotas; another group's buckets of the
// wrong shape skip that group.
func agyExtractLimits(_ raw: Any?) -> [JSONObject]? {
    guard let data = raw as? JSONObject, data["error"] == nil, listed(data, "groups"), listed(data, "buckets") else { return nil }
    var groups = arr(data["groups"]).compactMap { $0 as? JSONObject }
    if groups.isEmpty && Py.truthy(data["buckets"]) { groups = [["displayName": "Gemini", "buckets": data["buckets"]!]] }
    if groups.isEmpty { return [] }
    func groupName(_ g: JSONObject) -> String { Py.textOr(Py.truthy(g["displayName"]) ? g["displayName"] : g["name"]) }
    let geminiIndex = groups.firstIndex { groupName($0).lowercased().contains("gemini") }
    if let i = geminiIndex, !listed(groups[i], "buckets") { return nil }

    var limits: [JSONObject] = []
    var session: JSONObject?, weekly: JSONObject?
    for case let bucket as JSONObject in arr(geminiIndex.map { groups[$0]["buckets"] } ?? nil) where used(bucket) != nil {
        let window = Py.textOr(bucket["window"]).lowercased()
        let bucketID = Py.textOr(Py.truthy(bucket["bucketId"]) ? bucket["bucketId"] : bucket["id"]).lowercased()
        let name = Py.textOr(Py.truthy(bucket["displayName"]) ? bucket["displayName"] : bucket["name"]).lowercased()
        if window == "5h" || bucketID.contains("5h") || name.contains("five") {
            session = bucket
        } else if window == "weekly" || bucketID.contains("weekly") || name.contains("week") {
            weekly = bucket
        }
    }
    if let session { limits.append(["label": "Session (5-hour)", "title": "Session", "percent": used(session)!, "resetsAt": resetOf(session)]) }
    if let weekly { limits.append(["label": "Weekly (7-day)", "title": "Weekly", "percent": used(weekly)!, "resetsAt": resetOf(weekly)]) }

    for (i, group) in groups.enumerated() where i != geminiIndex {
        let name = groupName(group).trimmingCharacters(in: .whitespacesAndNewlines)
        let short = name.lowercased().contains("claude") ? "Claude/GPT" : (name.isEmpty ? "3P" : name)
        for case let bucket as JSONObject in (group["buckets"] as? [Any] ?? []) {
            guard let percent = used(bucket), percent > 0 else { continue }
            let title = "\(short) \(Py.textOr(bucket["window"]).lowercased().contains("week") ? "Weekly" : "Session")"
            limits.append(["label": title, "title": title, "percent": percent, "resetsAt": resetOf(bucket)])
        }
    }
    return limits
}

// When retrieveUserQuotaSummary omits Gemini, retrieveUserQuota still reports
// every model's 5-hour bucket. Pick the fullest Gemini bucket — the most
// constrained one when models don't share a pool — and drop the rolling now+5h
// reset Google sends on untouched (0% used) buckets.
private func extractModelLimits(_ raw: Any?) -> [JSONObject]? {
    guard let data = raw as? JSONObject, data["error"] == nil, listed(data, "buckets") else { return nil }
    var bestPct: Double?
    var bestReset: Date?
    for case let bucket as JSONObject in arr(data["buckets"]) {
        var model = Py.textOr(Py.truthy(bucket["modelId"]) ? bucket["modelId"] : bucket["model_id"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if model.hasPrefix("models/") { model = String(model.dropFirst(7)) }
        guard model.hasPrefix("gemini"), let pct = used(bucket) else { continue }
        let reset = pct > 0 ? agyParseTime(Py.truthy(bucket["resetTime"]) ? bucket["resetTime"] : bucket["reset_time"]) : nil
        if bestPct == nil || pct > bestPct! || (pct == bestPct! && reset != nil && (bestReset == nil || reset! < bestReset!)) {
            bestPct = pct
            bestReset = reset
        }
    }
    guard let bestPct else { return [] }
    return [["label": "Session (5-hour)", "title": "Session", "percent": bestPct, "resetsAt": bestReset.map(ISOTime.string) ?? ""]]
}

// The bearer token goes wherever CLOUD_CODE_URL points, so a destination
// named there is taken only over https, and anything else is Google's own.
/// A Cloud Code request that brought back no usable answer: a refusal's
/// status, a connection that failed, or (neither) an unreadable answer.
private struct QuotaFailure: Error {
    var status = 0
    var transport = false
}

private func post(_ endpoint: String, _ token: String, _ body: JSONObject = [:]) async throws(QuotaFailure) -> Any {
    var base = Env.get("CLOUD_CODE_URL") ?? DEFAULT_CLOUD_CODE_URL
    while base.hasSuffix("/") { base.removeLast() }
    if !base.hasPrefix("https://") { base = DEFAULT_CLOUD_CODE_URL }
    let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
    let request = HTTP.request("\(base)/v1internal:\(endpoint)", method: "POST", headers: [
        "Authorization": "Bearer \(token)", "Content-Type": "application/json", "User-Agent": "antigravity",
    ], body: payload)
    do throws(HttpError) {
        return try await HTTP.json(request, timeout: 8)
    } catch {
        throw QuotaFailure(status: error.status, transport: error.transport)
    }
}

// Ask agy's own headless /usage command so the official CLI handles auth,
// token refresh, and Google's API itself without calling private endpoints
// directly with agy's OAuth token.
private func agyUsage(_ agyBin: String) -> ([JSONObject]?, String) {
    let authPrompt = "authentication required."
    // Even with stdin closed, agy opens a browser if it needs to sign in (on
    // macOS through `open`, on Linux `xdg-open`). Suppress the opener only for
    // this probe; the Keychain stays reachable.
    let noBrowser = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-agy-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: noBrowser) }
    do {
        try FileManager.default.createDirectory(at: noBrowser, withIntermediateDirectories: true)
        for opener in ["open", "xdg-open"] {
            try FileManager.default.createSymbolicLink(atPath: noBrowser.appendingPathComponent(opener).path, withDestinationPath: "/usr/bin/true")
        }
    } catch { return (nil, "error") }
    var env = Shell.environment
    env["PATH"] = noBrowser.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
    guard let proc = Shell.run(agyBin, ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"], timeout: 20, env: env) else {
        return (nil, "error")
    }
    let output = (proc.out + proc.err).lowercased()
    if proc.timedOut { return (nil, output.contains(authPrompt) ? "auth" : "transport") }
    if output.contains(authPrompt) { return (nil, "auth") }
    let trimmed = proc.out.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let payload = parseJSON(Data(proc.out.utf8)) as? JSONObject else { return (nil, "error") }
    let status = Py.textOr(payload["status"]).uppercased()
    if proc.status != 0 || (!status.isEmpty && status != "SUCCESS") {
        let err = "\(Py.textOr(payload["error"])) \(Py.textOr(payload["response"])) \(proc.err)".lowercased()
        if ["auth", "login", "sign in", "sign-in", "unauthenticated", "unauthorized", "401", "403"].contains(where: err.contains) {
            return (nil, "auth")
        }
        if ["timeout", "timed out", "connection", "dial", "lookup", "dns", "network", "unreachable", "eof"].contains(where: err.contains) {
            return (nil, "transport")
        }
        return (nil, "error")
    }
    guard let data = (payload["command"] as? JSONObject)?["data"] as? JSONObject else { return (nil, "error") }
    guard let limits = agyExtractLimits(data) else { return (nil, "error") }
    return (limits, "")
}

private func keptTier(_ entry: AgyLogin) -> String { Py.textOr(limitsCache(entry)?.data["tierLabel"]) }

private func lapsedHelp(_ entry: AgyLogin, _ kept: Bool) -> String {
    let name = SOURCE_NAMES[entry.source] ?? entry.source
    let shown = kept ? " — showing the last known limits." : "."
    if !entry.refresh.isEmpty {
        return "The Antigravity access token \(name) keeps has lapsed\(shown) Start \(name) to refresh it; signing in again is not needed."
    }
    return "The Antigravity sign-in \(name) keeps expired\(shown) Start \(name) to sign in again."
}

private func refusedHelp(_ entry: AgyLogin) -> String {
    let name = SOURCE_NAMES[entry.source] ?? entry.source
    return "Google refused the Antigravity sign-in \(name) keeps. Start \(name) to sign in again."
}

private struct AgyLimits {
    var limits: [JSONObject] = []
    var tierLabel = ""
    var accountName = ""
    var usageStatusText = ""
    var authHelpText = ""
    var live = false
    var fetchedAtMs: Int64 = 0
    var retryAdvised = false
}

// The plan and limits, asked of Google with one sign-in after another until
// one answers. Each account keeps its own last good answer, which stands in,
// marked stale, when its check fails.
private func collectLimits(_ entries: [AgyLogin], _ force: Bool) async -> AgyLimits {
    var result = AgyLimits()
    let now = Date().timeIntervalSince1970
    // Each harness refreshes its own token while it runs, so the one lapsing
    // last was refreshed most recently. A token of unknown expiry comes after
    // those, since only Google can say whether it still holds, and a lapsed
    // one last.
    let ordered = entries.enumerated().sorted { a, b in
        let ka = (tokenFresh(a.element, now) ? 0 : 1, -a.element.expiresAt), kb = (tokenFresh(b.element, now) ? 0 : 1, -b.element.expiresAt)
        return ka != kb ? ka < kb : a.offset < b.offset
    }.map(\.element)
    var fresh = ordered.filter { tokenFresh($0, now) }
    let agyBin = entries.contains { $0.source == "agy" } ? Shell.which("agy") : nil
    let agyEntries = agyBin != nil ? ordered.filter { $0.source == "agy" } : []
    let withToken = ordered.filter { !$0.accessToken.isEmpty }
    let lead = (!fresh.isEmpty ? fresh : !agyEntries.isEmpty ? agyEntries : !withToken.isEmpty ? withToken : ordered).first
    let omp = entries.contains { $0.source == "omp" } ? Shell.which("omp") : nil
    let ompEntries = omp != nil ? ordered.filter { $0.source == "omp" } : []

    func keep(_ entry: AgyLogin?) {
        // A window kept from an earlier check whose reset has passed is back to
        // untouched, not unknown, so it reads zero until Google names the next
        // reset.
        let cache = limitsCache(entry)
        result.accountName = entry?.email ?? ""
        if let cache {
            result.limits = cache.limits
            result.tierLabel = Py.textOr(cache.data["tierLabel"])
            result.fetchedAtMs = cache.fetchedAt
        } else {
            result.limits = []
            result.tierLabel = ""
            result.fetchedAtMs = 0
        }
    }

    func answered(_ entry: AgyLogin, _ tier: String, _ limits: [JSONObject]) -> AgyLimits {
        // A plan with no quota windows to report is healthy, with no meters.
        let fetched = limitsCache(entry)?.save(limits, extra: ["tierLabel": tier]) ?? nowMs()
        result.limits = limits
        result.tierLabel = tier
        result.accountName = entry.email
        result.live = true
        result.fetchedAtMs = fetched
        return result
    }

    keep(lead)
    guard let lead, !(lead.accessToken.isEmpty && agyEntries.isEmpty) else {
        result.usageStatusText = Status.waitingForAuth
        result.authHelpText = AUTH_HELP
        return result
    }

    // A panel that is opened and shut repeatedly must not turn into a request
    // per flick; --force is a person asking for fresh numbers.
    if !force {
        for entry in fresh + (agyEntries + ompEntries).filter({ !fresh.contains($0) }) {
            // An answer with no windows is an answer too: a plan without quotas.
            if let cache = limitsCache(entry), cache.fresh(force, allowEmpty: true) {
                keep(entry)
                result.live = true
                return result
            }
        }
    }

    var refused: [AgyLogin] = []
    var failure: (AgyLogin, String, Bool)?
    var agyFailure: (AgyLogin, String, Bool)?
    if let entry = agyEntries.first, let agyBin {
        let (limits, errKind) = agyUsage(agyBin)
        if let limits {
            let refreshed = agyLogin() ?? entry
            return answered(refreshed, refreshed.tier.isEmpty ? keptTier(refreshed) : refreshed.tier, limits)
        }
        if errKind == "auth" {
            refused.append(entry)
        } else if errKind == "transport" {
            agyFailure = (entry, "Couldn't reach Google's quota service. Retrying shortly.", true)
        } else {
            agyFailure = (entry, "Couldn't read usage from `agy`.", false)
        }
        // Never call Google's private API directly with agy's OAuth token when
        // the official agy binary is installed.
        fresh = fresh.filter { $0.source != "agy" }
    }
    for entry in fresh {
        do throws(QuotaFailure) {
            let assist = try await post("loadCodeAssist", entry.accessToken)
            let tier = extractTier(assist)
            let body = projectBody(assist)
            guard var limits = agyExtractLimits(try await post("retrieveUserQuotaSummary", entry.accessToken, body)) else { throw QuotaFailure() }
            if !limits.contains(where: { ["Session", "Weekly"].contains(str($0["title"])) }) {
                var fallback: [JSONObject]?
                do throws(QuotaFailure) {
                    fallback = extractModelLimits(try await post("retrieveUserQuota", entry.accessToken, body))
                } catch {
                    if [400, 404].contains(error.status) { fallback = [] } else { throw error }
                }
                guard let fallback else { throw QuotaFailure() }
                limits = fallback + limits
            }
            return answered(entry, tier, limits)
        } catch {
            // A refused sign-in gives way to the next one; any other status is
            // Google answering for every sign-in alike.
            if [401, 403].contains(error.status) {
                refused.append(entry)
                continue
            }
            if error.status != 0 {
                failure = (entry, "Google's quota service answered with status \(error.status).", false)
            } else if error.transport {
                failure = (entry, "Couldn't reach Google's quota service. Retrying shortly.", true)
            } else {
                failure = (entry, "Google's quota service sent an answer that couldn't be read.", false)
            }
            break
        }
    }

    func failed(_ info: (AgyLogin, String, Bool)) -> AgyLimits {
        keep(info.0)
        result.authHelpText = info.1
        result.retryAdvised = info.2
        if result.limits.isEmpty { result.usageStatusText = Status.limitsUnavailable(AGENT_NAME) }
        return result
    }

    if let failure { return failed(failure) }

    // No token in hand answered, but omp renews its own sign-in when asked
    // for usage.
    if let omp, !ompEntries.isEmpty, let (entry, tier, limits) = await ompAnswer(omp, ompEntries) {
        return answered(entry, tier.isEmpty ? keptTier(entry) : tier, limits)
    }

    if let agyFailure { return failed(agyFailure) }

    if let first = refused.first {
        keep(first)
        result.usageStatusText = Status.signInExpired
        result.authHelpText = refusedHelp(first)
        return result
    }

    // Every harness refreshes its token while it runs; one left to lapse can't
    // be used until that harness starts again, which needs no new sign-in
    // while a refresh token stands behind it.
    result.usageStatusText = lead.refresh.isEmpty ? Status.signInExpired : Status.limitsPaused
    result.authHelpText = lapsedHelp(lead, !result.limits.isEmpty)
    return result
}

// omp refreshes its own Antigravity sign-in when asked for usage, so its
// limits come from `omp usage` even after the token it keeps has lapsed. The
// report is folded back into the shape Google's quota summary has.
private func ompUsage(_ omp: String) -> (JSONObject, String)? {
    guard let proc = Shell.run(omp, ["usage", "--json", "--provider", "google-antigravity"], timeout: 20),
          !proc.timedOut, proc.status == 0, let root = parseJSON(proc.stdout) as? JSONObject else { return nil }
    // A report of another shape is no answer, never one without limits.
    let reports = arr(root["reports"]).compactMap { $0 as? JSONObject }.filter { $0["provider"] as? String == "google-antigravity" }
    guard let report = reports.first, listed(report, "limits") else { return nil }
    var order: [String] = []
    var groups: [String: [JSONObject]] = [:]
    var seen = Set<String>()
    for case let limit as JSONObject in arr(report["limits"]) {
        let window = limit["window"] as? JSONObject ?? [:]
        let amount = limit["amount"] as? JSONObject ?? [:]
        let label = Py.textOr(limit["label"])
        // A shared allowance is listed once per model family that draws on it.
        // An id of another shape (a list, an object) still names one window.
        let key = label + "\u{1}" + Py.str(window["id"])
        if !seen.insert(key).inserted { continue }
        guard let fraction = jsonNumber(amount["usedFraction"]) else { continue }
        if groups[label] == nil { order.append(label) }
        groups[label, default: []].append(["window": Py.textOr(window["id"]), "remainingFraction": 1.0 - fraction,
                                           "resetTime": window["resetsAt"] ?? NSNull()])
    }
    let metadata = report["metadata"] as? JSONObject ?? [:]
    let quota: JSONObject = ["groups": order.map { ["displayName": $0, "buckets": groups[$0]!] as JSONObject }]
    return (quota, Py.textOr(metadata["email"]))
}

// The sign-in `omp usage` answered for, its plan when the token omp just
// renewed can still ask Google for it, and its limits.
private func ompAnswer(_ omp: String, _ entries: [AgyLogin]) async -> (AgyLogin, String, [JSONObject])? {
    guard let (quota, email) = ompUsage(omp) else { return nil }
    var entry: AgyLogin
    if !email.isEmpty {
        let renewed = ompLogins().filter { $0.email == email }
        let known = entries.filter { $0.email == email }
        if let first = renewed.first ?? known.first {
            entry = first
        } else {
            entry = entries[0]
            entry.email = email
        }
    } else {
        // A report naming no account answers for omp's only sign-in. With
        // several, there is no telling whose it is: it is shown, and kept for
        // none of them.
        let current = ompLogins()
        let signedIn = current.isEmpty ? entries : current
        entry = signedIn[0]
        if signedIn.count != 1 {
            entry.email = ""; entry.refresh = ""; entry.accessToken = ""; entry.expiresAt = 0
        }
    }
    var tier = ""
    if tokenFresh(entry, Date().timeIntervalSince1970) {
        do throws(QuotaFailure) { tier = extractTier(try await post("loadCodeAssist", entry.accessToken)) } catch {}
    }
    return (entry, tier, agyExtractLimits(quota) ?? [])
}

// A transcript step's tokens as (input, output, cache read, cache write).
// Steps nest Gemini's counts under usage, where the prompt count includes
// the cached part and thinking sits beside the candidates; newer builds put
// input_tokens, output_tokens, cache_read_tokens and cache_write_tokens on the
// step itself. Every reader of those adds the four up, so input here excludes
// the cache reads, the way Anthropic's counts do. nil when the step reports
// no usage. A damaged count (a boolean, negative, NaN, huge) is nothing.
private func stepTokens(_ step: JSONObject) -> (Int, Int, Int, Int)? {
    let sources = ((step["usage"] as? JSONObject).map { [$0] } ?? []) + [step]
    for source in sources {
        if source.keys.contains("prompt_token_count") || source.keys.contains("candidates_token_count") {
            let prompt = number(source["prompt_token_count"])
            let cached = min(prompt, number(source["cached_content_token_count"]))
            let output = number(source["candidates_token_count"]) + number(source["thoughts_token_count"])
            return (prompt - cached, output, cached, 0)
        }
        if ["input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"].contains(where: source.keys.contains) {
            return (number(source["input_tokens"]), number(source["output_tokens"]),
                    number(source["cache_read_tokens"]), number(source["cache_write_tokens"]))
        }
    }
    return nil
}

// A model step names its model by id; a "Model Selection" step names it the
// way the picker shows it ("Gemini 3.8 Flash (High)"). Both fold to the same
// key, so a conversation's tokens don't split across two spellings.
private let MODEL_SELECTION = try! NSRegularExpression(pattern: #"Model Selection` (?:from .+? )?to (.+?)\.(?:\s|$|<)"#)

private func regexReplace(_ text: String, _ pattern: String, _ template: String) -> String {
    (try! NSRegularExpression(pattern: pattern)).stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
}

func agyModelKey(_ name: String) -> String {
    let spaced = regexReplace(name, "[()]", " ").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let key = regexReplace(regexReplace(spaced, #"[\s_]+"#, "-"), "-+", "-")
    return key.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
}

private func stepModel(_ step: JSONObject) -> String {
    for field in ["model", "model_name", "model_id"] {
        if let value = step[field] as? String, !agyModelKey(value).isEmpty { return agyModelKey(value) }
    }
    return ""
}

private func selectedModel(_ step: JSONObject) -> String {
    guard let content = step["content"] as? String, content.contains("Model Selection") else { return "" }
    guard let match = MODEL_SELECTION.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
          let r = Range(match.range(at: 1), in: content) else { return "" }
    return agyModelKey(String(content[r]))
}

private func jsonLines(_ data: Data) -> [JSONObject] {
    String(decoding: data, as: UTF8.self).split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }).compactMap {
        parseJSON(Data($0.utf8)) as? JSONObject
    }
}

private func historyEntries(_ root: URL, _ problems: inout [String]) -> [JSONObject] {
    let path = root.appendingPathComponent("history.jsonl")
    guard Paths.exists(path) else { return [] }
    guard let data = try? Data(contentsOf: path) else { problems.append("history"); return [] }
    return jsonLines(data)
}

// Each conversation in the summaries with when it last changed and, where
// agy records it, the conversation it was spawned from.
private func conversationSummaries(_ root: URL, _ problems: inout [String]) -> [(Any, Any, Any)] {
    let summaries = root.appendingPathComponent("conversation_summaries.db")
    guard Paths.isFile(summaries) else { return [] }
    guard let db = ReadOnlyDB(summaries), let info = db.rows("PRAGMA table_info(conversation_summaries)") else {
        problems.append("summaries")
        return []
    }
    defer { db.close() }
    let columns = Set(info.map { str($0[1]) })
    let parent = columns.contains("parent_conversation_id") ? "parent_conversation_id" : "NULL"
    guard let rows = db.rows("SELECT conversation_id, last_modified_time, \(parent) FROM conversation_summaries") else {
        problems.append("summaries")
        return []
    }
    return rows.map { ($0[0], $0[1], $0[2]) }
}

// OpenClaw keeps pi's transcript format, one directory per agent, beside
// pi's and omp's own trees.
private func sessionRoots() -> [URL] {
    var roots = Pi.sessionRoots()
    let openclaw = Env.get("OPENCLAW_STATE_DIR").map { URL(fileURLWithPath: $0) } ?? Paths.home.appendingPathComponent(".openclaw")
    let agents = openclaw.appendingPathComponent("agents")
    // Sorted so the scan order doesn't depend on directory order.
    roots += Py.listDir(agents).map { agents.appendingPathComponent($0) }.filter(Paths.isDir).map { $0.appendingPathComponent("sessions") }
    // An alias is scanned under one spelling, and a root inside another is
    // dropped rather than counted twice.
    return Py.canonicalRoots(roots)
}

// pi, omp, and OpenClaw answers through their google-antigravity provider.
private func piBilledHere(_ provider: String, _ model: String, _ entry: JSONObject) -> Bool { provider == "google-antigravity" }

// opencode's Antigravity plugin runs under a "google" provider, with model ids
// it prefixes with antigravity- to keep them apart from Gemini API ones.
private func opencodeBilledHere(_ provider: String, _ model: String, _ entry: JSONObject) -> Bool {
    provider.hasPrefix("google") && model.hasPrefix("antigravity-")
}

// Each answer pi, omp, OpenClaw, or opencode's Antigravity plugin recorded,
// counted once. Hermes reaches Antigravity only through plugins that run agy
// itself, so its sign-in and transcripts are agy's own.
private func harnessRows(_ problems: inout [String]) -> [UsageRow] {
    // OpenClaw's trees are read along with pi's and omp's, so a message copied
    // between any of them is still counted once.
    let (piRows, piComplete) = Pi.scan(pattern: #""provider"\s*:\s*"google-antigravity""#, roots: sessionRoots(), accept: piBilledHere)
    let (dbRows, dbComplete) = OpenCode.scan(providers: ["google"], accept: opencodeBilledHere)
    if !piComplete { problems.append("sessions") }
    if !dbComplete { problems.append("opencode") }
    return piRows + dbRows
}

// Every prompt from history.jsonl, every conversation from it and from the
// conversation summaries, and the tokens each model step in a transcript
// reports. Steps that report no usage add no tokens; steps without a usable
// date still count toward the lifetime totals. Antigravity driven from
// another harness adds each answer it recorded as a prompt, with every token
// it reports.
func agyLocalStats(_ root: URL, _ problems: inout [String]) -> JSONObject {
    let stats = Stats()

    // A subagent's conversation is part of the one that spawned it, so it
    // counts toward that conversation rather than as a session of its own.
    let summaries = conversationSummaries(root, &problems)
    var parents: [String: String] = [:]
    for (conversation, _, parent) in summaries where Py.truthy(conversation) && Py.truthy(parent) {
        parents[Py.str(conversation)] = Py.str(parent)
    }
    func sessionOf(_ value: Any) -> String {
        var conversation = Py.str(value)
        var seen = Set<String>()
        while let next = parents[conversation], !seen.contains(conversation) {
            seen.insert(conversation)
            conversation = next
        }
        return conversation
    }

    for entry in historyEntries(root, &problems) {
        let day = agyLocalDay(entry["timestamp"])
        if day.isEmpty { continue }
        let conversation = [entry["conversationId"], entry["conversation_id"], entry["sessionId"]].first { Py.truthy($0) } ?? nil
        stats.addPrompts(day: day, session: conversation.map(sessionOf))
    }

    // A conversation with no prompt in sight is a session all the same, and
    // today's when it was last touched today.
    for (conversation, modified, _) in summaries where Py.truthy(conversation) {
        stats.addPrompts(day: agyLocalDay(modified) == stats.today ? stats.today : nil, session: sessionOf(conversation), count: 0)
    }

    let brain = root.appendingPathComponent("brain")
    for conversation in Py.listDir(brain) {
        let transcript = brain.appendingPathComponent(conversation).appendingPathComponent(".system_generated/logs/transcript.jsonl")
        guard Paths.exists(transcript) else { continue }
        guard let data = try? Data(contentsOf: transcript) else { problems.append(transcript.path); continue }
        // The model a conversation runs on carries from step to step until a
        // step names another one.
        var current = ""
        for step in jsonLines(data) {
            let named = stepModel(step)
            let selected = named.isEmpty ? selectedModel(step) : named
            if !selected.isEmpty { current = selected }
            guard let (input, output, cacheRead, cacheWrite) = stepTokens(step), input + output + cacheRead + cacheWrite > 0 else { continue }
            // Tokens with no prompt, and maybe no date.
            let day = agyLocalDay(Py.truthy(step["created_at"]) ? step["created_at"] : step["timestamp"])
            stats.add(day: day.isEmpty ? nil : day, session: nil, model: current.isEmpty ? "unknown" : current,
                      input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite, prompts: 0)
        }
    }

    for row in harnessRows(&problems) {
        let key = agyModelKey(row.model)
        stats.addRow(row, model: key.isEmpty ? "unknown" : key)
    }

    var snapshot = stats.snapshot()
    snapshot["hasLocalStats"] = stats.totalPrompts > 0 || !stats.sessions.isEmpty || !stats.modelUsage.isEmpty
    return snapshot
}

public struct AgyCollector: Collector {
    public let id = AGENT_ID
    public let name = AGENT_NAME
    public init() {}

    public func collect(_ options: CollectOptions) async -> JSONObject {
        // A scan is reused for maxAge seconds, and only on the day it was made:
        // one from before midnight would count yesterday's prompts as today's.
        // One that couldn't read every source isn't kept.
        let root = appRoot()
        let sources = [root.path, OpenCode.db.path] + sessionRoots().map(\.path)
        let (stats, _) = cachedScan(AGENT_ID, sources: sources, maxAge: options.scanMaxAge) {
            var problems: [String] = []
            let stats = agyLocalStats(root, &problems)
            return (stats, problems.isEmpty)
        }

        // Nobody signed in to Antigravity here and no local history: no limits
        // and no plan, and the panel skips the record.
        let entries = logins()
        let ready = !entries.isEmpty || Py.truthy(stats["hasLocalStats"])
        let limits = ready ? await collectLimits(entries, options.force) : AgyLimits()
        var tier = limits.tierLabel
        let agy = entries.first { $0.source == "agy" }
        if tier.isEmpty, let agy, agy.authMethod == "enterprise" {
            tier = "Enterprise"
        } else if tier.isEmpty, let agy, ["cloud", "vertex"].contains(agy.authMethod) {
            tier = "Cloud"
        }

        var record = baseRecord(AGENT_ID, AGENT_NAME, [
            "ready": ready,
            "tierLabel": tier,
            "usageStatusText": limits.usageStatusText,
            "authHelpText": limits.authHelpText,
            "limits": limits.limits,
            // Stale says limits were kept past a failed check; with none kept
            // there is nothing to be stale.
            "limitsStale": !limits.live && !limits.limits.isEmpty,
            "limitsFetchedAt": limits.fetchedAtMs,
            "retryAdvised": limits.retryAdvised,
        ])
        if !limits.accountName.isEmpty { record["accountName"] = limits.accountName }
        record.merge(stats) { _, new in new }
        return record
    }
}
