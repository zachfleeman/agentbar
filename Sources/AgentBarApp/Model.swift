import Foundation

// The usage record as the panel reads it (upstream Main.qml's
// displayProvider normalizes the same fields, spec §1.4). Decoding is
// lenient: a field of the wrong shape reads as empty, and one bad record
// never costs the others.

/// One `limits[]` entry, raw: the percent may be NaN or negative (the entry
/// is then dropped when windows are built, §3.1) and `resetsAt` stays text.
struct LimitEntry: Hashable, Sendable {
    var label: String
    var title: String
    var percent: Double
    var resetsAt: String
}

struct ResetCredits: Hashable, Sendable {
    var available: Double
    var nextExpiresAt: String
}

struct Balance: Hashable, Sendable {
    var remaining: Double
    var funded: Double
    var spent: Double
    var currency: String
    var estimated: Bool
}

struct Spend: Hashable, Sendable {
    var amount: Double
    var cap: Double
    var currency: String
    /// 30 entries, today last.
    var days: [Double]
    /// The last day's date, "YYYY-MM-DD".
    var through: String
    /// Days are UTC days (Fireworks), not local.
    var utc: Bool
    /// Summed from local sessions: shown with "≈".
    var estimated: Bool
}

struct AccountInfo: Hashable, Sendable {
    var id: String
    var label: String
    var email: String
    var plan: String
    var active: Bool
    var primary: Bool
    var limits: [LimitEntry]
    var stale: Bool
    var fetchedAt: Double
    var usageStatusText: String
    var authHelpText: String
    var resetCredits: ResetCredits?
    var retryAdvised: Bool
}

struct ModelBucket: Hashable, Sendable {
    var inputTokens = 0, outputTokens = 0, cacheReadInputTokens = 0, cacheCreationInputTokens = 0
    var total: Int { inputTokens + outputTokens + cacheReadInputTokens + cacheCreationInputTokens }
}

struct DayCount: Hashable, Sendable {
    var date: String
    /// Upstream's name; it holds tokens.
    var messageCount: Int
}

/// The stat fields: from the record, or from the sync aggregate (§1.10)
/// when the agent is synced.
struct UsageStats: Hashable, Sendable {
    var providerName = ""
    var ready = false
    var hasLocalStats = true
    var hasPromptStats = true
    var scope = "device"
    var todayPrompts = 0
    var todaySessions = 0
    var todayTotalTokens = 0
    var todayTokensByModel: [String: Int] = [:]
    var recentDays: [DayCount] = []
    var totalPrompts = 0
    var totalSessions = 0
    var activeDays = 0
    var activeDates: [String] = []
    var modelUsage: [String: ModelBucket] = [:]
    /// Aggregate only.
    var deviceCount = 0
}

struct UsageRecord: Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var ready: Bool
    var tierLabel: String
    var accountName: String
    var usageStatusText: String
    var authHelpText: String
    var limits: [LimitEntry]
    var limitsStale: Bool
    var limitsFetchedAt: Double
    var retryAdvised: Bool
    var balance: Balance?
    var spend: Spend?
    var accounts: [AccountInfo]
    /// `accountSwitch.threshold`, default 95.
    var switchThreshold: Double
    var resetCredits: ResetCredits?
    var stats: UsageStats
}

// MARK: - JavaScript-like readers

/// `Number(v)`: NaN for missing or unparseable values.
func jsNumber(_ v: Any?) -> Double {
    switch v {
    case nil: return .nan
    case is NSNull: return 0
    case let n as NSNumber:
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? 1 : 0 }
        return n.doubleValue
    case let s as String:
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? 0 : (Double(t) ?? .nan)
    default: return .nan
    }
}

/// `num(v)` = `Number(v || 0)`, rounded when finite, else 0.
func jsNum(_ v: Any?) -> Int {
    let d = jsNumber(v)
    guard d.isFinite, abs(d) < 1e15 else { return 0 }
    return Int(d.rounded())
}

