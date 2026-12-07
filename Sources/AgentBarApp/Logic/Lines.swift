import Foundation

/// A display provider (§1.4), and after `accountLines` (§1.6) one line of
/// the panel. Stat fields come from the sync aggregate when synced.
struct Line: Hashable, Sendable, Identifiable {
    var providerId: String
    var providerName: String
    var ready: Bool
    var usageStatusText: String
    var authHelpText: String
    var limits: [LimitEntry]
    var limitsStale: Bool
    var limitsFetchedAt: Double
    var tierLabel: String
    var accountName: String
    var accounts: [AccountInfo]
    var switchThreshold: Double
    var resetCredits: ResetCredits?
    var balance: Balance?
    var spend: Spend?
    var stats: UsageStats
    var syncEnabled: Bool
    var syncDeviceCount: Int
    /// Set on split account lines: "<provider>/<email-or-id>".
    var splitLineId: String?
    var account: AccountInfo?

    var lineId: String { splitLineId ?? providerId }
    var id: String { lineId }

    /// "Claude Work" on account lines, else the provider name.
    var name: String {
        guard let account else { return providerName }
        return providerName + " " + (account.label.isEmpty ? account.id : account.label)
    }

    /// displayProvider(record, stats).
    init(record r: UsageRecord, synced: UsageStats?, aggregateDeviceCount: Int) {
        providerId = r.id
        providerName = r.name
        ready = r.ready || synced != nil
        usageStatusText = r.usageStatusText
        authHelpText = r.authHelpText
        limits = r.limits
        limitsStale = r.limitsStale
        limitsFetchedAt = r.limitsFetchedAt
        tierLabel = r.tierLabel
        accountName = r.accountName
        accounts = r.accounts
        switchThreshold = r.switchThreshold
        resetCredits = r.resetCredits
        balance = r.balance
        spend = r.spend
        stats = synced ?? r.stats
        syncEnabled = synced != nil
        syncDeviceCount = synced.map { $0.deviceCount > 0 ? $0.deviceCount : aggregateDeviceCount } ?? 0
    }

    /// An aggregate-only provider (synced from another machine, no local
    /// record): no limits, balance or spend.
    init(syncedOnly id: String, stats: UsageStats, aggregateDeviceCount: Int) {
        var r = UsageRecord(id: id, name: stats.providerName.isEmpty ? id : stats.providerName, ready: false,
                            tierLabel: "", accountName: "", usageStatusText: "", authHelpText: "", limits: [],
                            limitsStale: false, limitsFetchedAt: 0, retryAdvised: false, balance: nil, spend: nil,
                            accounts: [], switchThreshold: 95, resetCredits: nil, stats: UsageStats())
        r.stats.providerName = r.name
        self.init(record: r, synced: stats, aggregateDeviceCount: aggregateDeviceCount)
    }
}

/// The add catalog (§4.6.1). The China variant is dropped (§9.3 #17).
struct AddEntry: Hashable, Sendable {
    var providerId: String
    var providerName: String
    var group: String
    var printsPage = false
    var limitsElsewhere = false
    var more: String? = nil
    var iconId: String? = nil
    var signsInAs: String? = nil
    var terminalLogin = false
    var opencode = false
}

enum Catalog {
    static let signInProviders: [AddEntry] = [
        AddEntry(providerId: "claude", providerName: "Claude", group: "subscription"),
        AddEntry(providerId: "codex", providerName: "Codex", group: "subscription"),
        AddEntry(providerId: "grok", providerName: "Grok", group: "subscription"),
        AddEntry(providerId: "agy", providerName: "Gemini", group: "subscription"),
        AddEntry(providerId: "muse", providerName: "Muse", group: "subscription", printsPage: true),
        AddEntry(providerId: "cursor", providerName: "Cursor", group: "subscription"),
        AddEntry(providerId: "copilot", providerName: "Copilot", group: "subscription", limitsElsewhere: true),
        AddEntry(providerId: "more-subscriptions", providerName: "More", group: "subscription", more: "moreSubscriptions"),
        AddEntry(providerId: "fireworks", providerName: "Fireworks", group: "provider"),
        AddEntry(providerId: "opencode", providerName: "OpenCode", group: "provider", printsPage: true),
        AddEntry(providerId: "openrouter", providerName: "OpenRouter", group: "provider"),
        AddEntry(providerId: "more-providers", providerName: "More", group: "provider", more: "moreProviders"),
        AddEntry(providerId: "opencode-go", providerName: "OpenCode Go", group: "moreSubscriptions", iconId: "opencode", signsInAs: "opencode"),
        AddEntry(providerId: "minimax", providerName: "MiniMax", group: "moreSubscriptions"),
        AddEntry(providerId: "synthetic", providerName: "Synthetic", group: "moreSubscriptions"),
        AddEntry(providerId: "zai", providerName: "Z.ai", group: "moreSubscriptions"),
        AddEntry(providerId: "deepseek", providerName: "DeepSeek", group: "moreProviders"),
        // Kimi is China only upstream (group ""): kept so supportsSignIn
        // matches, never shown.
        AddEntry(providerId: "kimi", providerName: "Kimi", group: "", limitsElsewhere: true, terminalLogin: true),
    ]

