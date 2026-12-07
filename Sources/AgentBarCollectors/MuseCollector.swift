import Foundation
import AgentBarCore

// Collect Muse (Meta Muse Spark) local usage plus subscription windows
//.
//
// Local metering (always available, no network): token counts, prompt and
// session counts, per-day and per-model breakdowns. Sources (all local):
//   - native `muse` CLI sessions in $XDG_DATA_HOME/muse/sessions, defaulting
//     to ~/.local/share/muse/sessions (`model_completed` events carry usage),
//     with the real prompt and session counts from the CLI's own
//     session-index.db beside them when it is there,
//   - opencode sessions with providerID == "meta" (any Muse Spark model).
//     Muse Spark served through OpenCode Zen (providerID == "opencode") is
//     Zen usage, and the opencode record counts it.
//   - pi/omp sessions on the `meta` provider, or omp's `muse-code` (its Muse
//     Code sign-in), in every session root.
//
// Subscription windows (additive, authoritative only): when the CLI is signed
// in via `muse login`, the collector probes the client's own key endpoint
// (`POST https://api.meta.ai/muse-code/key` with the OAuth token from
// `MUSE_AUTH_PATH`, else `~/.config/muse/auth.json`) for `subs_usage`
// session (5-hour) + weekly percents with reset times plus `subs_tier_name`.
// Minting is idempotent so polling is safe; the token travels only in the
// Authorization header and neither it nor the returned API key is persisted,
// and the login file is only ever read, never refreshed or rewritten.

private let AGENT_ID = "muse"
private let AGENT_NAME = "Muse"

// Model ids and session files are read from local data but flow into the
// panel JSON, so bound them: overlong model names fail the row closed, and
// symlinked or gigantic session files are skipped instead of followed.
private let MAX_MODEL_NAME_LEN = 120
private let MAX_SESSION_BYTES = 512 * 1024 * 1024

// What the scan counts, stored beside the shared scan cache's own version and
// required to match on reuse. Bump when the counting changes so old caches
// are rescanned instead of trusted. 3: prompts and sessions from the session
// index. 4: pi/omp sessions counted. 5: native sessions the index hasn't seen
// counted. 6: today's prompts from what each session's count grew by today.
// 7: a child's calls known only from the session's usage attribution.
private let CACHE_SCHEMA_VERSION = 7

private func keyEndpoint() -> String {
    // Overridable for tests, which point it at a stub instead of Meta's key
    // service.
    Env.get("MUSE_KEY_ENDPOINT") ?? "https://api.meta.ai/muse-code/key"
}

private func percentNumber(_ value: Any?) -> Double {
    guard let parsed = Py.float(value), parsed.isFinite else { return -1 }
    return min(1, max(0, parsed / 100))
}

private func modelName(_ raw: Any?) -> String? {
    var value = Py.truthy(raw) ? Py.str(raw) : "muse-spark"
    while value.hasSuffix("/") { value.removeLast() }
    value = value.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
    if value.isEmpty { value = "muse-spark" }
    // Model ids flow into the panel JSON: cap the length so a crafted session
    // file or DB row cannot bloat the record or the UI. Callers skip the row
    // when this returns nil (fail closed).
    return value.count > MAX_MODEL_NAME_LEN ? nil : value
}

// Muse's own stores date rows in microseconds, which the shared reader of pi
// and opencode times doesn't expect, and Muse can't have written before 2000
// or from the future.
//
// A stamp that isn't a plausible moment (missing, zero, negative, NaN, a
// bool, far future, not a time at all) gives nil, so the caller can fall back
// or leave the row undated rather than file it under today.
func museLocalDay(_ value: Any?) -> String? {
    if value == nil || value is NSNull || isJSONBool(value) { return nil }
    var seconds: Double
    if let n = jsonNumber(value) ?? (value as? Double) {
        seconds = n
        guard seconds.isFinite, seconds > 0 else { return nil }
        // Native muse recorded_at is microseconds; opencode created is millis;
        // codex-style seconds also possible.
        if seconds > 10_000_000_000_000 { seconds /= 1_000_000 } else if seconds > 10_000_000_000 { seconds /= 1000 }
    } else {
        let text = Py.str(value).trimmingCharacters(in: .whitespacesAndNewlines)
        // Some writers emit the epoch as a string: route micro/milli/second
        // magnitudes through the numeric branch instead of misfiling them.
        if let n = Double(text) { return museLocalDay(NSNumber(value: n)) }
        guard let date = ISOTime.parse(text) else { return nil }
        seconds = date.timeIntervalSince1970
    }
    // Muse didn't exist before 2000 and can't write from the future.
    guard 946_684_800 <= seconds, seconds <= Date().timeIntervalSince1970 + 2 * 86_400 else { return nil }
    return Day.string(Date(timeIntervalSince1970: seconds))
}

