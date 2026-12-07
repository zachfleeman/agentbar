import Foundation
import AgentBarCore

// Collect Grok usage into one display-ready JSON record
//.
//
// The plan comes from the settings Grok caches from xAI, and the limit from the
// credits endpoint the Grok CLI itself reads for its /usage view, asked with
// each account's own sign-in. Sessions come from the summary Grok keeps beside
// each session, and tokens and prompts from its usage.json, the ledger `grok
// usage` prints: one entry per finished turn, with when it ended and its tokens
// by model.

public struct GrokCollector: Collector {
    public let id = "grok"
    public let name = "Grok"
    public init() {}

    static let authHelp = "Start Grok, or run `grok login`, to sign in."
    static let creditsURL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
    // A unified-billing account counts its usage against a monthly quota,
    // which the same endpoint answers without the credits format.
    static let monthlyURL = "https://cli-chat-proxy.grok.com/v1/billing"
    // Grok's docs give a saved sign-in 30 days; a refresh token older than
    // that can't renew the access token, so it no longer counts as signed in.
    static let refreshLifetimeSeconds: Double = 30 * 24 * 3600

    struct Unreadable: Error {}

    /// An ISO time; one without a zone is UTC.
    static func parseTime(_ value: Any?) -> Date? {
        let text = value as? String ?? str(value)
        return ISOTime.parse(text, assumeUTC: true)
    }

    // The home Grok uses when nothing selects an account: GROK_HOME when set,
    // as the CLI itself reads it, else ~/.grok.
    static var defaultHome: URL { Env.get("GROK_HOME").map(Paths.expand) ?? Paths.home.appendingPathComponent(".grok") }

    // The local day a session or turn was active on, or nil to skip it: a
    // missing time is no activity here, and one localDay() can't trust (out of
    // range, before 2000 or after 2100) counts nowhere. A time without a zone
    // is UTC, as parseTime() reads it.
    static func activeDay(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if value is String, let parsed = parseTime(value) {
            let year = Calendar.current.component(.year, from: parsed)
            return (2000...2100).contains(year) ? Day.string(parsed) : nil
        }
        return localDay(value)
    }

