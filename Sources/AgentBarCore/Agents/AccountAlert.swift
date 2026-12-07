import Foundation

// Limit alerts: when the
// active account crosses its threshold, a notification offers a switch to the
// account with the most room. The account never changes here; a person
// takes the switch.

public enum AccountAlert {
    public enum Decision: Equatable {
        case clear(release: Bool)
        case notify(alert: String, from: String, to: String, fromPeak: Double, toPeak: Double)
        case exhausted(alert: String, from: String, fromPeak: Double, soonest: Date?, soonestAccount: String?)
    }

    static func resetsAt(_ limit: JSONObject) -> Date?? {
        let raw = str(limit["resetsAt"])
        if raw.isEmpty { return .some(nil) }
        guard let date = ISOTime.parse(raw, assumeUTC: true) else { return nil }
        return .some(date)
    }

    static func windowOpen(_ limit: JSONObject, _ now: Date) -> Bool {
        guard let parsed = resetsAt(limit), let when = parsed else { return true }
        return when > now
    }

    static func percent(_ limit: JSONObject) -> Double? {
        guard let value = limit["percent"], !(value is Bool), let n = jsonNumber(value) else { return nil }
        return n
    }

    /// How spent an account is: its fullest window that hasn't reset yet, in
    /// percent. A window whose reset has passed counts as empty even when the
    /// numbers are stale, since that's exactly what a reset means. nil when
    /// nothing is known at all.
    public static func peak(_ limits: Any?, _ now: Date) -> Double? {
        guard let list = limits as? [Any] else { return nil }
        let known = list.compactMap { $0 as? JSONObject }.filter { percent($0) != nil }
        if known.isEmpty { return nil }
        let open = known.filter { windowOpen($0, now) }.map { percent($0)! * 100 }
        return open.max() ?? 0
    }

    static func nextReset(_ limits: Any?, _ now: Date) -> Date? {
        (limits as? [Any] ?? []).compactMap { $0 as? JSONObject }.compactMap { limit -> Date? in
            guard !str(limit["resetsAt"]).isEmpty, let when = ISOTime.parse(str(limit["resetsAt"]), assumeUTC: true), when > now else { return nil }
            return when
        }.min()
    }