private func museDataDir() -> URL {
    if let override = Env.get("MUSE_DATA_DIR") { return Paths.expand(override) }
    return Paths.xdgDataHome.appendingPathComponent("muse")
}

private func museSessionsRoot() -> URL { museDataDir().appendingPathComponent("sessions") }

private func museConfigDir() -> URL { Paths.xdgConfigHome.appendingPathComponent("muse") }

// The Muse CLI keeps one row per session in session-index.db with the number
// of prompts typed into it, the real counts a completion tally can only
// approximate (one prompt can run many model calls). Returns the ids of the
// sessions the index has a row for, empty without an index, and whether it
// could be read: an index that's there but unreadable falls back on
// completions without caching that scan. A session nobody prompted isn't
// counted, and a row whose creation time isn't a plausible moment counts in
// the totals only.
private func scanSessionIndex(_ stats: Stats) -> (Set<String>, Bool) {
    let database = museDataDir().appendingPathComponent("session-index.db")
    guard Paths.isFile(database) else { return ([], true) }
    guard let rows = ReadOnlyDB.query(database, "SELECT session_id, created_at_us, prompt_count FROM sessions") else { return ([], false) }
    let indexed = Set(rows.map { Py.str($0[0]) })
    var counts: [(String, Int)] = []
    var created: [String: String?] = [:]
    for row in rows {
        let prompts = tokenCount(row[2])
        if prompts == 0 { continue }
        let sessionID = Py.str(row[0])
        if created[sessionID] == nil { counts.append((sessionID, prompts)) } else {
            counts.removeAll { $0.0 == sessionID }
            counts.append((sessionID, prompts))
        }
        // created_at_us is microseconds, which museLocalDay recognises by size.
        created[sessionID] = .some(museLocalDay(row[1]))
    }
    let countMap = Dictionary(counts, uniquingKeysWith: { _, new in new })
    let createdToday = Set(created.compactMap { $0.value == stats.today ? $0.key : nil })
    let grown = promptsToday(database, countMap, createdToday, stats.today)
    for (sessionID, prompts) in counts {
        // A session's prompts land on the day it was created, which may be
        // unknown, apart from today's, which are what its count grew by today.
        let todayPrompts = grown[sessionID] ?? 0
        stats.addPrompts(day: created[sessionID] ?? nil, session: "muse-index:" + sessionID, count: prompts - todayPrompts)
        if todayPrompts != 0 { stats.addPrompts(day: stats.today, session: "muse-index:" + sessionID, count: todayPrompts) }
    }
    return (indexed, true)
}

// The index keeps a session's running prompt count and the day it was
// created, not when each prompt came, so a session carried on from an
// earlier day would put every prompt on the day it began. Today's prompts are
// instead what each count grew by since the last scan before today, which
// this collector keeps in a file of its own; a session created today counts
// whole. A session from before today that no earlier scan saw counts from
// when it is first seen, since nothing says when its earlier prompts came;
// so does every session after a gap of days since the last scan.
private func promptsToday(_ database: URL, _ counts: [String: Int], _ createdToday: Set<String>, _ today: String) -> [String: Int] {
    let path = Paths.cacheRoot.appendingPathComponent("muse-prompts-\(sha1Hex(database.path)).json")
    let kept = readJSON(path)
    let day = kept["day"] as? String ?? ""
    let yesterday = Day.parse(today).flatMap { Calendar.current.date(byAdding: .day, value: -1, to: $0) }.map(Day.string) ?? ""
    let startRaw: Any?
    if day == today { startRaw = kept["start"] } else if day == yesterday { startRaw = kept["last"] } else {
        // Never scanned, kept from a clock that went back, or from before a gap
        // of days: what a count grew by since then wasn't all typed today.
        startRaw = nil
    }
    var start: [String: Int] = [:]
    for (key, value) in obj(startRaw) { start[key] = tokenCount(value) }
    for (sessionID, prompts) in counts where start[sessionID] == nil && !createdToday.contains(sessionID) {
        start[sessionID] = prompts
    }
    do { try writeJSON(path, ["day": today, "start": start, "last": counts] as JSONObject) } catch {
        warn("could not keep the session prompt counts (\(error))", collector: AGENT_ID)
    }
    var grown: [String: Int] = [:]
    for (sessionID, prompts) in counts {
        let added = prompts - (start[sessionID] ?? 0)
        if added > 0 { grown[sessionID] = added }
    }
    return grown
}