    // Every session under <home>/sessions/<folder>/<session>/: its summary
    // says when it was last active, and its usage.json lists each finished
    // turn with its tokens by model, one turn per typed prompt. Added accounts
    // link their sessions to the primary's, so this covers all of them. Grok
    // counts cached input inside inputTokens; the record keeps the two apart,
    // as the other collectors do.
    //
    // A fork's usage.json repeats its source's turns verbatim before its own,
    // so a turn already seen (same end time, same tokens) counts once. A
    // subagent's turns are tokens it spent, but its prompts came from the
    // parent agent, not the person typing. The summary's num_messages counts
    // system and assistant messages, inherited ones too, so it is no prompt
    // count.
    static func localStats(_ home: URL) -> JSONObject {
        let today = Day.today
        let week = Day.recent
        var prompts = 0, sessions = 0, todaySessions = 0, todayPrompts = 0, todayTokens = 0
        var days = Set<String>()
        var byDay = Dictionary(uniqueKeysWithValues: week.map { ($0, 0) })
        var todayByModel: [String: Int] = [:]
        var models: [String: [String: Int]] = [:]
        var seen = Set<Data>()
        let fm = FileManager.default
        let root = home.appendingPathComponent("sessions")
        var sessionDirs: [URL] = []
        for folder in ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted() {
            let dir = root.appendingPathComponent(folder)
            guard Paths.isDir(dir) else { continue }
            for name in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() {
                let session = dir.appendingPathComponent(name)
                if Paths.isDir(session) { sessionDirs.append(session) }
            }
        }
        for session in sessionDirs {
            let summaryURL = session.appendingPathComponent("summary.json")
            var subagent = false
            if let data = try? Data(contentsOf: summaryURL), let summary = parseJSON(data) as? JSONObject {
                subagent = str(summary["session_kind"]).hasPrefix("subagent")
                if let day = activeDay(summary["last_active_at"]) {
                    sessions += 1
                    days.insert(day)
                    if day == today { todaySessions += 1 }
                }
            }
            let usage = readJSON(session.appendingPathComponent("usage.json"))
            for item in arr(usage["turns"]) {
                guard let turn = item as? JSONObject, let day = activeDay(turn["endedAt"]) else { continue }
                let pair: [Any] = [turn["endedAt"] ?? NSNull(), turn["modelUsage"] ?? NSNull()]
                let copy = (try? JSONSerialization.data(withJSONObject: sanitizeFinite(pair), options: [.sortedKeys, .fragmentsAllowed])) ?? Data()
                if seen.contains(copy) { continue }
                seen.insert(copy)
                days.insert(day)
                if !subagent {
                    prompts += 1
                    if day == today { todayPrompts += 1 }
                }
                for (model, value) in obj(turn["modelUsage"]) {
                    guard let bucket = value as? JSONObject else { continue }
                    // Grok's totalTokens leaves cache writes out; counting
                    // them here keeps the day's total equal to the sum of its
                    // model's buckets.
                    let cached = tokenCount(bucket["cachedReadTokens"])
                    let uncached = max(0, tokenCount(bucket["inputTokens"]) - cached)
                    let output = tokenCount(bucket["outputTokens"])
                    let created = tokenCount(bucket["cacheCreationTokens"])
                    let tokens = uncached + cached + output + created
                    var totals = models[model] ?? emptyBucket()
                    totals["inputTokens"]! += uncached
                    totals["outputTokens"]! += output
                    totals["cacheReadInputTokens"]! += cached
                    totals["cacheCreationInputTokens"]! += created
                    models[model] = totals
                    if byDay[day] != nil { byDay[day]! += tokens }
                    if day == today {
                        todayTokens += tokens
                        todayByModel[model, default: 0] += tokens
                    }
                }
            }
        }
        return [
            "hasLocalStats": sessions > 0,
            "todayPrompts": todayPrompts,
            "todaySessions": todaySessions,
            "todayTotalTokens": todayTokens,
            "todayTokensByModel": todayByModel,
            "recentDays": week.map { ["date": $0, "messageCount": byDay[$0]!] as JSONObject },
            "totalPrompts": prompts,
            "totalSessions": sessions,
            "activeDays": days.count,
            "activeDates": days.sorted(),
            "modelUsage": models,
        ]
    }