/// `String(v || "")`.
func jsString(_ v: Any?) -> String {
    switch v {
    case let s as String: return s
    case let n as NSNumber:
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "" }
        return n.doubleValue == 0 ? "" : Fmt.number(n.doubleValue)
    default: return ""
    }
}

private func isTrue(_ v: Any?) -> Bool {
    guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
    return n.boolValue
}
/// `v !== false`.
private func notFalse(_ v: Any?) -> Bool {
    guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return true }
    return n.boolValue
}
private func dict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
private func list(_ v: Any?) -> [Any] { v as? [Any] ?? [] }

/// JavaScript's `Date.parse` for the ISO stamps collectors write, in ms;
/// NaN when unparseable.
func parseDateMs(_ text: String) -> Double {
    guard let d = parseDate(text) else { return .nan }
    return d.timeIntervalSince1970 * 1000
}

func parseDate(_ text: String) -> Date? {
    let text = text.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: text) { return d }
    f.formatOptions = [.withInternetDateTime]
    if let d = f.date(from: text) { return d }
    // Python isoformat with microseconds and +00:00.
    if let r = text.range(of: #"\.\d+"#, options: .regularExpression) {
        var trimmed = text
        let frac = Double("0" + text[r]) ?? 0
        trimmed.removeSubrange(r)
        return f.date(from: trimmed)?.addingTimeInterval(frac)
    }
    // A bare date is UTC midnight, as in JavaScript.
    f.formatOptions = [.withFullDate]
    return f.date(from: text)
}

func parseLimits(_ v: Any?) -> [LimitEntry] {
    list(v).compactMap { $0 as? [String: Any] }.map {
        LimitEntry(label: jsString($0["label"]), title: jsString($0["title"]),
                   percent: jsNumber($0["percent"]), resetsAt: jsString($0["resetsAt"]))
    }
}

func parseResetCredits(_ v: Any?) -> ResetCredits? {
    guard let raw = v as? [String: Any] else { return nil }
    return ResetCredits(available: jsNumber(raw["available"]), nextExpiresAt: jsString(raw["nextExpiresAt"]))
}

/// `balanceValue` (§1.4).
func parseBalance(_ v: Any?) -> Balance? {
    guard let raw = v as? [String: Any] else { return nil }
    let remaining = jsNumber(raw["remaining"])
    guard remaining.isFinite, remaining >= 0 else { return nil }
    let funded = jsNumber(raw["funded"])
    let spent = jsNumber(raw["spent"])
    return Balance(remaining: remaining, funded: funded.isFinite && funded > 0 ? funded : 0,
                   spent: max(0, spent.isFinite ? spent : 0),
                   currency: jsString(raw["currency"]).isEmpty ? "USD" : jsString(raw["currency"]),
                   estimated: isTrue(raw["estimated"]))
}

/// `spendValue` (§1.4).
func parseSpend(_ v: Any?) -> Spend? {
    guard let raw = v as? [String: Any] else { return nil }
    let amount = jsNumber(raw["amount"])
    guard amount.isFinite, amount >= 0 else { return nil }
    let cap = jsNumber(raw["cap"])
    let days: [Double] = (raw["days"] as? [Any])?.map { let d = jsNumber($0); return max(0, d.isFinite ? d : 0) } ?? []
    return Spend(amount: amount, cap: cap.isFinite && cap > 0 ? cap : 0,
                 currency: jsString(raw["currency"]).isEmpty ? "USD" : jsString(raw["currency"]),
                 days: days, through: jsString(raw["through"]), utc: isTrue(raw["utc"]), estimated: isTrue(raw["estimated"]))
}