/// (payload, recorded_at, id) for each event of a native session.jsonl,
/// plain or wrapped in a retained_frame whose children carry record_json
/// payloads. nil when the file can't be read.
private func nativeEvents(_ url: URL) -> [(JSONObject, Any?, Any?)]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    let usageMarker = Data("usage".utf8), modelMarker = Data("model_id".utf8)
    var out: [(JSONObject, Any?, Any?)] = []
    for raw in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
        let line = Data(raw)
        // Session logs run to hundreds of megabytes, mostly lines without
        // usage. Only completions ("usage", escaped or not inside a retained
        // frame) and the model records ("model_id") matter, so everything
        // else skips the JSON parse.
        guard line.range(of: usageMarker) != nil || line.range(of: modelMarker) != nil else { continue }
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let entry = parseJSON(Data(text.utf8)) as? JSONObject else { continue }
        var candidates = [entry]
        for child in arr(entry["children"]) {
            guard let child = child as? JSONObject, let nested = child["record_json"] as? String, !nested.isEmpty,
                  let parsed = parseJSON(Data(nested.utf8)) as? JSONObject else { continue }
            candidates.append(parsed)
        }
        for event in candidates {
            let payload = Py.truthy(event["payload"]) ? event["payload"] : [:] as JSONObject
            guard let payload = payload as? JSONObject else { continue }
            out.append((payload, event["recorded_at"], event["id"]))
        }
    }
    return out
}

// A session's log credits every billed run to its owner in a
// goal_usage_attribution record: the main agent, and each child it ran, such
// as the reminder agents that watch a prompt. Most children keep a log of
// their own, whose completions are counted from it, but some (a skill
// reminder among them) leave nothing but this record, the only trace of the
// calls they made. Returns (input, output, cache read, cache write) for such a
// child's record, once per usage id, and nil for every other.
private func attributedUsage(_ raw: Any?, _ logged: Set<String>, _ seen: inout Set<String>) -> (Int, Int, Int, Int)? {
    guard let record = raw as? JSONObject else { return nil }
    let owner = record["owner"] as? JSONObject ?? [:]
    let quantity = record["quantity"] as? JSONObject ?? [:]
    guard let ownerID = owner["owner_id"] as? String, owner["owner_type"] as? String != "main_root", !logged.contains(ownerID) else { return nil }
    if quantity["unit"] as? String != "tokens" { return nil }
    if isJSONBool(quantity["reported"]) && (quantity["reported"] as! NSNumber).boolValue == false { return nil }
    guard let usageID = record["usage_id"] as? String, !usageID.isEmpty, !seen.contains(usageID) else { return nil }
    let input = tokenCount(quantity["input_tokens"])
    let cacheRead = min(input, tokenCount(quantity["cached_tokens"]))
    let output = tokenCount(quantity["output_tokens"])
    if input == 0 && output == 0 { return nil }
    seen.insert(usageID)
    return (input - cacheRead, output, cacheRead, 0)
}