    // One login per issuer in auth.json; the first (in file order) is the
    // CLI's own.
    static func login(_ home: URL) -> JSONObject {
        let url = home.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url), let auth = parseJSON(data) as? JSONObject else { return [:] }
        for key in orderedTopLevelKeys(data) {
            if let entry = auth[key] as? JSONObject { return entry }
        }
        return [:]
    }

    static func plan(_ home: URL) -> String {
        let cached = readJSON(home.appendingPathComponent("settings_cache.json"))
        let raw = cached["payload"]
        let payload: String
        if raw == nil || raw is NSNull || (raw as? String) == "" { payload = "{}" } else if let s = raw as? String { payload = s } else { return "" }
        guard let parsed = parseJSON(Data(payload.utf8)) else { return "" }
        let settings = obj(obj(parsed)["settings"])
        return str(settings["subscription_tier_display"])
    }

    // A percentage or amount from xAI's answer: a number, or a money field's
    // {"val": n}, whose val protobuf JSON leaves out when it's zero.
    static func amount(_ raw: Any?) throws -> Double {
        var value = raw
        if let dict = value as? JSONObject {
            let val = dict["val"]
            value = pyTruthy(val) ? val : NSNumber(value: 0)
        }
        if isJSONBool(value) { throw Unreadable() }
        let number: Double
        if let n = jsonNumber(value) { number = n }
        else if let s = value as? String, let n = Double(s.trimmingCharacters(in: .whitespaces)) { number = n }
        else { throw Unreadable() }
        // NaN would pass any clamp as 100%; a number that isn't one is no answer.
        guard number.isFinite else { throw Unreadable() }
        return number
    }

    // The credits answer as one limit window: how much of this period's
    // included usage is gone, and when the period ends. The answer is protobuf
    // JSON, which leaves out a field holding zero, so a period with nothing
    // used yet has no percentage at all. A unified-billing account leaves it
    // out too, its usage counted against the monthly quota instead, so it has
    // no window here (nil); and a period already over without one says nothing
    // about this one. A unified-billing account with no monthly quota yet has
    // only this window, read as 0% used (unified false).
    static func creditsLimit(_ data: Any, unified: Bool = true) throws -> JSONObject? {
        guard let config = (data as? JSONObject)?["config"] as? JSONObject,
              let period = config["currentPeriod"] as? JSONObject, period["end"] != nil else { throw Unreadable() }
        let ends = parseTime(period["end"])
        var used: Any? = config["creditUsagePercent"]
        if used == nil || used is NSNull {
            if unified && isJSONBool(config["isUnifiedBillingUser"]) && (config["isUnifiedBillingUser"] as! NSNumber).boolValue { return nil }
            guard let ends else { throw Unreadable() }
            if ends.timeIntervalSince1970 <= Date().timeIntervalSince1970 { throw Unreadable() }
            used = NSNumber(value: 0)
        }
        guard let ends else { throw Unreadable() }
        return [
            "label": str(period["type"]).contains("WEEK") ? "Weekly" : "Monthly",
            "percent": max(0.0, min(1.0, try amount(used) / 100)),
            "resetsAt": ISOTime.string(ends),
        ]
    }

    // The monthly answer as one limit window: how much of the month's included
    // quota is used, and when the billing period ends.
    static func monthlyLimit(_ data: Any) throws -> JSONObject {
        guard let config = (data as? JSONObject)?["config"] as? JSONObject, config["monthlyLimit"] != nil, config["used"] != nil,
              config["billingPeriodEnd"] != nil else { throw Unreadable() }
        let quota = try amount(config["monthlyLimit"])
        if quota <= 0 { throw Unreadable() }
        let used = try amount(config["used"])
        guard let ends = parseTime(config["billingPeriodEnd"]) else { throw Unreadable() }
        return ["label": "Monthly", "percent": max(0.0, min(1.0, used / quota)), "resetsAt": ISOTime.string(ends)]
    }

    static func isTrue(_ value: Any?) -> Bool { isJSONBool(value) && (value as! NSNumber).boolValue }

    static func collectLimits(_ home: URL, _ key: String, _ force: Bool) async -> LimitsResult {
        var result = LimitsResult()
        result.authHelpText = authHelp
        let entry = login(home)
        let token = str(entry["key"])
        if token.isEmpty {
            result.usageStatusText = Status.waitingForAuth
            return result
        }

        // A kept window whose reset has passed starts over empty. Its next
        // reset is xAI's to say, so it stays unknown until a probe answers.
        let cache = LimitsCache("grok", key)
        let (fallback, keptAt) = cache.kept()
        result.fetchedAtMs = keptAt

        if let expires = parseTime(entry["expires_at"]), expires.timeIntervalSince1970 <= Date().timeIntervalSince1970 {
            result.limits = fallback
            // The access token lives six hours and Grok mints a new one from
            // its refresh token whenever it starts, so a lapsed one is routine,
            // not a sign-out: the limits are paused, the last numbers kept as
            // stale, until Grok runs again. Only a refresh token past its 30
            // days is a sign-in to redo.
            if pyTruthy(entry["refresh_token"]) && Date().timeIntervalSince1970 - expires.timeIntervalSince1970 < refreshLifetimeSeconds {
                result.usageStatusText = Status.limitsPaused
                result.authHelpText = "Grok's access token has lapsed"
                    + (fallback.isEmpty ? "." : " — showing the last known limits.")
                    + " Start Grok to refresh it; signing in again is not needed."
            } else {
                result.usageStatusText = Status.signInExpired
                result.authHelpText = "Grok's saved sign-in expired. Start Grok to refresh it."
            }
            return result
        }

        // A panel opened and shut repeatedly reuses an answer this recent
        // rather than asking xAI again.
        if cache.fresh(force) {
            result.limits = fallback
            result.live = true
            result.authHelpText = ""
            return result
        }

        let headers = ["Authorization": "Bearer \(token)", "Accept": "application/json"]
        var limits: [JSONObject] = []
        do {
            let credits = try await HTTP.json(HTTP.request(creditsURL, headers: headers), timeout: 8)
            if let weekly = try creditsLimit(credits) {
                limits = [weekly]
                // A unified-billing account can carry both: the weekly credits
                // and the monthly included quota, which Grok's own /usage shows
                // side by side. The weekly window stands on its own when the
                // monthly one won't come.
                if isTrue(obj(obj(credits)["config"])["isUnifiedBillingUser"]) && str(weekly["label"]) == "Weekly" {
                    if let monthly = try? await HTTP.json(HTTP.request(monthlyURL, headers: headers), timeout: 8),
                       let window = try? monthlyLimit(monthly) {
                        limits.append(window)
                    }
                }
            } else {
                let monthly = try await HTTP.json(HTTP.request(monthlyURL, headers: headers), timeout: 8)
                // A new unified-billing account answers a monthly quota of
                // zero; its weekly window, with nothing used yet, is the limit
                // it has. Any other answer that can't be read is no answer,
                // keeping the last as stale.
                guard let config = (monthly as? JSONObject)?["config"] as? JSONObject, config["monthlyLimit"] != nil else { throw Unreadable() }
                if try amount(config["monthlyLimit"]) <= 0 {
                    guard let window = try creditsLimit(credits, unified: false) else { throw Unreadable() }
                    limits = [window]
                } else {
                    limits = [try monthlyLimit(monthly)]
                }
            }
        } catch let error as HttpError {
            if error.status == 401 || error.status == 403 {
                // The token was turned away before it lapsed: a sign-in to redo.
                result.usageStatusText = Status.signInExpired
                result.authHelpText = "xAI refused Grok's saved sign-in. Start Grok, or run `grok login`, to sign in again."
            } else if error.status != 0 {
                result.authHelpText = "Grok's usage endpoint returned status \(error.status). Local Grok stats are still shown."
            } else if error.transport {
                // No server answered at all (no route, no DNS, a timeout), often
                // a network not up yet after login, so the panel asks again
                // soon. Any real answer, an error status included, is a server
                // to stop pestering.
                result.retryAdvised = true
                result.authHelpText = "Couldn't reach Grok's usage endpoint. Retrying shortly. Local Grok stats are still shown."
            } else {
                result.authHelpText = "Grok's usage endpoint answered without a usable limit. Local Grok stats are still shown."
            }
        } catch {
            result.authHelpText = "Grok's usage endpoint answered without a usable limit. Local Grok stats are still shown."
        }

        if !limits.isEmpty {
            result.limits = limits
            result.live = true
            result.fetchedAtMs = cache.save(limits)
            result.authHelpText = ""
        } else {
            result.limits = fallback
            if result.usageStatusText.isEmpty && result.limits.isEmpty {
                result.usageStatusText = Status.limitsUnavailable("Grok")
            }
        }
        return result
    }

    static func homeOf(_ account: JSONObject) -> URL {
        let home = str(account["home"])
        return home.isEmpty ? Paths.home.appendingPathComponent(".grok") : Paths.expand(home)
    }

    // Keyed by who the home is signed in as, so a home signed in to someone
    // else never shows the last one's numbers.
    static func cacheKey(_ home: URL, _ fallback: String) -> String {
        let user = str(login(home)["user_id"]).cacheSafe
        return user.isEmpty ? fallback : user
    }

    static func accountLimits(_ account: JSONObject, _ force: Bool) async -> JSONObject {
        let home = homeOf(account)
        let limits = await collectLimits(home, cacheKey(home, str(account["id"])), force)
        let email = str(login(home)["email"])
        return Accounts.entry(account, limits: limits, plan: plan(home), extra: email.isEmpty ? [:] : ["email": email])
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let registered = Accounts.registered(id)
        var accounts: [JSONObject] = []
        for account in registered { accounts.append(await Self.accountLimits(account, options.force)) }
        let current = accounts.first { $0["active"] as? Bool == true }
        var tier: String, accountName: String
        var limits: [JSONObject], status: String, help: String, retry: Bool
        var stale: Bool, fetchedAt: Int64
        if let current {
            tier = str(current["plan"])
            accountName = str(current["email"])
            limits = current["limits"] as? [JSONObject] ?? []
            status = str(current["usageStatusText"])
            help = str(current["authHelpText"])
            retry = current["retryAdvised"] as? Bool ?? false
            stale = current["stale"] as? Bool ?? false
            fetchedAt = current["fetchedAt"] as? Int64 ?? 0
        } else {
            let home = Self.defaultHome
            tier = Self.plan(home)
            accountName = str(Self.login(home)["email"])
            let result = await Self.collectLimits(home, Self.cacheKey(home, "main"), options.force)
            limits = result.limits
            status = result.usageStatusText
            help = result.authHelpText
            retry = result.retryAdvised
            stale = !result.live && !result.limits.isEmpty
            fetchedAt = result.fetchedAtMs
        }

        // With accounts registered, the primary is ~/.grok by definition.
        let statsHome = accounts.isEmpty ? Self.defaultHome : Paths.home.appendingPathComponent(".grok")
        let (stats, _) = cachedScan(id, sources: [statsHome.path], maxAge: options.scanMaxAge) { (Self.localStats(statsHome), true) }
        // In use here once someone signed in or ran a session; otherwise an
        // empty record, which the panel skips.
        let inUse = !accounts.isEmpty || !Self.login(statsHome).isEmpty || number(stats["totalSessions"]) > 0
        // A missing sign-in is only news where Grok has been set up: a machine
        // with no Grok home at all says nothing.
        if !inUse && !Paths.exists(statsHome) && limits.isEmpty {
            limits = []; status = ""; help = ""; retry = false
            stale = false; fetchedAt = 0
        }
        var record = baseRecord(id, name, [
            "ready": inUse,
            "tierLabel": tier,
            "usageStatusText": status,
            "authHelpText": help,
            "limits": limits,
            "limitsStale": stale,
            "limitsFetchedAt": fetchedAt,
        ])
        if !accountName.isEmpty && inUse { record["accountName"] = accountName }
        if retry { record["retryAdvised"] = true }
        record.merge(stats) { _, new in new }
        if !accounts.isEmpty {
            record["accountSwitch"] = registered[0]["switch"]
            record["accounts"] = accounts
        }
        return record
    }
}