    /// When an account over the threshold drops back under it: once every
    /// window holding it there has reset, which is the latest of those
    /// resets. nil when a blocking window never says.
    static func availableAt(_ limits: Any?, _ threshold: Double, _ now: Date) -> Date? {
        var latest: Date?
        for case let limit as JSONObject in limits as? [Any] ?? [] {
            guard let p = percent(limit) else { continue }
            if p * 100 < threshold || !windowOpen(limit, now) { continue }
            guard !str(limit["resetsAt"]).isEmpty, let when = ISOTime.parse(str(limit["resetsAt"]), assumeUTC: true) else { return nil }
            latest = latest.map { max($0, when) } ?? when
        }
        return latest
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(seconds / 60))
        let (hours, m) = (minutes / 60, minutes % 60)
        let (days, h) = (hours / 24, hours % 24)
        if days > 0 { return "\(days)d \(h)h" }
        if hours > 0 { return "\(hours)h \(m)m" }
        return "\(minutes)m"
    }

    /// The whole alert policy, with no I/O: given the registry and the per
    /// account limits from the usage record, what should be said.
    ///
    /// Only the active account crossing the threshold starts anything.
    /// `alert` remembers the last thing said, so the next refresh doesn't
    /// repeat it.
    ///
    /// Numbers kept from an earlier check may be out of date, but a parked
    /// account's sign-in lapses within hours and can't be checked again until
    /// a session runs in it. So a stale account is still a candidate: among
    /// accounts with room, one checked just now wins, but room comes first.
    /// An account within 15 points of the threshold is near its limit however
    /// fresh its numbers are.
    ///
    /// An account chosen by hand is held there however full it is, and
    /// nothing is offered or announced about it, until a fresh check sees it
    /// under the threshold again.
    public static func decide(_ registry: AccountRegistry, usage: [String: Any], now: Date, stale: Set<String> = []) -> Decision? {
        let threshold = Double(registry.threshold)
        let current = registry.activeAccount
        let currentPeak = peak(usage[current.id], now)
        guard let currentPeak, currentPeak >= threshold else {
            let release = currentPeak != nil && !stale.contains(current.id) && !registry.held.isEmpty
            return !registry.alert.isEmpty || release ? .clear(release: release) : nil
        }
        if registry.held == current.id { return nil }

        struct Candidate { var near: Bool; var stale: Bool; var level: Double; var reset: Date; var id: String }
        var candidates: [Candidate] = []
        for account in registry.accounts where account.id != current.id {
            guard let level = peak(usage[account.id], now), level < threshold else { continue }
            candidates.append(Candidate(near: level >= threshold - 15, stale: stale.contains(account.id), level: level,
                                        reset: nextReset(usage[account.id], now) ?? .distantFuture, id: account.id))
        }
        candidates.sort { a, b in
            if a.near != b.near { return !a.near }
            if a.stale != b.stale { return !a.stale }
            if a.level != b.level { return a.level < b.level }
            return a.reset < b.reset
        }

        if let best = candidates.first {
            let alert = "notify:\(current.id):\(best.id)"
            if registry.alert == alert { return nil }
            return .notify(alert: alert, from: current.id, to: best.id, fromPeak: currentPeak, toPeak: best.level)
        }

        let alert = "exhausted:\(current.id)"
        if registry.alert == alert || registry.accounts.count < 2 { return nil }
        // Only when every account is known to be over. One that's signed out
        // or couldn't be checked might have room, so there's nothing honest
        // to say.
        if registry.accounts.contains(where: { peak(usage[$0.id], now) == nil }) { return nil }
        var soonest: (Date, String)?
        for account in registry.accounts {
            if let reset = availableAt(usage[account.id], threshold, now), soonest == nil || reset < soonest!.0 {
                soonest = (reset, account.id)
            }
        }
        return .exhausted(alert: alert, from: current.id, fromPeak: currentPeak, soonest: soonest?.0, soonestAccount: soonest?.1)
    }

    /// Limits per account id. An account nobody is signed in to is left out,
    /// so it is never a candidate: its cached headroom is no use to a session
    /// that can't start. One whose token merely expired stays in, since a
    /// session refreshes it.
    static func usageByAccount(_ provider: AccountProvider) -> (usage: [String: Any], stale: Set<String>) {
        let record = readJSON(AccountState.usageRecordPath(provider))
        let accounts = arr(record["accounts"]).compactMap { $0 as? JSONObject }
            .filter { !str($0["id"]).isEmpty && str($0["usageStatusText"]) != "Waiting for auth" }
        var usage: [String: Any] = [:]
        for account in accounts { usage[str(account["id"])] = account["limits"] ?? NSNull() }
        return (usage, Set(accounts.filter { $0["stale"] as? Bool == true }.map { str($0["id"]) }))
    }

    /// A switch held back by sessions running in the account's own home
    /// completes once they've gone, so running sessions in ~/.claude move to
    /// the chosen account.
    static func catchUp(_ provider: AccountProvider, _ registry: AccountRegistry) throws {
        guard provider.seated else { return }
        try AccountState.settle(provider, registry)
        let target = registry.activeAccount
        if registry.seated == target.id { return }
        let previous = registry.find(registry.seated)
        guard let moved = try? AccountState.follow(provider, registry, target).moved, moved else { return }
        AgentRuntime.notifier.post(title: "\(provider.name) sessions now use \(target.displayLabel)",
                                   body: "Running sessions on \(previous?.displayLabel ?? "the last account") moved over too.", action: nil)
    }

    /// Run after each usage refresh: say what `decide` says, once.
    public static func alert(_ provider: AccountProvider, now: Date = Date()) throws {
        let name = provider.name
        try AccountState.locked(provider) { registry in
            if registry.accounts.count < 2 { registry.held = ""; return }
            try catchUp(provider, registry)
            let (usage, stale) = usageByAccount(provider)
            guard let decision = decide(registry, usage: usage, now: now, stale: stale) else { return }
            switch decision {
            case .clear(let release):
                registry.alert = ""
                if release { registry.held = "" }
            case let .exhausted(alert, from, _, soonest, soonestAccount):
                registry.alert = alert
                let source = registry.find(from)?.displayLabel ?? from
                var body = "Staying on \(source)."
                if let soonest, let id = soonestAccount {
                    body = "Staying on \(source). \(registry.find(id)?.displayLabel ?? id) resets in \(duration(soonest.timeIntervalSince(now)))."
                }
                AgentRuntime.notifier.post(title: "All \(name) accounts are over \(registry.threshold)%", body: body, action: nil)
            case let .notify(alert, from, to, fromPeak, toPeak):
                registry.alert = alert
                let source = registry.find(from)?.displayLabel ?? from
                let target = registry.find(to)?.displayLabel ?? to
                AgentRuntime.notifier.post(
                    title: "\(source) is at \(Int(fromPeak.rounded()))% of a \(name) limit",
                    body: "\(target) is at \(Int(toPeak.rounded()))%. Click to switch new sessions to it.",
                    action: ["agentbar", "account", "use", provider.rawValue, to])
            }
        }
    }
}