/// Add native Muse session completions. Returns whether every session file
/// was read (safe to cache); a deliberately skipped one doesn't count.
private func scanNativeSessions(_ stats: Stats, _ indexed: Set<String>) -> Bool {
    let root = museSessionsRoot()
    guard Paths.exists(root) else { return true }
    // Full history, no mtime cutoff: all-time totals and active days need every
    // session still on disk (the same tradeoff the claude collector makes).
    let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
    guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey]) else { return false }
    var files: [URL] = []
    for case let url as URL in enumerator where url.lastPathComponent == "session.jsonl" {
        // Session views contain copies of the same history. Check only paths
        // below the sessions root, so a custom data parent is not excluded.
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let relative = parent.hasPrefix(resolvedRoot) ? parent.dropFirst(resolvedRoot.count).split(separator: "/") : []
        if relative.contains(where: { $0.hasPrefix(".msp-view") }) { continue }
        if Paths.isFile(url) { files.append(url) }
    }
    files.sort { $0.path < $1.path }
    var complete = true
    var seenEventIDs = Set<String>()
    // Every agent with a log of its own: a session and each subagent are named
    // by their ids, so a child attributed usage without one is found here.
    let logged = Set(files.map { $0.deletingLastPathComponent().lastPathComponent })
    var seenUsageIDs = Set<String>()
    let sessionPattern = try! NSRegularExpression(pattern: #"(/subagent/.*)?/session\.jsonl$"#)
    for path in files {
        // Fail closed on entries that could escape the sessions tree or stall
        // the scan: symlinked files are never followed, files reached via a
        // symlinked directory are rejected by the resolve check, and gigantic
        // files are skipped.
        let values = try? path.resourceValues(forKeys: [.isSymbolicLinkKey])
        if values?.isSymbolicLink == true { continue }
        let resolved = path.resolvingSymlinksInPath().standardizedFileURL.path
        if !(resolved == resolvedRoot || resolved.hasPrefix(resolvedRoot + "/")) { continue }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path.path) else { complete = false; continue }
        if (attributes[.size] as? NSNumber)?.intValue ?? 0 > MAX_SESSION_BYTES { continue }
        let mtimeDay = (attributes[.modificationDate] as? Date).flatMap { museLocalDay(NSNumber(value: $0.timeIntervalSince1970)) }
        // Session directories are named by the index's session id, and subagent
        // trees roll up into their parent session: normalize both the main
        // session.jsonl and any subagent/.../session.jsonl to the session
        // directory, so one user session counts once however many subagents it
        // spawned.
        let full = path.path
        let sessionDir = sessionPattern.stringByReplacingMatches(in: full, range: NSRange(full.startIndex..., in: full), withTemplate: "")
        let counted = !indexed.contains(URL(fileURLWithPath: sessionDir).lastPathComponent)
        let session: String? = counted ? "muse:" + sessionDir : nil
        guard let events = nativeEvents(path) else { complete = false; continue }
        var currentModel: String? = ""
        for (payload, recordedAt, eventID) in events {
            let kind = payload["kind"]
            let kindText = kind as? String
            if kindText == "metadata" || kindText == "run_model" {
                let record = payload["record"] as? JSONObject ?? [:]
                if Py.truthy(record["model_id"]) { currentModel = modelName(record["model_id"]) }
                continue
            }
            // Older logs wrap a completion as payload kind "run"; current ones
            // (record_type "event", payload_type "runtime.session") carry the
            // event with no payload kind at all.
            if !(kind == nil || kind is NSNull || kindText == "run") { continue }
            let eventValue = Py.truthy(payload["event"]) ? payload["event"] : [:] as JSONObject
            guard let event = eventValue as? JSONObject else { continue }
            if event["kind"] as? String == "goal_usage_attribution" {
                let attributed = attributedUsage(event["record"], logged, &seenUsageIDs)
                let model = currentModel.flatMap { modelName($0) }
                if let (input, output, cacheRead, cacheWrite) = attributed, let model {
                    // A child's calls, on the session's model, answer no prompt.
                    stats.add(day: museLocalDay(recordedAt) ?? mtimeDay, session: session, model: model,
                              input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite, prompts: 0)
                }
                continue
            }
            if event["kind"] as? String != "model_completed" { continue }
            let usageValue = Py.truthy(event["usage"]) ? event["usage"] : [:] as JSONObject
            guard let usage = usageValue as? JSONObject else { continue }
            let rawModel = event["model"]
            // An oversized metadata model is an explicit rejection, not a reason
            // to silently put the following completion in the generic bucket.
            if !Py.truthy(rawModel) && currentModel == nil { continue }
            guard let model = modelName(Py.truthy(rawModel) ? rawModel : currentModel) else { continue }
            var input = tokenCount(usage["input_tokens"])
            // Native Muse reports reasoning as a subset of output_tokens.
            let output = tokenCount(usage["output_tokens"])
            // Cached tokens are a subset of input: keep the split without double
            // counting, and never let a cache figure claim more than the input
            // it is part of.
            let cacheRead = min(input, tokenCount(either(usage, "cache_read_tokens", "cached_tokens")))
            let cacheWrite = min(input - cacheRead, tokenCount(usage["cache_write_tokens"]))
            input = input - cacheRead - cacheWrite
            if input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 { continue }
            // Native record IDs survive copies and retained-frame wrapping. Claim
            // only valid completions. Missing/malformed IDs cannot identify
            // duplicates.
            if let id = eventID as? String, !id.isEmpty {
                if seenEventIDs.contains(id) { continue }
                seenEventIDs.insert(id)
            }
            // An unusable stamp falls back on the file's own time. A session the
            // index has no row for yet counts its completions as prompts, as it
            // would with no index at all; one it has a row for supplied its real
            // prompt and session counts already.
            stats.add(day: museLocalDay(recordedAt) ?? mtimeDay, session: session, model: model, input: input, output: output,
                      cacheRead: cacheRead, cacheWrite: cacheWrite, prompts: counted ? 1 : 0)
        }
    }
    return complete
}