/// The keys of a JSON object's top level, in the order the text lists them
/// (Python's dicts keep it; JSONSerialization's don't).
func orderedTopLevelKeys(_ data: Data) -> [String] {
    let bytes = [UInt8](data)
    var keys: [String] = []
    var depth = 0
    var i = 0
    var expectKey = false
    while i < bytes.count {
        let c = bytes[i]
        if c == UInt8(ascii: "\"") {
            var j = i + 1
            while j < bytes.count && bytes[j] != UInt8(ascii: "\"") { j += bytes[j] == UInt8(ascii: "\\") ? 2 : 1 }
            if depth == 1 && expectKey, j < bytes.count,
               let s = parseJSON(Data(bytes[i...j])) as? String {
                keys.append(s)
                expectKey = false
            }
            i = j + 1
            continue
        }
        switch c {
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            depth += 1
            if depth == 1 && c == UInt8(ascii: "{") { expectKey = true }
        case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
        case UInt8(ascii: ","): if depth == 1 { expectKey = true }
        default: break
        }
        i += 1
    }
    return keys
}

/// Python's truthiness of a parsed JSON value.
func pyTruthy(_ value: Any?) -> Bool {
    switch value {
    case nil, is NSNull: return false
    case let s as String: return !s.isEmpty
    case let d as [String: Any]: return !d.isEmpty
    case let a as [Any]: return !a.isEmpty
    case let n as NSNumber: return n.doubleValue != 0
    default: return true
    }
}
