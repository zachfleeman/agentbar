import Foundation

// The record contract. Collectors
// build it as a JSON object, as upstream does, so a port reads line for line
// against the Python; the app decodes it into `UsageRecord` (Model.swift).

public let SCAN_REUSE_SECONDS: Double = 20
public let LIMITS_ONLY_REUSE_SECONDS: Double = 900
public let PROBE_MIN_INTERVAL_SECONDS: Double = 15
public let SPEND_DAYS = 30

public func emptyBucket() -> [String: Int] {
    ["inputTokens": 0, "outputTokens": 0, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0]
}

/// The stats block with nothing in it: always present, zeroed.
public func emptyStats() -> JSONObject {
    [
        "todayPrompts": 0,
        "todaySessions": 0,
        "todayTotalTokens": 0,
        "todayTokensByModel": [String: Int](),
        "recentDays": Day.recent.map { ["date": $0, "messageCount": 0] as JSONObject },
        "totalPrompts": 0,
        "totalSessions": 0,
        "activeDays": 0,
        "activeDates": [String](),
        "modelUsage": [String: [String: Int]](),
    ]
}

/// A record with every field, empty stats, no limits and no balance: as it
/// stands, what a machine that doesn't use the agent prints (ready false, so
/// the panel skips it).
public func baseRecord(_ id: String, _ name: String, _ overrides: JSONObject = [:]) -> JSONObject {
    var record: JSONObject = [
        "schemaVersion": 1,
        "id": id,
        "name": name,
        "updatedAt": ISOTime.string(Date()),
        "ready": false,
        "hasLocalStats": false,
        "hasPromptStats": true,
        "tierLabel": "",
        "usageStatusText": "",
        "authHelpText": "",
        "limits": [JSONObject](),
        "limitsStale": false,
        "limitsFetchedAt": 0,
    ]
    record.merge(emptyStats()) { _, new in new }
    record.merge(overrides) { _, new in new }
    return record
}

/// The record as one line of JSON, NaN and infinity printed as 0.
public func encodeRecord(_ record: JSONObject) -> Data {
    var data = (try? JSONSerialization.data(withJSONObject: sanitizeFinite(record), options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    data.append(0x0A)
    return data
}

/// The panel's status vocabulary; collectors never invent another.
public enum Status {
    public static let healthy = ""
    public static let waitingForAuth = "Waiting for auth"
    public static let signInExpired = "Sign-in expired"
    public static let limitsPaused = "Limits paused"
    public static let balanceUnavailable = "Balance unavailable"
    public static let outOfCredits = "Out of credits"
    public static func limitsUnavailable(_ name: String) -> String { "\(name) limits unavailable" }
    public static func unavailable(_ name: String) -> String { "\(name) unavailable" }
}

/// One limit window: percent in 0...1, resetsAt ISO or "".
public func limitEntry(_ label: String, _ percent: Double, _ resetsAt: String, title: String? = nil) -> JSONObject {
    var entry: JSONObject = ["label": label, "percent": max(0, min(1, percent.isFinite ? percent : 0)), "resetsAt": resetsAt]
    if let title { entry["title"] = title }
    return entry
}

/// Merge two stats snapshots (claude's merge_stats): counts add, dates union.
public func mergeStats(_ base: JSONObject, _ extra: JSONObject) -> JSONObject {
    var merged = base
    for key in ["todayPrompts", "todaySessions", "todayTotalTokens", "totalPrompts", "totalSessions"] {
        merged[key] = number(base[key]) + number(extra[key])
    }
    var combined = (base["todayTokensByModel"] as? [String: Any] ?? [:]).mapValues { number($0) }
    for (model, count) in obj(extra["todayTokensByModel"]) { combined[model, default: 0] += number(count) }
    merged["todayTokensByModel"] = combined
    var usage: [String: [String: Int]] = [:]
    for source in [base, extra] {
        for (model, bucket) in obj(source["modelUsage"]) {
            var target = usage[model] ?? emptyBucket()
            for (field, count) in obj(bucket) { target[field, default: 0] += number(count) }
            usage[model] = target
        }
    }
    merged["modelUsage"] = usage
    var byDate: [String: Int] = [:]
    for source in [base, extra] {
        for day in arr(source["recentDays"]) {
            let d = obj(day)
            let date = str(d["date"])
            if !date.isEmpty { byDate[date, default: 0] += number(d["messageCount"]) }
        }
    }
    merged["recentDays"] = byDate.keys.sorted().map { ["date": $0, "messageCount": byDate[$0]!] as JSONObject }
    let dates = Set(arr(base["activeDates"]).map(str)).union(arr(extra["activeDates"]).map(str))
    merged["activeDates"] = dates.sorted()
    merged["activeDays"] = max(dates.count, number(base["activeDays"]), number(extra["activeDays"]))
    return merged
}