/// `d.get(a, d.get(b))` with the raw value kept (a null stays null).
private func either(_ d: JSONObject, _ a: String, _ b: String) -> Any? { d.keys.contains(a) ? d[a] : d[b] }

// pi, omp, and opencode alike: the meta provider is Meta's own Muse Spark API
// and only serves Muse Spark models, so any model on it counts, and so does
// omp's `muse-code`, the same API reached through a Muse Code sign-in. Muse
// Spark through the Zen gateway (providerID "opencode") is OpenCode usage, so
// the opencode record keeps it.
private let PROVIDERS = ["meta", "muse-code"]

private func billedHere(_ provider: String, _ model: String, _ entry: JSONObject) -> Bool { PROVIDERS.contains(provider) }

/// pi/omp and opencode replies on Meta's providers. Returns whether every
/// source was read in full (safe to cache).
private func scanSharedStores(_ stats: Stats) -> Bool {
    let (piRows, piComplete) = Pi.scan(pattern: #""provider"\s*:\s*"("# + PROVIDERS.joined(separator: "|") + #")""#, accept: billedHere)
    // The closing quote makes the database's prefilter match the whole id.
    let (dbRows, dbComplete) = OpenCode.scan(providers: PROVIDERS.map { $0 + "\"" }, accept: billedHere)
    for row in dbRows + piRows {
        if let model = modelName(row.model) { stats.addRow(row, model: model) }
    }
    return piComplete && dbComplete
}

// MARK: - Limits
//
// Additive subscription windows only. Local metering above always runs; this
// section only fills limits/tierLabel/status when the authoritative key
// probe answers. Pay-as-you-go and active plans without `subs_usage` have no
// subscription windows: limits stay empty (never estimated, never zeroed).

private func readAccessToken() -> String {
    let path = Env.get("MUSE_AUTH_PATH").map(Paths.expand) ?? museConfigDir().appendingPathComponent("auth.json")
    guard let data = try? Data(contentsOf: path), let parsed = parseJSON(data) else { return "" }
    // Every level checked: a login file that parses to a list, or whose
    // `providers` is not an object, is a missing credential, not a crash.
    guard let root = parsed as? JSONObject, let providers = root["providers"] as? JSONObject,
          let login = providers["meta"] as? JSONObject else { return "" }
    return Py.textOr(login["access_token"])
}

private func normalizeResetAt(_ value: Any?) -> String {
    if value == nil || value is NSNull || isJSONBool(value) { return "" }
    if var ts = Py.float(value) {
        guard ts.isFinite, ts > 0 else { return "" }
        // Epoch seconds; accept milliseconds too.
        if ts >= 1e12 { ts /= 1000 }
        guard ts < 253_402_300_800 else { return "" }
        return ISOTime.string(Date(timeIntervalSince1970: ts))
    }
    // Some answers give the reset as an ISO time, which omp reads too.
    guard let date = ISOTime.parse(Py.str(value), assumeUTC: true) else { return "" }
    return ISOTime.string(date)
}

private struct MuseProbe {
    var ok = false
    var limits: [JSONObject] = []
    var tierLabel = ""
    var helpText = ""
    var expired = false
    var transport = false
    var payg = false
    var silent = false
}

private func probeKey(_ accessToken: String) async -> MuseProbe {
    // MUSE_KEY_ENDPOINT moves the endpoint, never the token onto a connection
    // anyone on the way can read.
    guard HTTP.trustedEndpoint(keyEndpoint()) else {
        return MuseProbe(helpText: "MUSE_KEY_ENDPOINT must use HTTPS (plain HTTP only for loopback). Local Muse stats are still shown.")
    }
    let request = HTTP.request(keyEndpoint(), method: "POST", headers: [
        "Authorization": "Bearer " + accessToken, "Accept": "application/json", "Content-Type": "application/json",
    ], body: Data("{}".utf8))
    let payload: Any
    do throws(HttpError) {
        payload = try await HTTP.json(request, timeout: 10)
    } catch {
        if [401, 403].contains(error.status) {
            return MuseProbe(helpText: "Muse's saved sign-in was rejected. Run `muse login` to refresh it.", expired: true)
        }
        if error.status != 0 {
            return MuseProbe(helpText: "Muse's usage endpoint returned status \(error.status). Local Muse stats are still shown.")
        }
        if error.transport {
            return MuseProbe(helpText: "Couldn't reach Muse's usage endpoint. Retrying shortly. Local Muse stats are still shown.", transport: true)
        }
        // The server answered but not with JSON: a shape change, not a network
        // failure. No retryAdvised — re-asking won't fix the parser.
        return MuseProbe(helpText: "Muse's usage endpoint returned an unreadable response. Local Muse stats are still shown.")
    }
    let body = payload as? JSONObject
    let tierHint = Py.textOr(body?["subs_tier_name"])
    guard let usage = body?["subs_usage"] as? JSONObject else {
        // PAYG account: key mints fine but there is no subscription window to
        // meter. Local metering is the whole story — stay silent, not an error.
        if let active = body?["is_subs_active"], isJSONBool(active) {
            if (active as! NSNumber).boolValue == false { return MuseProbe(payg: true) }
            // Active plan without windows (Muse Code Power Usage): the steady
            // answer, not a snapshot about to appear. Keep the tier, stay silent.
            return MuseProbe(tierLabel: tierHint, silent: true)
        }
        return MuseProbe(tierLabel: tierHint, helpText: "Muse's usage endpoint returned no usage. Local Muse stats are still shown.")
    }
    var limits: [JSONObject] = []
    let windowValue = Py.truthy(usage["window"]) ? usage["window"] : [:] as JSONObject
    if let window = windowValue as? JSONObject, window["used_percent"] != nil, !(window["used_percent"] is NSNull) {
        let percent = percentNumber(window["used_percent"])
        if percent >= 0 {
            let mins = number(window["window_duration_mins"])
            let label = mins >= 60 && mins % 60 == 0 ? "Session (\(mins / 60)-hour)" : (mins > 0 ? "Session (\(mins)m)" : "Session")
            limits.append(["label": label, "percent": percent, "resetsAt": normalizeResetAt(window["resets_at"])])
        }
    }
    let weeklyValue = Py.truthy(usage["weekly"]) ? usage["weekly"] : [:] as JSONObject
    if let weekly = weeklyValue as? JSONObject, weekly["used_percent"] != nil, !(weekly["used_percent"] is NSNull) {
        let percent = percentNumber(weekly["used_percent"])
        if percent >= 0 {
            limits.append(["label": "Weekly (7-day)", "percent": percent, "resetsAt": normalizeResetAt(weekly["resets_at"])])
        }
    }
    if limits.isEmpty {
        return MuseProbe(tierLabel: tierHint, helpText: "Muse's usage endpoint returned no limits. Local Muse stats are still shown.")
    }
    return MuseProbe(ok: true, limits: limits, tierLabel: tierHint)
}

private struct MuseLimits {
    var limits: [JSONObject] = []
    var tierLabel = ""
    var usageStatusText = ""
    var authHelpText = ""
    var stale = false
    var fetchedAtMs: Int64 = 0
    var signedIn = false
    var retryAdvised = false
}

private func collectLimits(_ force: Bool) async -> MuseLimits {
    var result = MuseLimits()
    let accessToken = readAccessToken()
    if accessToken.isEmpty {
        // No login. Muse Spark used only through opencode's meta provider signs
        // in with a Model API key, not `muse login`, so that alone is no reason
        // to ask for one; the Muse CLI's own home on this machine is.
        if Paths.isDir(museConfigDir()) || Paths.isDir(museSessionsRoot()) {
            result.usageStatusText = Status.waitingForAuth
            result.authHelpText = "Run `muse login` to show Muse's session and weekly limits."
        }
        return result
    }
    result.signedIn = true

    // Keyed by who the token signs in as (the JWT's subject when it is one), so
    // a machine signed in to someone else never shows the last one's windows,
    // and a refreshed token keeps the same cache.
    let cache = LimitsCache(AGENT_ID, JWT.accountKey(accessToken))
    let fallback = cache.limits, fetchedAt = cache.fetchedAt
    result.tierLabel = Py.textOr(cache.data["tierLabel"])

    // Minting is idempotent and cheap, so the reuse only absorbs repeated
    // panel opens. A plan without windows is an answer too.
    if cache.fresh(force, allowEmpty: true) {
        result.limits = fallback
        result.fetchedAtMs = fallback.isEmpty ? 0 : fetchedAt
        return result
    }

    let probe = await probeKey(accessToken)
    if probe.ok {
        result.limits = probe.limits
        if !probe.tierLabel.isEmpty { result.tierLabel = probe.tierLabel }
        result.fetchedAtMs = cache.save(probe.limits, extra: ["tierLabel": result.tierLabel])
        return result
    }
    if probe.transport { result.retryAdvised = true }
    if probe.payg || probe.silent {
        // Authenticated PAYG names no plan; an active plan without windows keeps
        // its name. Either way local metering stands alone, silent, and the
        // cached windows go with the old plan, so a later failed check can't
        // bring them back.
        result.tierLabel = probe.payg ? "" : (probe.tierLabel.isEmpty ? result.tierLabel : probe.tierLabel)
        cache.save([], extra: ["tierLabel": result.tierLabel, "noWindows": true])
        return result
    }
    result.limits = fallback
    result.stale = true
    result.fetchedAtMs = fallback.isEmpty ? 0 : fetchedAt
    if probe.expired {
        result.usageStatusText = Status.signInExpired
        result.authHelpText = probe.helpText
    } else if fallback.isEmpty {
        result.usageStatusText = Status.limitsUnavailable(AGENT_NAME)
        result.authHelpText = probe.helpText
        if !probe.tierLabel.isEmpty { result.tierLabel = probe.tierLabel }
    }
    return result
}

public struct MuseCollector: Collector {
    public let id = AGENT_ID
    public let name = AGENT_NAME
    public init() {}

    static func runLocalScans() -> (JSONObject, Bool) {
        let stats = Stats()
        let (indexed, indexRead) = scanSessionIndex(stats)
        let nativeRead = scanNativeSessions(stats, indexed)
        let complete = scanSharedStores(stats)
        return (stats.snapshot(), complete && indexRead && nativeRead)
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        // The digest covers every data path the scan reads.
        let sources = [Paths.home.path, museSessionsRoot().path, OpenCode.db.path] + Pi.sessionRoots().map(\.path)
        let (stats, _) = cachedScan(AGENT_ID, sources: sources, maxAge: options.scanMaxAge,
                                    match: ["museSchema": CACHE_SCHEMA_VERSION], Self.runLocalScans)
        let limits = await collectLimits(options.force)
        var record = baseRecord(AGENT_ID, AGENT_NAME, [
            // A sign-in shows even before its first session or window, and so
            // does a Muse CLI waiting for one.
            "ready": number(stats["totalPrompts"]) > 0 || !limits.limits.isEmpty || limits.signedIn || !limits.usageStatusText.isEmpty,
            // A sign-in with no sessions here has no local stats to show.
            "hasLocalStats": number(stats["totalSessions"]) > 0 || number(stats["totalPrompts"]) > 0 || !obj(stats["modelUsage"]).isEmpty,
            // Prompts and sessions are counted, so the panel shows them in tooltips.
            "hasPromptStats": true,
            "tierLabel": limits.tierLabel,
            "limits": limits.limits,
            "limitsStale": limits.stale,
            "limitsFetchedAt": limits.fetchedAtMs,
            "usageStatusText": limits.usageStatusText,
            "authHelpText": limits.authHelpText,
        ])
        record.merge(stats) { _, new in new }
        if limits.retryAdvised { record["retryAdvised"] = true }
        return record
    }
}
