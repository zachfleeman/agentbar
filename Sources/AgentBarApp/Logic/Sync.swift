import Foundation

/// The panel's settings (§1.2), read from `Paths.settingsFile` with
/// upstream's rules (AgentBarCore's `Settings` clamps and parses a little
/// differently, so the app reads the raw keys itself).
struct PanelSettings: Equatable, Sendable {
    var refreshIntervalSec: Double = 900
    var syncOn = false
    var syncDir = ""
    var syncFileName = ""
    var syncDeviceId = ""
    /// `providers.<id>.enabled === false`.
    var disabled: Set<String> = []
    /// AgentBarCore's `hidden` list (`agentbar account remove` hides an agent
    /// there); it hides the line the same way.
    var hidden: Set<String> = []

    init() {}

    init(raw: [String: Any]) {
        let interval = jsNumber(raw["refreshIntervalSec"] ?? 900)
        refreshIntervalSec = max(30, interval.isFinite ? interval : 900)
        let mode = raw["syncMode"] ?? raw["syncEnabled"]
        syncOn = PanelSettings.truthy(mode)
        syncDir = jsString(raw["syncDir"])
        syncFileName = jsString(raw["syncFileName"])
        syncDeviceId = jsString(raw["syncDeviceId"])
        for (id, value) in (raw["providers"] as? [String: Any] ?? [:]) {
            if let n = (value as? [String: Any])?["enabled"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID(), !n.boolValue {
                disabled.insert(id)
            }
        }
        hidden = Set((raw["hidden"] as? [Any] ?? []).map { jsString($0) }.filter { !$0.isEmpty })
    }

    static func truthy(_ v: Any?) -> Bool {
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        let t = jsString(v).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["on", "enabled", "true", "yes", "1"].contains(t)
    }

    func enabled(_ id: String) -> Bool { !disabled.contains(id) && !hidden.contains(id) }
    var syncConfigured: Bool { syncOn && !syncDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// What the sync merge produced (§1.10).
struct SyncAggregate: Equatable, Sendable {
    var deviceCount = 0
    var devices: [String] = []
    var providers: [String: UsageStats] = [:]
}

enum Sync {
    static func expandPath(_ p: String, home: String) -> String {
        let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "" }
        if t == "~" { return home }
        if t.hasPrefix("~/") { return home + "/" + t.dropFirst(2) }
        if t.hasPrefix("$HOME/") { return home + "/" + t.dropFirst(6) }
        if !t.hasPrefix("/") { return home + "/" + t }
        return t
    }

    private static func clean(_ v: String) -> String {
        var v = v.replacingOccurrences(of: #"[^A-Za-z0-9_.-]+"#, with: "-", options: .regularExpression)
        v = v.replacingOccurrences(of: #"^[._-]+|[._-]+$"#, with: "", options: .regularExpression)
        return v
    }

    static func safeDeviceId(_ raw: String, hostName: () -> String) -> String {
        var v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { v = hostName() }
        v = clean(v)
        if v.isEmpty { return "device" }
        return String(v.prefix(80))
    }

    static func safeSnapshotFileName(_ rawFile: String, _ rawDevice: String, hostName: () -> String) -> String {
        let fallback = safeDeviceId(rawDevice, hostName: hostName) + ".json"
        var v = rawFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return fallback }
        v = clean((v as NSString).lastPathComponent)
        if v.isEmpty { return fallback }
        if !v.lowercased().hasSuffix(".json") { v += ".json" }
        if v.count > 100 { v = String(v.prefix(95)) + ".json" }
        return v
    }

    struct Target: Equatable { var path: String; var fileName: String; var deviceId: String }

    static func target(_ s: PanelSettings, home: String, hostName: () -> String) -> Target {
        let file = safeSnapshotFileName(s.syncFileName, s.syncDeviceId, hostName: hostName)
        var stem = file
        if let r = stem.range(of: #"\.json$"#, options: [.regularExpression, .caseInsensitive]) { stem.removeSubrange(r) }
        let device = safeDeviceId(s.syncDeviceId.trimmingCharacters(in: .whitespaces).isEmpty ? stem : s.syncDeviceId, hostName: hostName)
        return Target(path: expandPath(s.syncDir, home: home) + "/" + file, fileName: file, deviceId: device)
    }

    /// This machine's snapshot: enabled agents with a record.
    static func localSnapshot(_ records: [UsageRecord], enabled: (String) -> Bool, deviceId: String, now: Date) -> [String: Any] {
        var providers: [String: Any] = [:]
        for r in records where enabled(r.id) {
            let s = r.stats
            providers[r.id] = [
                "providerId": r.id, "providerName": r.name,
                "ready": r.ready, "hasLocalStats": s.hasLocalStats, "hasPromptStats": s.hasPromptStats,
                "scope": s.scope,
                "todayPrompts": s.todayPrompts, "todaySessions": s.todaySessions, "todayTotalTokens": s.todayTotalTokens,
                "todayTokensByModel": s.todayTokensByModel,
                "recentDays": s.recentDays.map { ["date": $0.date, "messageCount": $0.messageCount] as [String: Any] },
                "totalPrompts": s.totalPrompts, "totalSessions": s.totalSessions, "activeDays": s.activeDays,
                "activeDates": s.activeDates,
                "modelUsage": s.modelUsage.mapValues {
                    ["inputTokens": $0.inputTokens, "outputTokens": $0.outputTokens,
                     "cacheReadInputTokens": $0.cacheReadInputTokens, "cacheCreationInputTokens": $0.cacheCreationInputTokens]
                },
            ] as [String: Any]
        }
        return ["schemaVersion": 1, "deviceId": deviceId, "updatedAt": iso(now), "providers": providers]
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }

    /// The last 7 local dates, oldest first.
    static func lastSevenDates(now: Date, calendar: Calendar = .current) -> [String] {
        (0..<7).reversed().map { back in Fmt.ymd(calendar.date(byAdding: .day, value: -back, to: now) ?? now) }
    }

    /// aggregateSnapshots: additive for device scope, widest-wins for
    /// account scope; limits, balance, spend, plan and accounts never merge.
    static func aggregate(_ snapshots: [[String: Any]], now: Date, hostName: () -> String) -> SyncAggregate {
        let dates = lastSevenDates(now: now)
        struct Acc {
            var devices = Set<String>()
            var s = UsageStats()
            var activeDates = Set<String>()
            var recent: [String: Int] = [:]
        }
        var acc: [String: Acc] = [:]
        var order: [String] = []
        var devices = Set<String>()
        for snap in snapshots {
            let rawDevice = jsString(snap["deviceId"])
            let device = safeDeviceId(rawDevice.isEmpty ? "device" : rawDevice, hostName: hostName)
            devices.insert(device)
            for (id, value) in (snap["providers"] as? [String: Any] ?? [:]) {
                guard let st = value as? [String: Any] else { continue }
                if acc[id] == nil {
                    var a = Acc()
                    a.s.hasLocalStats = false
                    a.s.hasPromptStats = false
                    for d in dates { a.recent[d] = 0 }
                    acc[id] = a
                    order.append(id)
                }
                var a = acc[id]!
                let s = parseStats(st)
                a.devices.insert(device)
                if a.s.providerName.isEmpty { a.s.providerName = s.providerName }
                a.s.ready = a.s.ready || s.ready
                a.s.hasLocalStats = a.s.hasLocalStats || s.hasLocalStats
                a.s.hasPromptStats = a.s.hasPromptStats || s.hasPromptStats
                let additive = s.scope != "account"
                func combine(_ x: Int, _ y: Int) -> Int { additive ? x + y : max(x, y) }
                a.s.todayPrompts = combine(a.s.todayPrompts, s.todayPrompts)
                a.s.todaySessions = combine(a.s.todaySessions, s.todaySessions)
                a.s.todayTotalTokens = combine(a.s.todayTotalTokens, s.todayTotalTokens)
                a.s.totalPrompts = combine(a.s.totalPrompts, s.totalPrompts)
                a.s.totalSessions = combine(a.s.totalSessions, s.totalSessions)
                for d in s.activeDates { a.activeDates.insert(d) }
                a.s.activeDays = max(a.s.activeDays, s.activeDays)
                for (m, v) in s.todayTokensByModel { a.s.todayTokensByModel[m] = combine(a.s.todayTokensByModel[m] ?? 0, v) }
                for day in s.recentDays where a.recent[day.date] != nil {
                    a.recent[day.date] = combine(a.recent[day.date]!, day.messageCount)
                }
                for (model, b) in s.modelUsage {
                    var cur = a.s.modelUsage[model] ?? ModelBucket()
                    cur.inputTokens = combine(cur.inputTokens, b.inputTokens)
                    cur.outputTokens = combine(cur.outputTokens, b.outputTokens)
                    cur.cacheReadInputTokens = combine(cur.cacheReadInputTokens, b.cacheReadInputTokens)
                    cur.cacheCreationInputTokens = combine(cur.cacheCreationInputTokens, b.cacheCreationInputTokens)
                    a.s.modelUsage[model] = cur
                }
                acc[id] = a
            }
        }
        var out = SyncAggregate()
        out.devices = devices.sorted()
        out.deviceCount = devices.count
        for id in order {
            let a = acc[id]!
            var s = a.s
            s.ready = a.s.ready || !a.devices.isEmpty
            s.recentDays = dates.map { DayCount(date: $0, messageCount: a.recent[$0] ?? 0) }
            s.activeDays = max(a.s.activeDays, a.activeDates.count)
            s.activeDates = a.activeDates.sorted()
            s.deviceCount = a.devices.count
            if s.providerName.isEmpty { s.providerName = id }
            out.providers[id] = s
        }
        return out
    }
}