    static func entry(_ id: String) -> AddEntry? { signInProviders.first { $0.providerId == id } }
    static func group(_ g: String) -> [AddEntry] { signInProviders.filter { $0.group == g } }

    static let otherOpenCode = AddEntry(providerId: "opencode-other", providerName: "Another provider in OpenCode…",
                                        group: "moreProviders", opencode: true)

    static func moreChoices(_ more: String) -> [AddEntry] {
        group(more) + (more == "moreProviders" ? [otherOpenCode] : [])
    }

    static func choice(_ id: String) -> AddEntry? { id == otherOpenCode.providerId ? otherOpenCode : entry(id) }
}

/// The per-provider tables (§1.11) and line predicates.
enum Agents {
    static let harnesses: [String: String] = [
        "agy": "agy", "claude": "claude", "codex": "codex", "copilot": "copilot", "cursor": "cursor-agent",
        "deepseek": "dsh", "devin": "devin", "grok": "grok", "hermes": "hermes", "kimi": "kimi",
        "muse": "muse", "opencode": "opencode", "qwen": "qwen",
    ]
    static let keyProviders: Set<String> = ["fireworks", "openrouter", "deepseek", "minimax", "synthetic", "zai"]
    static let signOutProviders: Set<String> = ["agy", "claude", "codex", "copilot", "cursor", "deepseek", "fireworks",
                                                 "grok", "minimax", "muse", "opencode", "openrouter", "synthetic", "zai"]

    static func harness(_ p: Line) -> String { harnesses[p.providerId] ?? "" }
    static func opensInAgent(_ p: Line) -> Bool { keyProviders.contains(p.providerId) }
    // [LOCAL PLUG-IN]: a local line launches only while its model runs.
    static func launches(_ p: Line) -> Bool { !harness(p).isEmpty || opensInAgent(p) }
    static func defaultId(_ p: Line) -> String {
        p.providerId == "local" ? "local" : opensInAgent(p) ? "opencode" : harness(p)
    }
    static func isDefault(_ p: Line, defaultAgent: String) -> Bool {
        let id = defaultId(p)
        return !id.isEmpty && defaultAgent == id
    }
    static func starred(_ p: Line, defaultAgent: String) -> Bool {
        isDefault(p, defaultAgent: defaultAgent) && (p.account == nil || p.account!.active)
    }

    static func signOutArgs(_ line: Line) -> [String] {
        guard line.providerId != "local", signOutProviders.contains(line.providerId) else { return [] }
        if let a = line.account { return [line.providerId, a.id] }
        if ["claude", "codex", "grok"].contains(line.providerId) { return [line.providerId, "primary"] }
        return [line.providerId]
    }
    static func forgets(_ line: Line) -> Bool { !signOutArgs(line).isEmpty }
    // [LOCAL PLUG-IN]: local lines have their own removal rules.
    static func removable(_ line: Line) -> Bool { true }

    static func supportsSignIn(_ p: Line) -> Bool {
        guard let e = Catalog.entry(p.providerId) else { return false }
        return !e.limitsElsewhere
    }
    static func signedOut(_ p: Line) -> Bool {
        p.usageStatusText == "Sign-in expired" || p.usageStatusText == "Waiting for auth"
    }
    static func needsSignIn(_ p: Line) -> Bool {
        (!p.providerId.isEmpty && !supportsSignIn(p)) ? false : signedOut(p)
    }

    static func usageNote(_ p: Line) -> String {
        if needsSignIn(p) { return "" }
        let status = p.usageStatusText
        let stale = p.limitsStale || (p.account?.stale ?? false)
        if status.isEmpty && !(stale && !p.authHelpText.isEmpty) { return "" }
        let help = Fmt.helpDisplayText(p.authHelpText)
        return help.isEmpty ? Fmt.statusDisplayText(status) : help
    }

    static func hasData(_ p: Line) -> Bool {
        let s = p.stats
        return s.totalPrompts > 0 || s.totalSessions > 0 || s.activeDays > 0 || s.todayPrompts > 0 || s.todaySessions > 0
            || !p.limits.isEmpty || !p.accounts.isEmpty || p.balance != nil || p.spend != nil
            || (p.ready && !p.tierLabel.isEmpty)
    }

    static func hasSubscription(_ p: Line) -> Bool {
        !p.limits.isEmpty || !p.accounts.isEmpty || p.balance != nil || p.spend != nil || !p.tierLabel.isEmpty
    }

