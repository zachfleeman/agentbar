import Foundation
import AgentBarCore

// Collect Kimi account quota and Kimi Code's local usage into one
// display-ready JSON record.
//
// This is the one collector that refreshes a sign-in: Kimi's OAuth access
// token is short-lived, and the CLI's own refresh lock is honored exactly as
// upstream does it (flock on the legacy kimi-cli's lock file, or Kimi 2.x's
// proper-lockfile directory lease, renewed every second), and the credential
// file is rewritten private from its first byte and replaced atomically.

private let AGENT_ID = "kimi"
private let AGENT_NAME = "Kimi"
private let AUTH_HELP = "Set KIMI_API_KEY or sign in to Kimi (run `kimi login`)."
private let OAUTH_CLIENT_ID = "17e5f671-d194-4dfb-9706-5516cb48c098"
// Tokens may only leave this machine for hosts under this domain.
private let ALLOWED_DOMAINS = ["kimi.com", "kimi.ai"]
private let REFRESH_SKEW_S: Double = 60
private let LOCK_WAIT_SECONDS: Double = 15
// proper-lockfile's own stale age: a lease left this long unrenewed is dead.
private let LOCK_STALE_SECONDS: Double = 10

private func rawEnv(_ key: String) -> String? { ProcessInfo.processInfo.environment[key] }

private var usageURL: String {
    if let url = rawEnv("KIMI_USAGE_URL"), !url.isEmpty { return url }
    var base = rawEnv("KIMI_CODE_BASE_URL") ?? "https://api.kimi.com/coding/v1"
    while base.hasSuffix("/") { base.removeLast() }
    return base + "/usages"
}

private var tokenURL: String {
    var host = [rawEnv("KIMI_CODE_OAUTH_HOST"), rawEnv("KIMI_OAUTH_HOST")].compactMap { $0 }.first { !$0.isEmpty } ?? "https://auth.kimi.com"
    while host.hasSuffix("/") { host.removeLast() }
    return host + "/api/oauth/token"
}

private func expandUser(_ path: String) -> URL {
    var text = path
    if text == "~" || text.hasPrefix("~/") { text = Paths.home.path + text.dropFirst() }
    return URL(fileURLWithPath: text)
}

// The legacy kimi-cli's share directory: KIMI_SHARE_DIR, else ~/.kimi
// (kimi_cli/share.py), a relative one read from here as Kimi Code's own
// migration reads it.
private func legacyHome() -> URL {
    if let share = rawEnv("KIMI_SHARE_DIR")?.trimmingCharacters(in: .whitespaces), !share.isEmpty {
        return URL(fileURLWithPath: share).standardizedFileURL
    }
    return Paths.home.appendingPathComponent(".kimi")
}

private func credentialsDir() -> URL {
    if let home = rawEnv("KIMI_CODE_HOME"), !home.isEmpty { return expandUser(home).appendingPathComponent("credentials") }
    let candidates = [Paths.home.appendingPathComponent(".kimi-code/credentials"), legacyHome().appendingPathComponent("credentials")]
    for candidate in candidates where Paths.isFile(candidate.appendingPathComponent("kimi-code.json")) {
        return candidate
    }
    return candidates[0]
}

// Kimi Code's home, as resolveKimiHome finds it.
private func codeHome() -> URL {
    if let home = rawEnv("KIMI_CODE_HOME"), !home.isEmpty { return expandUser(home) }
    return Paths.home.appendingPathComponent(".kimi-code")
}

/// `retry` marks a service that couldn't be reached at all, so the panel
/// tries again soon; `refused` marks a credential Kimi turned down, which
/// only signing in again (or a new key) repairs; `missing` marks no
/// credential at all.
struct KimiError: Error {
    var message: String
    var retry = false
    var refused = false
    var missing = false
    init(_ message: String, retry: Bool = false, refused: Bool = false, missing: Bool = false) {
        self.message = message; self.retry = retry; self.refused = refused; self.missing = missing
    }
}