/// The stat fields of a record or a snapshot provider entry.
func parseStats(_ json: [String: Any]) -> UsageStats {
    var s = UsageStats()
    s.providerName = jsString(json["providerName"])
    s.ready = isTrue(json["ready"])
    s.hasLocalStats = notFalse(json["hasLocalStats"])
    s.hasPromptStats = notFalse(json["hasPromptStats"])
    s.scope = jsString(json["scope"]).isEmpty ? "device" : jsString(json["scope"])
    s.todayPrompts = jsNum(json["todayPrompts"])
    s.todaySessions = jsNum(json["todaySessions"])
    s.todayTotalTokens = jsNum(json["todayTotalTokens"])
    s.todayTokensByModel = dict(json["todayTokensByModel"]).mapValues(jsNum)
    s.recentDays = list(json["recentDays"]).compactMap { $0 as? [String: Any] }.map {
        DayCount(date: jsString($0["date"]), messageCount: jsNum($0["messageCount"]))
    }
    s.totalPrompts = jsNum(json["totalPrompts"])
    s.totalSessions = jsNum(json["totalSessions"])
    s.activeDays = jsNum(json["activeDays"])
    s.activeDates = list(json["activeDates"]).map { jsString($0) }.filter { !$0.isEmpty }
    s.modelUsage = dict(json["modelUsage"]).mapValues {
        let m = dict($0)
        return ModelBucket(inputTokens: jsNum(m["inputTokens"]), outputTokens: jsNum(m["outputTokens"]),
                           cacheReadInputTokens: jsNum(m["cacheReadInputTokens"]),
                           cacheCreationInputTokens: jsNum(m["cacheCreationInputTokens"]))
    }
    s.deviceCount = jsNum(json["deviceCount"])
    return s
}

extension UsageRecord {
    init?(json: [String: Any]) {
        let id = jsString(json["id"])
        guard !id.isEmpty else { return nil }
        self.id = id
        name = jsString(json["name"]).isEmpty ? id : jsString(json["name"])
        ready = isTrue(json["ready"])
        tierLabel = jsString(json["tierLabel"])
        accountName = jsString(json["accountName"])
        usageStatusText = jsString(json["usageStatusText"])
        authHelpText = jsString(json["authHelpText"])
        limits = parseLimits(json["limits"])
        limitsStale = isTrue(json["limitsStale"])
        let fetched = jsNumber(json["limitsFetchedAt"])
        limitsFetchedAt = fetched.isFinite ? fetched.rounded() : 0
        retryAdvised = isTrue(json["retryAdvised"])
        balance = parseBalance(json["balance"])
        spend = parseSpend(json["spend"])
        accounts = list(json["accounts"]).compactMap { $0 as? [String: Any] }.map {
            let f = jsNumber($0["fetchedAt"])
            return AccountInfo(id: jsString($0["id"]), label: jsString($0["label"]), email: jsString($0["email"]),
                               plan: jsString($0["plan"]), active: isTrue($0["active"]), primary: isTrue($0["primary"]),
                               limits: parseLimits($0["limits"]), stale: isTrue($0["stale"]),
                               fetchedAt: f.isFinite ? f : 0,
                               usageStatusText: jsString($0["usageStatusText"]), authHelpText: jsString($0["authHelpText"]),
                               resetCredits: parseResetCredits($0["resetCredits"]), retryAdvised: isTrue($0["retryAdvised"]))
        }
        let threshold = jsNumber(dict(json["accountSwitch"])["threshold"])
        switchThreshold = threshold.isFinite && threshold != 0 ? threshold : 95
        resetCredits = parseResetCredits(json["resetCredits"])
        stats = parseStats(json)
        stats.providerName = name
        stats.ready = ready
    }
}

/// The parse with dedupe (§1.3): the record text minus its first
/// `"updatedAt": "…"`, so a reload that changes only the stamp is ignored.
func recordDedupeKey(_ text: String) -> String {
    guard let r = text.range(of: #""updatedAt"\s*:\s*"[^"]*""#, options: .regularExpression) else { return text }
    var t = text
    t.removeSubrange(r)
    return t
}