    /// One line per account when a provider has two or more.
    static func accountLines(_ list: [Line]) -> [Line] {
        var out: [Line] = []
        for p in list {
            if p.accounts.count < 2 { out.append(p); continue }
            for a in p.accounts {
                var l = p
                l.splitLineId = p.providerId + "/" + (a.email.isEmpty ? a.id : a.email)
                l.account = a
                l.accounts = []
                l.accountName = a.email
                l.limits = a.limits
                l.limitsStale = a.stale
                l.limitsFetchedAt = a.fetchedAt
                l.tierLabel = a.plan
                l.resetCredits = a.resetCredits
                l.usageStatusText = a.usageStatusText
                l.authHelpText = a.authHelpText
                out.append(l)
            }
        }
        return out
    }

    /// Stable sort by the remembered order (§1.7).
    static func ordered(_ list: [Line], order: [String]) -> [Line] {
        func rank(_ p: Line) -> Int {
            if let i = order.firstIndex(of: p.lineId) { return i }
            if let i = order.firstIndex(of: p.providerId) { return i }
            return order.count
        }
        return list.enumerated().sorted { a, b in
            let ra = rank(a.element), rb = rank(b.element)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// moveProvider: the new order, or nil when nothing moves.
    static func move(ids lineIds: [String], id: String, to: Int, oldOrder: [String]) -> [String]? {
        var ids = lineIds
        guard let from = ids.firstIndex(of: id), !ids.isEmpty else { return nil }
        let to = min(max(to, 0), ids.count - 1)
        if from == to { return nil }
        let item = ids.remove(at: from)
        ids.insert(item, at: to)
        for old in oldOrder where !ids.contains(old) { ids.append(old) }
        return ids
    }

    /// The bar icon's urgent state (§1.9) over the lines.
    static func alarming(_ lines: [Line], nowMs: Double) -> Bool {
        for l in lines {
            if let a = l.account, !a.active { continue }
            if let w = Limits.binding(Limits.displayWindows(l.limits, nowMs: nowMs)), w.percent >= 0.9 { return true }
            if Fmt.balanceAlarming(l.balance) || Fmt.spendAlarming(l.spend) { return true }
        }
        return false
    }

    /// Near a switch threshold: refresh limits every 3 minutes (§1.8).
    static func nearLimit(_ records: [UsageRecord]) -> Bool {
        records.contains { r in
            guard r.accounts.count >= 2 else { return false }
            let from = min(0.8, (r.switchThreshold - 15) / 100)
            return r.limits.contains { $0.percent >= from }
        }
    }

    static func footerText(syncStatus: String, enabled: [Line]) -> String {
        if !syncStatus.isEmpty { return syncStatus }
        if let p = enabled.first(where: { $0.syncEnabled && $0.syncDeviceCount > 0 }) {
            let n = Double(p.syncDeviceCount)
            return Fmt.plural(n, "Merged from %1 device", "Merged from %1 devices", Fmt.number(n))
        }
        return ""
    }

    /// The hero's rotating phrases (§1.12) over the enabled providers.
    static func summaryPhrases(_ providers: [Line]) -> [String] {
        var week = 0.0, today = 0.0, prompts = 0.0, sessions = 0.0
        var byDay: [(String, Double)] = []
        var byModel: [(String, Double)] = []
        func add(_ list: inout [(String, Double)], _ key: String, _ v: Double) {
            if let i = list.firstIndex(where: { $0.0 == key }) { list[i].1 += v } else { list.append((key, v)) }
        }
        for p in providers {
            let s = p.stats
            for d in s.recentDays { week += Double(d.messageCount); add(&byDay, d.date, Double(d.messageCount)) }
            today += Double(s.todayTotalTokens)
            if s.hasPromptStats { prompts += Double(s.todayPrompts); sessions += Double(s.todaySessions) }
            for id in s.modelUsage.keys.sorted() {
                add(&byModel, Fmt.friendlyModelName(id), Double(s.modelUsage[id]!.total))
            }
        }
        var out: [String] = []
        if week > 0 { out.append(Fmt.plural(week, "%1 token this week", "%1 tokens this week", Fmt.tokenCount(week))) }
        if today > 0 { out.append(Fmt.plural(today, "%1 token today", "%1 tokens today", Fmt.tokenCount(today))) }
        if let top = byModel.reduce(nil, { (best: (String, Double)?, e) in best == nil || e.1 > best!.1 ? e : best }), top.1 > 0 {
            out.append("Mostly \(top.0)")
        }
        if let busy = byDay.reduce(nil, { (best: (String, Double)?, e) in best == nil || e.1 > best!.1 ? e : best }), busy.1 > 0 {
            out.append("Busiest day: \(Fmt.dayName(busy.0))")
        }
        if prompts > 0 { out.append(Fmt.plural(prompts, "%1 prompt today", "%1 prompts today", Fmt.number(prompts))) }
        if sessions > 0 { out.append(Fmt.plural(sessions, "%1 session today", "%1 sessions today", Fmt.number(sessions))) }
        return out
    }
}