/// Require HTTPS (plain HTTP only for loopback); report credential trust.
private func trustedURL(_ url: String) throws(KimiError) -> (String, Bool) {
    guard let parts = URLComponents(string: url) else { throw KimiError("Kimi endpoint URL is invalid") }
    let host = (parts.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    let loopback = ["localhost", "127.0.0.1", "::1"].contains(host)
    if parts.scheme != "https" && !(loopback && parts.scheme == "http") { throw KimiError("Kimi endpoint must use HTTPS") }
    if parts.user != nil || parts.password != nil { throw KimiError("Kimi endpoint URL must not contain credentials") }
    return (url, ALLOWED_DOMAINS.contains { host == $0 || host.hasSuffix("." + $0) })
}

// MARK: - Kimi auth

/// Where this run finds Kimi's sign-in: fixed for the run, as upstream's
/// module-level CREDENTIALS_DIR is.
private struct KimiStore {
    let dir: URL
    var path: URL { dir.appendingPathComponent("kimi-code.json") }

    func read() -> JSONObject { readJSON(path) }

    // The Kimi CLI's own credential file, rewritten only under its lock:
    // private from the first byte and flushed before it replaces the old
    // one, unlike the shared cache writer.
    func write(_ credentials: JSONObject) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
        let data = try JSONSerialization.data(withJSONObject: credentials, options: [.withoutEscapingSlashes])
        var template = Array(dir.appendingPathComponent("kimi-code.json.XXXXXX").path.utf8CString)
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let temporary = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        defer { unlink(temporary) }
        let written = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        let synced = fsync(fd) == 0
        close(fd)
        guard written, synced, rename(temporary, path.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

private func tokenFresh(_ credentials: JSONObject) -> Bool {
    let raw = credentials["expires_at"]
    let expiry: Double
    if !Py.truthy(raw) { expiry = 0 } else if let n = Py.float(raw) { expiry = n } else { return false }
    return Py.truthy(credentials["access_token"]) && expiry.isFinite
        && (expiry == 0 || expiry - REFRESH_SKEW_S > Date().timeIntervalSince1970)
}

private func requestRefresh(_ refreshToken: String) async throws(KimiError) -> JSONObject {
    let (url, trusted) = try trustedURL(tokenURL)
    if !trusted { throw KimiError("Kimi login endpoint is not trusted") }
    var form = URLComponents()
    form.queryItems = [
        URLQueryItem(name: "client_id", value: OAUTH_CLIENT_ID),
        URLQueryItem(name: "grant_type", value: "refresh_token"),
        URLQueryItem(name: "refresh_token", value: refreshToken),
    ]
    // urlencode: a "+" in a token must travel escaped.
    let body = (form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    let request = HTTP.request(url, method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"], body: Data(body.utf8))
    let decoded: Any
    do throws(HttpError) {
        decoded = try await HTTP.json(request, timeout: 15)
    } catch {
        if [400, 401, 403].contains(error.status) {
            throw KimiError("Kimi rejected the sign-in; sign in again with `kimi login`", refused: true)
        }
        if error.status != 0 { throw KimiError("Kimi token refresh failed (HTTP \(error.status))") }
        if error.transport { throw KimiError("Could not reach the Kimi login service", retry: true) }
        throw KimiError("Kimi returned an invalid token response")
    }
    guard let granted = decoded as? JSONObject,
          ["access_token", "refresh_token"].allSatisfy({ (granted[$0] as? String).map { !$0.isEmpty } ?? false })
    else { throw KimiError("Kimi returned an invalid token response") }
    guard let duration = Py.float(granted["expires_in"]), duration.isFinite, duration > 0 else {
        throw KimiError("Kimi returned an invalid token lifetime")
    }
    return granted
}

/// Kimi's refresh lock, held while a token is refreshed: flock on the legacy
/// kimi-cli's kimi-code.lock, or Kimi 2.x's proper-lockfile directory lease,
/// renewed by a heartbeat before its expiry.
private final class KimiRefreshLock: @unchecked Sendable {
    private var fd: Int32 = -1
    private var lease: URL?
    private var owner: ino_t = 0
    private let stopped = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    private let state = NSLock()
    private var lostFlag = false
    private var heartbeat: Thread?

    static func acquire(_ store: KimiStore) throws(KimiError) -> KimiRefreshLock {
        let lock = KimiRefreshLock()
        let deadline = Date().addingTimeInterval(LOCK_WAIT_SECONDS)
        let legacy = store.dir.standardizedFileURL.path == legacyHome().appendingPathComponent("credentials").standardizedFileURL.path
            && (rawEnv("KIMI_CODE_HOME") ?? "").isEmpty
        if legacy {
            let fd = open(store.dir.appendingPathComponent("kimi-code.lock").path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o666)
            guard fd >= 0 else { throw KimiError("Kimi sign-in is busy; try again") }
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                if errno != EWOULDBLOCK && errno != EINTR { close(fd); throw KimiError("Kimi sign-in is busy; try again") }
                if Date() >= deadline { close(fd); throw KimiError("Kimi sign-in is busy; try again") }
                usleep(100_000)
            }
            lock.fd = fd
            return lock
        }

        // Kimi 2.x uses proper-lockfile's directory lease, renewed before its 5s expiry.
        let leaseURL = store.dir.deletingLastPathComponent().appendingPathComponent("oauth/kimi-code.lock")
        try? FileManager.default.createDirectory(at: leaseURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        while true {
            if mkdir(leaseURL.path, 0o700) == 0 { break }
            guard errno == EEXIST else { throw KimiError("Kimi sign-in is busy; start Kimi and try again") }
            // The CLI may let go between the mkdir and this look: a lock that is
            // gone is free, so try again. Only something that isn't a directory
            // blocks the lock for good.
            var info = stat()
            if lstat(leaseURL.path, &info) != 0 {
                if errno == ENOENT { continue }
                throw KimiError("Kimi sign-in is busy; start Kimi and try again")
            }
            let blocked = (info.st_mode & S_IFMT) != S_IFDIR
            // A lease nobody renewed is left by a CLI that died holding it, and is
            // taken over the way proper-lockfile itself does.
            let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
            if !blocked && Date().timeIntervalSince1970 - mtime > LOCK_STALE_SECONDS {
                if rmdir(leaseURL.path) == 0 { continue }
            }
            if blocked || Date() >= deadline { throw KimiError("Kimi sign-in is busy; start Kimi and try again") }
            usleep(100_000)
        }
        var info = stat()
        guard stat(leaseURL.path, &info) == 0 else { throw KimiError("Kimi sign-in lock was lost; start Kimi and try again") }
        lock.lease = leaseURL
        lock.owner = info.st_ino
        let thread = Thread { [lock] in
            defer { lock.finished.signal() }
            while lock.stopped.wait(timeout: .now() + 1) == .timedOut {
                do {
                    try lock.check()
                    if utimes(leaseURL.path, nil) != 0 { throw KimiError("lost") }
                } catch {
                    lock.state.lock(); lock.lostFlag = true; lock.state.unlock()
                    return
                }
            }
        }
        lock.heartbeat = thread
        thread.start()
        return lock
    }

    private func ownsLease() -> Bool {
        guard let lease else { return false }
        var info = stat()
        return stat(lease.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && info.st_ino == owner
    }

    /// Fails once the lease is gone or another's: whatever is written after
    /// that could race the CLI.
    func check() throws(KimiError) {
        guard lease != nil else { return }
        state.lock(); let lost = lostFlag; state.unlock()
        if lost || !ownsLease() { throw KimiError("Kimi sign-in lock was lost; start Kimi and try again") }
    }

    func release() {
        if fd >= 0 { close(fd); fd = -1 }
        guard let lease else { return }
        if heartbeat != nil {
            stopped.signal()
            finished.wait()
            heartbeat = nil
        }
        if ownsLease() { rmdir(lease.path) }
        self.lease = nil
    }
}

/// What the credential resolution learned: the key it ended up with, and
/// the one a refresh just replaced.
private final class KimiAuth {
    var key = ""
    var previousKey = ""
}

private func refreshCredentials(_ store: KimiStore, _ auth: KimiAuth?) async throws(KimiError) -> JSONObject {
    let lock = try KimiRefreshLock.acquire(store)
    defer { lock.release() }
    var credentials = store.read()
    let previousKey = textOr(credentials["access_token"])
    auth?.key = previousKey
    if tokenFresh(credentials) { return credentials }
    let refreshToken = textOr(credentials["refresh_token"])
    if refreshToken.isEmpty { throw KimiError("Kimi sign-in expired; sign in again with `kimi login`", refused: true) }
    let granted = try await requestRefresh(refreshToken)
    try lock.check()
    let latest = store.read()
    if !(latest as NSDictionary).isEqual(to: credentials) {
        auth?.key = textOr(latest["access_token"])
        if tokenFresh(latest) { return latest }
        throw KimiError("Kimi sign-in changed during refresh; try again")
    }
    let lifetime = Py.float(granted["expires_in"]) ?? 0
    credentials["access_token"] = Py.str(granted["access_token"])
    credentials["refresh_token"] = Py.truthy(granted["refresh_token"]) ? Py.str(granted["refresh_token"]) : refreshToken
    credentials["expires_at"] = Date().timeIntervalSince1970 + lifetime
    credentials["expires_in"] = lifetime
    credentials["scope"] = Py.truthy(granted["scope"]) ? Py.str(granted["scope"]) : textOr(credentials["scope"])
    credentials["token_type"] = Py.truthy(granted["token_type"]) ? Py.str(granted["token_type"]) : "Bearer"
    do { try store.write(credentials) } catch { throw KimiError("Could not save the refreshed Kimi sign-in") }
    auth?.previousKey = previousKey
    auth?.key = str(credentials["access_token"])
    return credentials
}

private func textOr(_ value: Any?) -> String { Py.textOr(value) }

private func apiKey(_ store: KimiStore, _ auth: KimiAuth?) async throws(KimiError) -> String {
    if let key = rawEnv("KIMI_API_KEY")?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
        auth?.key = key
        return key
    }
    var credentials = store.read()
    auth?.key = textOr(credentials["access_token"])
    if !Py.truthy(credentials["access_token"]) { throw KimiError(AUTH_HELP, missing: true) }
    if !tokenFresh(credentials) { credentials = try await refreshCredentials(store, auth) }
    return textOr(credentials["access_token"])
}

// MARK: - Quota

private func quota(_ key: String) async throws(KimiError) -> JSONObject {
    let (url, trusted) = try trustedURL(usageURL)
    var headers = ["Accept": "application/json"]
    if trusted { headers["Authorization"] = "Bearer " + key }
    let decoded: Any
    do throws(HttpError) {
        decoded = try await HTTP.json(HTTP.request(url, headers: headers), timeout: 15)
    } catch {
        if [401, 403].contains(error.status) {
            let remedy = (rawEnv("KIMI_API_KEY") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Sign in again with `kimi login`." : "Update or unset KIMI_API_KEY."
            throw KimiError("Kimi rejected the credentials. " + remedy, refused: true)
        }
        if error.status == 404 { throw KimiError("Kimi usage endpoint not available. Try Kimi for Coding.") }
        if error.status != 0 { throw KimiError("Kimi API returned HTTP \(error.status)") }
        if error.transport { throw KimiError("Could not reach the Kimi API", retry: true) }
        throw KimiError("Kimi returned an invalid usage response")
    }
    guard let data = decoded as? JSONObject else { throw KimiError("Kimi returned an empty usage response") }
    // A reply naming none of the quota shapes isn't an answer, so it fails the
    // check rather than replacing the kept limits with none.
    if !["usages", "usage", "limits"].contains(where: { data.keys.contains($0) }) {
        throw KimiError("Kimi returned an invalid usage response")
    }
    return data
}

/// Python's int(value): a number truncated, digit text, a boolean as 0/1.
private func toInt(_ value: Any?) -> Int? {
    if value == nil || value is NSNull { return nil }
    if isJSONBool(value) { return (value as! NSNumber).boolValue ? 1 : 0 }
    if let n = jsonNumber(value) { return n.isFinite && abs(n) < 9e18 ? Int(n) : nil }
    if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")) }
    return nil
}

private func resetAt(_ detail: JSONObject) -> String {
    for key in ["reset_at", "resetAt", "reset_time", "resetTime"] {
        let raw = textOr(detail[key]).trimmingCharacters(in: .whitespaces)
        if raw.isEmpty { continue }
        // A time that won't parse names no reset, rather than passing through as
        // one the panel can't read.
        if raw.allSatisfy({ $0.isASCII && $0.isNumber }) {
            guard var stamp = Double(raw) else { return "" }
            if stamp < 1_000_000_000_000 { stamp *= 1000 }
            guard stamp.isFinite, stamp < 253_402_300_800_000 else { return "" }
            return ISOTime.string(Date(timeIntervalSince1970: stamp / 1000))
        }
        // Kimi stamps carry nanosecond fractions; ISOTime reads any number of digits.
        guard let date = ISOTime.parse(raw, assumeUTC: true) else { return "" }
        return ISOTime.string(date)
    }
    return ""
}

private func windowLabel(_ item: JSONObject, _ detail: JSONObject, _ window: JSONObject, _ index: Int) -> String {
    for key in ["name", "title", "scope"] {
        let value = Py.truthy(item[key]) ? item[key] : detail[key]
        if Py.truthy(value) { return Py.str(value) }
    }
    let rawDuration = [window["duration"], item["duration"], detail["duration"]].first { Py.truthy($0) } ?? nil
    let duration = toInt(rawDuration)
    let unit = textOr([window["timeUnit"], item["timeUnit"], detail["timeUnit"]].first { Py.truthy($0) } ?? nil).uppercased()
    if let duration, duration != 0 {
        if unit.contains("MINUTE") { return duration == 300 ? "Session (5-hour)" : "\(duration)m limit" }
        if unit.contains("HOUR") { return "\(duration)h limit" }
        if unit.contains("DAY") { return duration == 7 ? "Weekly (7-day)" : "\(duration)d limit" }
        return "\(duration) limit"
    }
    return "Limit #\(index + 1)"
}

private func limitRow(_ detail: JSONObject, _ defaultLabel: String) -> JSONObject? {
    let limit = toInt(detail["limit"])
    var used = toInt(detail["used"])
    if used == nil, let limit, let remaining = toInt(detail["remaining"]) { used = limit - remaining }
    guard let limit, limit > 0, let used else { return nil }
    let label = [detail["name"], detail["title"]].first { Py.truthy($0) }.map { Py.str($0) } ?? defaultLabel
    return ["label": label, "percent": min(1.0, max(0.0, Double(used) / Double(limit))), "resetsAt": resetAt(detail)]
}

func kimiLimits(_ data: JSONObject) -> [JSONObject] {
    var limits: [JSONObject] = []
    if let usages = data["usages"] as? JSONObject {
        for (key, label) in [("limit_5h", "Session (5-hour)"), ("limit_7d", "Weekly limit"),
                             ("limit_month_total", "Monthly total"), ("limit_month_code", "Monthly code")] {
            guard let detail = usages[key] as? JSONObject, let ratio = Py.float(detail["used_ratio"]), ratio.isFinite else { continue }
            var row: JSONObject = ["label": label, "percent": min(1.0, max(0.0, ratio)), "resetsAt": resetAt(detail)]
            if key == "limit_month_code" { row["title"] = "Code Monthly" }
            limits.append(row)
        }
        return limits
    }
    if let usage = data["usage"] as? JSONObject, let row = limitRow(usage, "Weekly limit") { limits.append(row) }
    if let entries = data["limits"] as? [Any] {
        for (index, raw) in entries.enumerated() {
            guard let entry = raw as? JSONObject else { continue }
            let detail = entry["detail"] as? JSONObject ?? entry
            let window = entry["window"] as? JSONObject ?? [:]
            if let row = limitRow(detail, windowLabel(entry, detail, window, index)) { limits.append(row) }
        }
    }
    return limits
}

// MARK: - Local stats

// Kimi as pi, omp and opencode name it: the Kimi Code plan (pi's own
// `kimi-coding` provider and omp's `kimi-code`, both api.kimi.com/coding/v1,
// and models.dev's `kimi-code-plan-global` and `kimi-code-plan-cn`), and
// Moonshot's pay-as-you-go API (pi's and opencode's `moonshotai` and
// `moonshotai-cn`, omp's `moonshot`), which these limits don't meter but
// which counts here, as Claude Code's turns to Moonshot do. Exact ids.
private let PROVIDERS = ["kimi-coding", "kimi-code", "kimi-code-plan-global", "kimi-code-plan-cn", "moonshotai", "moonshotai-cn", "moonshot"]

// Kimi Code logs each agent of a session, subagents included, to its own
// append-only sessions/<workspace>/<session>/agents/<agent>/wire.jsonl: a
// usage.record for every model request it made, compactions included, the
// input its user gave (turn.prompt, or turn.steer into a running turn), the
// model alias an agent is bound to (profile.bind) and each request is sent on
// (llm.request), answered or not, and, at the end of a fork's copy of its
// source's records, a forked marker.
private let WIRE_TYPES = ["\"usage.record\"", "\"turn.prompt\"", "\"turn.steer\"", "\"forked\"", "\"profile.bind\"", "\"llm.request\""].map { Data($0.utf8) }
private let USAGE_FIELDS = ["inputOther", "output", "inputCacheRead", "inputCacheCreation"]

private enum WireRow {
    case usage(key: String, day: String, model: String, counts: [Int])
    case prompt(key: String, day: String)
    case bind(String)
    case request(String)
}

// What someone typed, as Kimi Code's isUserVisibleTurnInputRecord reads it,
// less a shell command, which asks the model nothing.
private func typed(_ origin: JSONObject) -> Bool {
    let kind = origin["kind"] as? String
    return kind == "user" || (["skill_activation", "plugin_command"].contains(kind ?? "") && origin["trigger"] as? String == "user-slash")
}

/// Whether a wire.jsonl is a fork's, and its rows. A usage or input row whose
/// time can't be trusted is skipped. nil when the file can't be read.
private func readWire(_ url: URL) -> (forked: Bool, rows: [WireRow])? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    var forked = false
    var rows: [WireRow] = []
    for raw in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
        let line = Data(raw)
        guard WIRE_TYPES.contains(where: { line.range(of: $0) != nil }),
              let record = parseJSON(line) as? JSONObject else { continue }
        let kind = record["type"] as? String
        let time = record["time"]
        if kind == "forked" { forked = true; continue }
        if kind == "profile.bind" || kind == "llm.request", let alias = (record["modelAlias"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            rows.append(kind == "profile.bind" ? .bind(alias) : .request(alias))
            continue
        }
        guard let timeValue = jsonNumber(time), let day = localDay(time) else { continue }
        let agent = Py.str(record["agentId"])
        if kind == "usage.record" {
            let usage = obj(record["usage"])
            let counts = USAGE_FIELDS.map { tokenCount(usage[$0]) }
            if let model = record["model"] as? String, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, counts.reduce(0, +) > 0 {
                // A fork copies its source's records as they were, so a record's
                // agent, time, model and counts together name it.
                let key = "u\u{1}\(agent)\u{1}\(timeValue)\u{1}\(model)\u{1}\(counts)"
                rows.append(.usage(key: key, day: day, model: model.trimmingCharacters(in: .whitespacesAndNewlines), counts: counts))
            }
        } else if kind == "turn.prompt" || kind == "turn.steer", typed(obj(record["origin"])) {
            let id = record[kind == "turn.prompt" ? "promptId" : "messageId"] as? String ?? ""
            let key = id.isEmpty ? "p\u{1}\(kind!)\u{1}t\u{1}\(agent)\u{1}\(timeValue)" : "p\u{1}\(kind!)\u{1}s\u{1}\(id)"
            rows.append(.prompt(key: key, day: day))
        }
    }
    return (forked, rows)
}

/// model alias -> (provider type, base URL, model id), from Kimi Code's
/// config.toml.
//
// A usage.record names the model alias it ran on, and config.toml says where
// that alias goes: its [models.<alias>] provider, whose type and base_url
// (else the *_BASE_URL in the provider's env table) name the endpoint, unless
// the model carries a base_url of its own. A provider with no base_url is its
// type's official endpoint: Kimi's for a `kimi` one, no collector's for
// Anthropic's, OpenAI's or Google's.
private func codeRoutes() -> [String: (kind: String, url: String, model: String)] {
    guard let config = KimiTOML.load(codeHome().appendingPathComponent("config.toml")) else { return [:] }
    let providers = obj(config["providers"]), models = obj(config["models"])
    var routes: [String: (String, String, String)] = [:]
    for (alias, rawModel) in models {
        let model = obj(rawModel)
        let provider = obj(providers[textOr(model["provider"])])
        let env = obj(provider["env"])
        var url: Any? = Py.truthy(model["protocol"]) ? model["base_url"] : nil
        if !Py.truthy(url) { url = provider["base_url"] }
        if !Py.truthy(url) { url = env.first { $0.key.hasSuffix("_BASE_URL") }?.value ?? "" }
        routes[alias] = (textOr(provider["type"]), textOr(url).trimmingCharacters(in: .whitespacesAndNewlines),
                         Py.truthy(model["model"]) ? Py.str(model["model"]) : alias)
    }
    return routes
}

// The prefix of the aliases /login provisions for the Kimi Code plan
// (managedModelKey).
private let MANAGED_PREFIX = "kimi-code/"

/// The collector that bills a request on `alias`, or nil for one nothing
/// here can place. A base URL is read the way every collector reads Claude
/// Code's (claude_code_owner): a provider's host is that provider's, and a
/// server you run is local's, unless the model is a Claude or an Ollama cloud
/// one it only forwards. Kimi Code sends nothing on an alias config.toml
/// doesn't name, so one missing from it is either Kimi's own, the alias
/// KIMI_MODEL_NAME makes up for a run (no provider prefix) or one of the
/// plan's `kimi-code/` models /logout or a catalog refresh dropped, or a
/// provider's since removed, which nothing here can place.
private func routeOwner(_ alias: String, _ routes: [String: (kind: String, url: String, model: String)]) -> String? {
    guard let route = routes[alias] else {
        return !alias.contains("/") || alias.hasPrefix(MANAGED_PREFIX) ? AGENT_ID : nil
    }
    if !route.url.isEmpty { return Routing.claudeCodeOwner(route.model, baseURL: route.url) }
    return route.kind == "kimi" ? AGENT_ID : nil
}

private func billedHere(_ provider: String, _ model: String, _ entry: JSONObject) -> Bool { PROVIDERS.contains(provider) }

public struct KimiCollector: Collector {
    public let id = AGENT_ID
    public let name = AGENT_NAME
    public init() {}

    // MARK: Kimi Code's store, shared with the local collector

    public static func harnessSources() -> [URL] { [codeHome()] }

    /// What harnessRows() decided owners under, for cachedScan(match:):
    /// config.toml's routes, so a scan made before a route changed never
    /// stands in for one after it, in this collector or in local.
    public static func harnessMatch() -> JSONObject {
        let routes = codeRoutes().sorted { $0.key < $1.key }.map { [$0.key, [$0.value.kind, $0.value.url, $0.value.model]] as [Any] }
        let text = (try? JSONSerialization.data(withJSONObject: routes, options: [.withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return ["kimiCodeRoutes": sha256Hex(text)]
    }

    /// Kimi Code's usage that `owner` bills, each request counted once though
    /// forks copy them, with each typed prompt as a row of its own billed with
    /// the next request sent for it, answered or not, else with the alias its
    /// agent was bound to, and whether every session was read. A prompt in a
    /// log that names neither, from before Kimi Code recorded them, is Kimi
    /// Code's own.
    public static func harnessRows(owner: String) -> (rows: [UsageRow], complete: Bool) {
        let routes = codeRoutes()
        var complete = true
        var wires: [(forked: Bool, session: String, rows: [WireRow])] = []
        let sessions = codeHome().appendingPathComponent("sessions")
        var paths: [URL] = []
        for workspace in Py.listDir(sessions) {
            let w = sessions.appendingPathComponent(workspace)
            for session in Py.listDir(w) {
                let agents = w.appendingPathComponent(session).appendingPathComponent("agents")
                for agent in Py.listDir(agents) {
                    let path = agents.appendingPathComponent(agent).appendingPathComponent("wire.jsonl")
                    if Paths.exists(path) { paths.append(path) }
                }
            }
        }
        for path in paths.sorted(by: { $0.path < $1.path }) {
            guard let (forked, rows) = readWire(path) else {
                warn("skipping \(path.path): unreadable", collector: AGENT_ID)
                complete = false
                continue
            }
            let session = path.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
            wires.append((forked, session, rows))
        }
        // A source's rows go to the source's session, not to a fork read first.
        wires = wires.enumerated().sorted { ($0.element.forked ? 1 : 0, $0.offset) < ($1.element.forked ? 1 : 0, $1.offset) }.map(\.element)
        var seen = Set<String>()
        var found: [UsageRow] = []
        for wire in wires {
            let rows = wire.rows
            var bound: String? = AGENT_ID
            var unanswered: [String?] = []
            for row in rows {
                if case .bind(let alias) = row { bound = routeOwner(alias, routes) }
                unanswered.append(bound)
            }
            var requested = false
            var answered: String?
            var owners: [String?] = []
            for (row, fallback) in zip(rows.reversed(), unanswered.reversed()) {
                switch row {
                case .usage(_, _, let model, _): requested = true; answered = routeOwner(model, routes)
                case .request(let alias): requested = true; answered = routeOwner(alias, routes)
                default: break
                }
                owners.append(requested ? answered : fallback)
            }
            for (row, billed) in zip(rows, owners.reversed()) {
                switch row {
                case .usage(let key, let day, let model, let counts):
                    guard seen.insert(key).inserted, billed == owner else { continue }
                    found.append(UsageRow(day: day, session: wire.session, provider: "", model: model, input: counts[0], output: counts[1],
                                          cacheRead: counts[2], cacheWrite: counts[3], prompts: 0))
                case .prompt(let key, let day):
                    guard seen.insert(key).inserted, billed == owner else { continue }
                    found.append(UsageRow(day: day, session: wire.session, provider: "", model: "", input: 0, output: 0, cacheRead: 0, cacheWrite: 0))
                default: continue
                }
            }
        }
        return (found, complete)
    }

    /// Kimi Code's usage and typed prompts on Kimi's routes, pi, omp and
    /// opencode sessions on the Kimi Code plan, Claude Code's turns on Kimi
    /// (pointed at Kimi's or Moonshot's API, or answered by a Kimi model),
    /// and whether every session was read.
    static func scan(reuse: Bool) -> (JSONObject, Bool) {
        let stats = Stats()
        let (codeRows, complete) = harnessRows(owner: AGENT_ID)
        for row in codeRows { stats.addRow(row, model: row.model) }
        let (routedRows, routedComplete) = Routed.scan(owner: AGENT_ID, reuse: reuse)
        let (piRows, piComplete) = Pi.scan(pattern: #""provider"\s*:\s*"("# + PROVIDERS.joined(separator: "|") + #")""#, accept: billedHere)
        // The database's prefilter matches every plan id.
        let (dbRows, dbComplete) = OpenCode.scan(providers: ["kimi-cod", "moonshot"], accept: billedHere)
        for row in routedRows + piRows + dbRows {
            var model = row.model
            while model.hasSuffix("/") { model.removeLast() }
            let last = model.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            stats.addRow(row, model: last.isEmpty ? AGENT_ID : last)
        }
        return (stats.snapshot(), complete && routedComplete && piComplete && dbComplete)
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let store = KimiStore(dir: credentialsDir())
        // The digest covers Kimi Code's home, so another home never reuses this
        // one's numbers, pi's and omp's session roots and opencode's database,
        // and Claude Code's sessions, whose owner depends on where they are
        // sent, as Kimi Code's does on its routes.
        let sources = [codeHome().path] + Pi.sessionRoots().map(\.path) + [OpenCode.db.path] + Routed.sources
        // A forced scan reads every Codex rollout again too.
        let maxAge = options.scanMaxAge
        let match = Routed.match.merging(Self.harnessMatch()) { _, new in new }
        let (stats, _) = cachedScan(AGENT_ID, sources: sources, maxAge: maxAge, match: match) { Self.scan(reuse: maxAge > 0) }

        let hasCredential = !(rawEnv("KIMI_API_KEY") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || Py.truthy(store.read()["access_token"])
        if !inUse(store, hasCredential) && obj(stats["modelUsage"]).isEmpty && number(stats["totalPrompts"]) == 0 {
            return baseRecord(AGENT_ID, AGENT_NAME)
        }

        var cache: LimitsCache?
        let auth = KimiAuth()
        let usage = usageURL
        func limitsCache(_ key: String) -> LimitsCache { LimitsCache(AGENT_ID, store.path.path, usage, key) }
        var record: JSONObject
        do throws(KimiError) {
            let key = try await apiKey(store, auth)
            if key.isEmpty { throw KimiError(AUTH_HELP, missing: true) }
            let current = limitsCache(key)
            cache = current
            if current.fetchedAt == 0 && !auth.previousKey.isEmpty {
                // A refresh just rotated the token: the last answer under the old
                // one is still this account's, so it moves to the new key.
                let previous = limitsCache(auth.previousKey)
                if previous.fetchedAt != 0 {
                    try? writeJSON(current.url, previous.data)
                    current.reload()
                }
            }
            // A plan without windows is an answer too, and stands in like one.
            let limits: [JSONObject]
            let fetchedAt: Int64
            if current.fresh(options.force, allowEmpty: true) {
                limits = current.limits
                fetchedAt = current.fetchedAt
            } else {
                limits = kimiLimits(try await quota(key))
                fetchedAt = current.save(limits)
            }
            record = baseRecord(AGENT_ID, AGENT_NAME, ["ready": true, "limits": limits, "limitsFetchedAt": fetchedAt])
        } catch {
            if (cache == nil || cache!.fetchedAt == 0) && !auth.key.isEmpty { cache = limitsCache(auth.key) }
            record = failureRecord(error, cache, store)
        }
        record.merge(stats) { _, new in new }
        record["hasLocalStats"] = !obj(stats["modelUsage"]).isEmpty || number(stats["totalSessions"]) > 0
        return record
    }

    // Kimi counts as in use on this machine when it has a credential or a Kimi
    // home of its own, where Kimi Code keeps its sessions: a home without a
    // sign-in is waiting for one, while a machine with neither never ran Kimi.
    private func inUse(_ store: KimiStore, _ hasCredential: Bool) -> Bool {
        if hasCredential || Paths.exists(store.path) { return true }
        if let home = rawEnv("KIMI_CODE_HOME"), !home.isEmpty { return Paths.isDir(expandUser(home)) }
        return Paths.isDir(Paths.home.appendingPathComponent(".kimi-code")) || Paths.isDir(legacyHome())
    }

    private func failureRecord(_ error: KimiError, _ cache: LimitsCache?, _ store: KimiStore) -> JSONObject {
        // A kept window whose reset has passed comes back at zero, with no reset
        // time until Kimi names the next one.
        let (fallback, fetchedAt) = cache?.kept() ?? ([], 0)
        var help = error.message
        let status: String
        let hasCredential = !(rawEnv("KIMI_API_KEY") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || Py.truthy(store.read()["access_token"])
        if error.missing || !hasCredential {
            status = Status.waitingForAuth
            help = AUTH_HELP
        } else if error.refused {
            status = Status.signInExpired
        } else if !fallback.isEmpty {
            // A failed check that kept the last good limits isn't trouble to flag;
            // limitsStale and the age on hover say the rest.
            status = ""
        } else {
            status = Status.limitsUnavailable(AGENT_NAME)
        }
        var record = baseRecord(AGENT_ID, AGENT_NAME, [
            "ready": true, "usageStatusText": status, "authHelpText": help, "limits": fallback,
            "limitsStale": !fallback.isEmpty, "limitsFetchedAt": fetchedAt,
        ])
        if error.retry { record["retryAdvised"] = true }
        return record
    }
}

// MARK: - TOML, as much as config.toml needs

/// Just enough TOML for Kimi Code's config.toml: tables and dotted or quoted
/// table names, `key = value` with dotted or quoted keys, basic and literal
/// strings (multi-line included), numbers, booleans, flat inline tables.
/// Arrays and dates are skipped (no key read here is one). A file that
/// can't be read gives nil; a line it can't read is skipped.
enum KimiTOML {
    static func load(_ url: URL) -> JSONObject? {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return nil }
        return parse(text)
    }

    static func parse(_ text: String) -> JSONObject {
        var root: JSONObject = [:]
        var table: [String] = []
        var s = Substring(text)
        while !s.isEmpty {
            skipSpace(&s, newlines: true)
            guard let c = s.first else { break }
            if c == "#" { skipLine(&s); continue }
            if c == "[" {
                let array = s.hasPrefix("[[")
                s = s.dropFirst(array ? 2 : 1)
                if let path = keyPath(&s) {
                    skipSpace(&s)
                    if s.hasPrefix(array ? "]]" : "]") {
                        // An array of tables isn't read: its keys go nowhere.
                        table = array ? ["\u{0}"] + path : path
                    }
                }
                skipLine(&s)
                continue
            }
            guard let path = keyPath(&s) else { skipLine(&s); continue }
            skipSpace(&s)
            guard s.first == "=" else { skipLine(&s); continue }
            s = s.dropFirst()
            skipSpace(&s)
            let value = parseValue(&s)
            if let value, table.first != "\u{0}" { set(&root, table + path, value) }
            skipLine(&s)
        }
        return root
    }

    private static func set(_ node: inout JSONObject, _ path: [String], _ value: Any) {
        guard let head = path.first else { return }
        if path.count == 1 { node[head] = value; return }
        var child = node[head] as? JSONObject ?? [:]
        set(&child, Array(path.dropFirst()), value)
        node[head] = child
    }

    private static func skipSpace(_ s: inout Substring, newlines: Bool = false) {
        while let c = s.first, c == " " || c == "\t" || (newlines && (c == "\n" || c == "\r")) { s = s.dropFirst() }
    }

    private static func skipLine(_ s: inout Substring) {
        if let i = s.firstIndex(of: "\n") { s = s[s.index(after: i)...] } else { s = "" }
    }

    private static func keyPath(_ s: inout Substring) -> [String]? {
        var parts: [String] = []
        while true {
            skipSpace(&s)
            guard let c = s.first else { return nil }
            if c == "\"" || c == "'" {
                guard let key = parseString(&s) else { return nil }
                parts.append(key)
            } else {
                var key = ""
                while let k = s.first, k.isLetter || k.isNumber || k == "_" || k == "-" { key.append(k); s = s.dropFirst() }
                if key.isEmpty { return nil }
                parts.append(key)
            }
            skipSpace(&s)
            if s.first == "." { s = s.dropFirst(); continue }
            return parts
        }
    }

    private static func parseString(_ s: inout Substring) -> String? {
        if s.hasPrefix("\"\"\"") || s.hasPrefix("'''") {
            let quote = String(s.prefix(3))
            s = s.dropFirst(3)
            if s.hasPrefix("\r\n") { s = s.dropFirst(2) } else if s.hasPrefix("\n") { s = s.dropFirst() }
            guard let end = s.range(of: quote) else { s = ""; return nil }
            let body = String(s[..<end.lowerBound])
            s = s[end.upperBound...]
            return quote == "'''" ? body : unescape(body)
        }
        guard let quote = s.first else { return nil }
        s = s.dropFirst()
        var out = ""
        while let c = s.first {
            s = s.dropFirst()
            if c == quote { return quote == "'" ? out : unescape(out) }
            if c == "\n" { return nil }
            if c == "\\" && quote == "\"", let next = s.first { out.append(c); out.append(next); s = s.dropFirst(); continue }
            out.append(c)
        }
        return nil
    }

    private static func unescape(_ raw: String) -> String {
        var out = ""
        var it = Array(raw)[...]
        while let c = it.popFirst() {
            guard c == "\\", let e = it.popFirst() else { out.append(c); continue }
            switch e {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "r": out.append("\r")
            case "b": out.append("\u{8}")
            case "f": out.append("\u{c}")
            case "\"": out.append("\"")
            case "\\": out.append("\\")
            case "u", "U":
                let n = e == "u" ? 4 : 8
                let hex = String(it.prefix(n))
                it = it.dropFirst(n)
                if let v = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(v) { out.unicodeScalars.append(scalar) }
            case "\n", " ", "\t", "\r":
                // A line-ending backslash trims the whitespace after it.
                while let w = it.first, w == " " || w == "\t" || w == "\n" || w == "\r" { it = it.dropFirst() }
            default: out.append(e)
            }
        }
        return out
    }

    private static func parseValue(_ s: inout Substring) -> Any? {
        guard let c = s.first else { return nil }
        if c == "\"" || c == "'" { return parseString(&s) }
        if c == "{" {
            s = s.dropFirst()
            var table: JSONObject = [:]
            while true {
                skipSpace(&s)
                if s.first == "}" { s = s.dropFirst(); return table }
                guard let path = keyPath(&s) else { return nil }
                skipSpace(&s)
                guard s.first == "=" else { return nil }
                s = s.dropFirst()
                skipSpace(&s)
                guard let value = parseValue(&s) else { return nil }
                set(&table, path, value)
                skipSpace(&s)
                if s.first == "," { s = s.dropFirst() }
            }
        }
        if c == "[" {
            // Skipped whole, nested brackets and strings in it included.
            var depth = 0
            while let k = s.first {
                if k == "\"" || k == "'" { _ = parseString(&s); continue }
                if k == "#" { skipLine(&s); continue }
                s = s.dropFirst()
                if k == "[" { depth += 1 } else if k == "]" { depth -= 1; if depth == 0 { return nil } }
            }
            return nil
        }
        var token = ""
        while let k = s.first, !(k == "\n" || k == "#" || k == "," || k == "}" || k == "\r") { token.append(k); s = s.dropFirst() }
        token = token.trimmingCharacters(in: .whitespaces)
        if token == "true" { return true }
        if token == "false" { return false }
        let digits = token.replacingOccurrences(of: "_", with: "")
        if let i = Int(digits) { return i }
        if let d = Double(digits) { return d }
        return nil
    }
}
