import Foundation

/// One counted reply from a shared store, normalized (collectors.py UsageRow).
/// `session` is the session it counts toward; `prompts` how many typed
/// prompts it answered; `cost` dollars the store wrote beside it.
public struct UsageRow: Sendable, Hashable, Codable {
    public var day: String?
    public var session: String?
    public var provider: String
    public var model: String
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var prompts: Int
    public var cost: Double

    public init(day: String?, session: String?, provider: String, model: String, input: Int, output: Int,
                cacheRead: Int, cacheWrite: Int, prompts: Int = 1, cost: Double = 0) {
        self.day = day; self.session = session; self.provider = provider; self.model = model
        self.inputTokens = input; self.outputTokens = output; self.cacheRead = cacheRead; self.cacheWrite = cacheWrite
        self.prompts = prompts; self.cost = cost
    }

    public var totalTokens: Int { inputTokens + outputTokens + cacheRead + cacheWrite }
}

/// accept(provider, model, entry): whether a reply bills this collector.
public typealias Accept = @Sendable (_ provider: String, _ model: String, _ entry: JSONObject) -> Bool

/// Per-day and per-model totals of every counted reply, turned into the
/// record's stats fields by snapshot().
public final class Stats {
    public let today: String
    public let recentDates: [String]
    public private(set) var recent: [String: Int]
    public private(set) var todayPrompts = 0
    public private(set) var todayTokens = 0
    public private(set) var todaySessions = Set<String>()
    public private(set) var todayByModel: [String: Int] = [:]
    public private(set) var totalPrompts = 0
    public private(set) var sessions = Set<String>()
    public private(set) var activeDates = Set<String>()
    public private(set) var modelUsage: [String: [String: Int]] = [:]
    let spendDays: [String]
    var spendCosts: [String: Double]

    public init(today: String? = nil) {
        let end = today.flatMap(Day.parse) ?? Date()
        self.today = Day.string(end)
        recentDates = Day.window(ending: end, count: 7)
        recent = Dictionary(uniqueKeysWithValues: recentDates.map { ($0, 0) })
        spendDays = Day.window(ending: end, count: SPEND_DAYS)
        spendCosts = Dictionary(uniqueKeysWithValues: spendDays.map { ($0, 0.0) })
    }

    public func add(day: String?, session: String?, model: String, input: Int, output: Int,
                    cacheRead: Int, cacheWrite: Int, prompts: Int = 1, cost: Double = 0) {
        let total = input + output + cacheRead + cacheWrite
        if total <= 0 && prompts <= 0 { return }
        if let day, spendCosts[day] != nil { spendCosts[day]! += cost }
        totalPrompts += prompts
        if let session { sessions.insert(session) }
        if let day { activeDates.insert(day) }
        if total > 0 {
            var bucket = modelUsage[model] ?? emptyBucket()
            bucket["inputTokens"]! += input
            bucket["outputTokens"]! += output
            bucket["cacheReadInputTokens"]! += cacheRead
            bucket["cacheCreationInputTokens"]! += cacheWrite
            modelUsage[model] = bucket
        }
        if let day, recent[day] != nil { recent[day]! += total }
        if let day, day == today {
            todayPrompts += prompts
            if let session { todaySessions.insert(session) }
            todayTokens += total
            if total > 0 { todayByModel[model, default: 0] += total }
        }
    }

    /// Prompts a store books apart from their tokens. A count of 0 still
    /// says the session was in use that day.
    public func addPrompts(day: String?, session: String?, count: Int = 1) {
        totalPrompts += count
        if let session { sessions.insert(session) }
        if let day {
            activeDates.insert(day)
            if day == today {
                todayPrompts += count
                if let session { todaySessions.insert(session) }
            }
        }
    }

    /// A row from a shared reader under the model name the collector shows.
    public func addRow(_ row: UsageRow, model: String? = nil) {
        if row.totalTokens <= 0 {
            addPrompts(day: row.day, session: row.session, count: row.prompts)
            return
        }
        add(day: row.day, session: row.session, model: model ?? row.model, input: row.inputTokens, output: row.outputTokens,
            cacheRead: row.cacheRead, cacheWrite: row.cacheWrite, prompts: row.prompts, cost: row.cost)
    }

    /// The last 30 days' estimated spend from costs local stores wrote, or nil.
    public func spend() -> JSONObject? {
        let days = spendDays.map { (spendCosts[$0]! * 10000).rounded() / 10000 }
        guard days.contains(where: { $0 != 0 }) else { return nil }
        return ["amount": (days.reduce(0, +) * 10000).rounded() / 10000, "cap": 0.0, "currency": "USD",
                "days": days, "estimated": true, "through": spendDays.last!]
    }

    public func snapshotWithSpend() -> JSONObject {
        var s = snapshot()
        if let spend = spend() { s["spend"] = spend }
        return s
    }

    public func snapshot() -> JSONObject {
        [
            "todayPrompts": todayPrompts,
            "todaySessions": todaySessions.count,
            "todayTotalTokens": todayTokens,
            "todayTokensByModel": todayByModel,
            "recentDays": recentDates.map { ["date": $0, "messageCount": recent[$0]!] as JSONObject },
            "totalPrompts": totalPrompts,
            "totalSessions": sessions.count,
            "activeDays": activeDates.count,
            "activeDates": activeDates.sorted(),
            "modelUsage": modelUsage,
        ]
    }
}
