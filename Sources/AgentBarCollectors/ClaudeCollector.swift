import CryptoKit
import Darwin
import Foundation
import AgentBarCore

// Collect Claude Code usage into one display-ready JSON record.
//
// Everything the agents panel shows for Claude comes from this one
// collector: local transcript stats from ~/.claude/projects, the stats-cache
// and history fallbacks for machines without transcripts, pi/omp and opencode
// sessions that ran on an Anthropic provider, and the authoritative rate
// limits from Anthropic's OAuth usage endpoint. The panel itself only ever
// reads the record this prints; it never talks to disk formats or endpoints.

public struct ClaudeCollector: Collector {
    public let id = "claude"
    public let name = "Claude"
    public init() {}

    static let authHelp = "Run `claude auth login` to restore authoritative usage."
    static let usageEndpoint = "https://api.anthropic.com/api/oauth/usage"
    // Anthropic rate-limits its usage endpoint readily. A refused re-check of
    // numbers this recent still describes the account; only older ones are
    // reported as stale.
    static let currentEnoughSeconds: Double = 900

    /// Reads one generic-password item's secret from the login Keychain.
    /// Tests replace it so they never read the real login.
    nonisolated(unsafe) public static var keychain: @Sendable (_ service: String) -> String? = { Keychain.password(service: $0) }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let claudeDir = ClaudeCode.dir
        let stats = Self.localStats(claudeDir, maxAge: options.scanMaxAge, useIndex: !options.force)

        // The probes run after the lock is released, so a switch never waits on Anthropic.
        let (registered, logins) = Self.accountsLocked { () -> ([JSONObject], [Login]) in
            let registered = Accounts.registered(id)
            return (registered, registered.map(Self.accountLogin))
        }
        var accounts: [JSONObject] = []
        for (account, login) in zip(registered, logins) {
            accounts.append(await Self.accountLimits(account, login, force: options.force))
        }

        let plan: String
        var accountName: String
        var limits: LimitsResult
        var stale: Bool
        var fetchedAt: Int64
        if let current = accounts.first(where: { $0["active"] as? Bool == true }) {
            // The top-level fields keep describing the account new sessions use, so
            // the bar icon and anything else reading one set of limits stays right.
            plan = str(current["plan"])
            accountName = str(current["email"])
            limits = LimitsResult()
            limits.limits = arr(current["limits"]).compactMap { $0 as? JSONObject }
            limits.usageStatusText = str(current["usageStatusText"])
            limits.authHelpText = str(current["authHelpText"])
            limits.retryAdvised = current["retryAdvised"] as? Bool ?? false
            stale = current["stale"] as? Bool ?? false
            fetchedAt = stamp(current["fetchedAt"])
        } else {
            let login = Self.oauthLogin(claudeDir)
            plan = login.plan
            // Keyed by who the home is signed in as, as a registered primary is, so
            // signing in to another subscription never shows the last one's numbers
            // and registering the home later keeps its cache.
            let identity = Self.currentAccountID(claudeDir).cacheSafe
            let cacheName = identity.isEmpty ? "claude-limits.json" : "claude-limits-\(identity).json"
            limits = await Self.collectLimits(login.token, force: options.force, cacheName: cacheName)
            stale = !limits.live && !limits.limits.isEmpty
            fetchedAt = limits.fetchedAtMs
            // Asking for a sign-in only makes sense where Claude Code is in use: its
            // config home or profile exists, or there is local usage. A machine that
            // never ran it prints the unused record, which the panel skips.
            let inUse = Paths.exists(claudeDir)
                || Paths.exists(Self.profilePath(claudeDir))
                || number(stats["totalPrompts"]) > 0
                || !obj(stats["modelUsage"]).isEmpty
                || number(stats["todayPrompts"]) > 0
                || !limits.limits.isEmpty
            accountName = inUse ? Self.currentAccountEmail(claudeDir) : ""
            if !inUse {
                limits = LimitsResult()
                stale = false
                fetchedAt = 0
            }
        }

        var record = baseRecord(id, name, [
            "ready": number(stats["totalPrompts"]) > 0 || !obj(stats["modelUsage"]).isEmpty || !limits.limits.isEmpty,
            "hasLocalStats": true,
            "tierLabel": plan,
            "usageStatusText": limits.usageStatusText,
            "authHelpText": limits.authHelpText,
            "limits": limits.limits,
            // Numbers kept past a failed probe, and when they were measured, so the
            // panel can tell them apart from ones checked just now.
            "limitsStale": stale,
            "limitsFetchedAt": fetchedAt,
        ])
        if !accountName.isEmpty { record["accountName"] = accountName }
        if limits.retryAdvised { record["retryAdvised"] = true }
        if !accounts.isEmpty {
            record["accountSwitch"] = registered[0]["switch"]
            record["accounts"] = accounts
        }
        record.merge(stats) { _, new in new }
        return record
    }

    // MARK: - Local scan

    // Claude Code's transcripts are read by the shared reader, through the index
    // every collector that reads them shares. Claude Code fronts whatever
    // ANTHROPIC_BASE_URL names, and Z.ai, Ollama, MiniMax, DeepSeek, Kimi,
    // OpenRouter and Alibaba's Model Studio each document pointing it at their
    // own Anthropic-compatible API; only what Anthropic served is Claude's, and
    // Routing.claudeCodeOwner hands the rest to the collector that bills it.

    /// The transcripts' stats, and whether every transcript was read: a scan
    /// that missed one isn't cached.
    static func scanProjects(_ projects: URL, index: ClaudeCode.Index = .shared, baseURL: String = "", reread: Bool = false) -> (Stats, Bool) {
        let stats = Stats()
        let (rows, readAll) = ClaudeCode.usage(owner: "claude", projects: projects, index: index, baseURL: baseURL, reread: reread)
        for row in rows { stats.addRow(row, model: row.model) }
        return (stats, readAll)
    }

    static func anthropicServed(_ model: String?, _ baseURL: String) -> Bool {
        Routing.claudeCodeOwner(model, baseURL: baseURL) == "claude"
    }

    // MARK: Local fallback
    //
    // A machine without transcripts on disk can still know its history: Claude
    // Code keeps aggregate counters in stats-cache.json and per-prompt history in
    // history.jsonl. Only consulted when projects/ holds no transcript at all: a
    // scan that gave every reply to another collector has counted each prompt
    // already, under whoever answered it. Neither file says who answered, so
    // while ANTHROPIC_BASE_URL names another provider's host their prompts and
    // sessions are that provider's, which reads no fallback, and count nowhere.

    // Claude Code's built-in commands that run on their own and ask the model
    // nothing (Claude Code 2.1.308's `local` and `local-jsx` commands and their
    // aliases), which history.jsonl keeps as typed. The transcript reader knows
    // one by the local output answering it; history.jsonl keeps no output, so
    // only the name tells. A custom command, a skill, and a built-in that sends a
    // prompt (/init, /statusline) are prompts.
    static let localCommands: Set<String> = [
        "add-dir", "advisor", "agents", "allowed-tools", "android", "app", "artifacts", "autocompact", "autofix-pr",
        "auto-mode-setup", "background", "bashes", "bg", "branch", "break-reminder", "breaks", "brief", "btw", "bug", "cd",
        "checkpoint", "clear", "cloud-plugins", "color", "compact", "config", "context", "copy", "cost", "daemon",
        "design-consent", "design-login", "design-revoke", "desktop", "diff", "downtime", "effort", "exit", "export",
        "extra-usage", "fast", "feedback", "focus", "fork", "goal", "heapdump", "help", "hooks", "ide", "import", "install",
        "install-github-app", "install-slack-app", "ios", "list-agents", "login", "logout", "loops", "marketplace", "mcp",
        "memory", "memory-pause", "mobile", "model", "name", "new", "output-style", "passes", "pause-memory", "peers",
        "permissions", "plan", "plugin", "plugins", "powerup", "privacy-settings", "pro-trial-expired", "quit", "radio",
        "rate-limit-options", "rc", "recap", "reload-plugins", "reload-skills", "remote", "remote-control", "remote-env",
        "rename", "reset", "restart", "resume", "rewind", "scroll-speed", "session", "settings", "setup-bedrock",
        "setup-vertex", "skill-doctor", "skills", "stats", "status", "stickers", "stop", "subtask", "tasks", "teleport",
        "terminal-setup", "theme", "toggle-memory", "tp", "tui", "ultraplan", "ultrareview", "undo", "update", "upgrade",
        "usage", "usage-credits", "version", "voice", "web-setup", "wellbeing", "workflow-launch-exec", "workflows",
    ]

    /// Whether a history.jsonl entry's text was a prompt: anything but a
    /// built-in local command, with or without arguments.
    static func historyPrompt(_ display: Any?) -> Bool {
        let raw: String = (display as? String) ?? (display == nil || display is NSNull ? "" : str(display))
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.hasPrefix("/") { return true }
        let name = text.dropFirst().split(whereSeparator: { $0.isWhitespace }).first.map { $0.lowercased() } ?? ""
        return !localCommands.contains(name)
    }

    static func hasTranscripts(_ projects: URL) -> Bool {
        guard let walker = FileManager.default.enumerator(at: projects, includingPropertiesForKeys: nil) else { return false }
        for case let url as URL in walker where url.lastPathComponent.hasSuffix(".jsonl") { return true }
        return false
    }

    static func statsCacheFallback(_ claudeDir: URL, baseURL: String = "") -> JSONObject? {
        guard let bytes = try? Data(contentsOf: claudeDir.appendingPathComponent("stats-cache.json")),
              // A file or a field of the wrong shape reads as nothing, never a crash.
              let data = parseJSON(bytes) as? JSONObject else { return nil }

        func entries(_ key: String) -> [JSONObject] { arr(data[key]).compactMap { $0 as? JSONObject } }

        // Tokens by model per day, the first entry for a day standing, as the
        // record's recentDays and today's tokens read them. Claude Code keys these
        // by UTC date (toISOString) and stops at yesterday's, so each is read as
        // the local day of the same date, the one it mostly overlaps: off by the
        // UTC offset at either end, and today's tokens are usually none.
        var tokensByDay: [String: [String: Int]] = [:]
        for entry in entries("dailyModelTokens") {
            guard let date = entry["date"] as? String, tokensByDay[date] == nil else { continue }
            var models: [String: Int] = [:]
            for (model, tokens) in obj(entry["tokensByModel"]) where number(tokens) > 0 && anthropicServed(model, baseURL) {
                models[model] = number(tokens)
            }
            tokensByDay[date] = models
        }
        let todayTokens = tokensByDay[Day.today] ?? [:]
        let recentDays = Day.recent.map { ["date": $0, "messageCount": (tokensByDay[$0] ?? [:]).values.reduce(0, +)] as JSONObject }

        // The four token kinds of each model, each a count number() trusts; the
        // file's other fields (costUSD, webSearchRequests) aren't the record's.
        var modelUsage: [String: [String: Int]] = [:]
        for (model, value) in obj(data["modelUsage"]) {
            guard let bucket = value as? JSONObject, anthropicServed(model, baseURL) else { continue }
            modelUsage[model] = Dictionary(uniqueKeysWithValues: emptyBucket().keys.map { ($0, number(bucket[$0])) })
        }

        // Prompts and sessions name no model, so they are Claude's unless Claude
        // Code is sent to another provider's host.
        let promptsHere = anthropicServed(nil, baseURL)
        let dailyActivity = promptsHere ? entries("dailyActivity") : []
        let activeDates = Set(dailyActivity.filter { number($0["messageCount"]) > 0 && !str($0["date"]).isEmpty }.map { str($0["date"]) }).sorted()
        let (todayPrompts, todaySessions) = todayPromptsFromHistory(claudeDir, baseURL: baseURL)

        return [
            "todayPrompts": todayPrompts,
            "todaySessions": todaySessions,
            "todayTotalTokens": todayTokens.values.reduce(0, +),
            "todayTokensByModel": todayTokens,
            "recentDays": recentDays,
            "modelUsage": modelUsage,
            "totalPrompts": promptsHere ? number(data["totalMessages"]) : 0,
            "totalSessions": promptsHere ? number(data["totalSessions"]) : 0,
            "activeDays": activeDates.count,
            "activeDates": activeDates,
        ]
    }

    static func todayPromptsFromHistory(_ claudeDir: URL, baseURL: String = "") -> (Int, Int) {
        if !anthropicServed(nil, baseURL) { return (0, 0) }
        let startOfDay = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000
        guard let data = try? Data(contentsOf: claudeDir.appendingPathComponent("history.jsonl")) else { return (0, 0) }
        let text = String(decoding: data, as: UTF8.self)
        var prompts = 0
        var sessions = Set<String>()
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let entry = parseJSON(Data(line.utf8)) as? JSONObject else { continue }
            if Double(number(entry["timestamp"])) < startOfDay { break }
            if !historyPrompt(entry["display"]) { continue }
            prompts += 1
            let session = str(entry["sessionId"])
            if !session.isEmpty { sessions.insert(session) }
        }
        return (prompts, sessions.count)
    }

    // MARK: pi, omp, and opencode
    //
    // These agents can consume a Claude subscription without writing native
    // Claude Code transcripts: pi's and omp's JSONL sessions, and opencode's
    // message database, carry the provider, model, and token usage of every
    // reply. The shared readers find them and this keeps the Anthropic ones.

    static let piPattern = #""provider"\s*:\s*"anthropic""#

    // Exact match: provider ids are free-form, and a custom "anthropic-proxy"
    // gateway is not this subscription.
    static let billedHere: Accept = { provider, _, _ in provider == "anthropic" }

    static func opencodeModel(_ model: String) -> String {
        var text = model.isEmpty ? "claude" : model
        while text.hasSuffix("/") { text.removeLast() }
        let last = text.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        return last.isEmpty ? "claude" : last
    }

    static func addSharedRows(_ stats: Stats, _ piRows: [UsageRow], _ dbRows: [UsageRow]) {
        for row in piRows { stats.addRow(row, model: row.model.isEmpty ? "claude" : row.model) }
        for row in dbRows { stats.addRow(row, model: opencodeModel(row.model)) }
    }

    /// Local stats from every source, and whether every source was read in full
    /// (safe to cache). Transcripts come first; only a machine without any falls
    /// back on Claude Code's own aggregate counters.
    static func scanLocal(_ claudeDir: URL, index: ClaudeCode.Index = .shared, reread: Bool = false) -> (JSONObject, Bool) {
        let baseURL = ClaudeCode.baseURL(claudeDir)
        let projects = claudeDir.appendingPathComponent("projects")
        let (stats, transcriptsComplete) = scanProjects(projects, index: index, baseURL: baseURL, reread: reread)
        let (piRows, piComplete) = Pi.scan(pattern: piPattern, accept: billedHere)
        // The closing quote makes the database's prefilter match the whole id.
        let (dbRows, dbComplete) = OpenCode.scan(providers: ["anthropic\""], accept: billedHere)
        let complete = transcriptsComplete && piComplete && dbComplete

        if stats.totalPrompts > 0 || !stats.modelUsage.isEmpty || hasTranscripts(projects) {
            addSharedRows(stats, piRows, dbRows)
            return (stats.snapshot(), complete)
        }

        var local: JSONObject
        if let fallback = statsCacheFallback(claudeDir, baseURL: baseURL) {
            local = fallback
        } else {
            local = stats.snapshot()
            // No transcripts and no aggregate cache, but history.jsonl alone can
            // still put numbers on today.
            let (todayPrompts, todaySessions) = todayPromptsFromHistory(claudeDir, baseURL: baseURL)
            if todayPrompts > 0 || todaySessions > 0 {
                local["todayPrompts"] = todayPrompts
                local["todaySessions"] = todaySessions
            }
        }
        let extra = Stats()
        addSharedRows(extra, piRows, dbRows)
        if extra.totalPrompts > 0 { local = mergeStats(local, extra.snapshot()) }
        return (local, complete)
    }

    static func localStats(_ claudeDir: URL, maxAge: Double, useIndex: Bool = true) -> JSONObject {
        // Without the index every transcript is read again, and the index rebuilt
        // in place: the other collectors reading Claude Code share it.
        // The digest covers every data path the scan reads: the transcripts, the
        // config home's fallbacks, the pi/omp session roots, and the opencode DB.
        let sources = [claudeDir.appendingPathComponent("projects").path, claudeDir.path] + Pi.sessionRoots().map(\.path) + [OpenCode.db.path]
        // Where Claude Code is sent decides whose its turns are, so a scan only
        // answers for the endpoint it was made under.
        return cachedScan("claude", sources: sources, maxAge: maxAge, match: ClaudeCode.scanMatch(claudeDir)) {
            scanLocal(claudeDir, reread: !useIndex)
        }.stats
    }

    // MARK: - Limits

    struct Token {
        var accessToken = ""
        var expiresAtMs = 0
        var refreshExpiresAtMs = 0
    }

    /// The default config home, ~/.claude, as upstream's expand_path reads it.
    static var defaultHome: URL { expandPath("~/.claude") }

    static func expandPath(_ value: String) -> URL { Paths.expand(value).resolvingSymlinksInPath() }

    // On macOS Claude Code keeps `.credentials.json`'s content in the login
    // Keychain instead, as a generic password. Claude Code 2.1.337 names the
    // item (`VX()` in its bundle):
    //
    //   "Claude Code" + OAUTH_FILE_SUFFIX ("" for claude.ai sign-ins) + "-credentials"
    //     + ("" when CLAUDE_CONFIG_DIR is unset in Claude Code's environment,
    //        else "-" + sha256(configDir.normalize("NFC")).hex.prefix(8))
    //
    // where configDir is CLAUDE_CONFIG_DIR as set (not realpath'd), and
    // CLAUDE_SECURESTORAGE_CONFIG_DIR, when set, replaces it ("" meaning no
    // suffix). The item's account is $USER. A config home Claude Code was
    // pointed at is therefore hashed even when it is ~/.claude itself.
    //
    // A home's own item comes first, then its `.credentials.json` (Linux's
    // store, and where Claude Code falls back when the Keychain is locked). A
    // non-default home is never read from the bare item, which is the default
    // login's: every extra account would otherwise show the default's limits.
    static func keychainServices(_ home: URL, configured: String? = nil) -> [String] {
        let base = "Claude Code-credentials"
        func hashed(_ dir: String) -> String {
            let digest = SHA256.hash(data: Data(dir.precomposedStringWithCanonicalMapping.utf8))
            return base + "-" + digest.map { String(format: "%02x", $0) }.joined().prefix(8)
        }
        var services: [String] = []
        func add(_ service: String) { if !services.contains(service) { services.append(service) } }
        let env = ProcessInfo.processInfo.environment
        let isCurrent = home.path == ClaudeCode.dir.path
        if isCurrent, let secure = env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] {
            add(secure.isEmpty ? base : hashed(secure))
        }
        // The spellings Claude Code may have been given for this home: what the
        // registry or the environment names, expanded, and its real path.
        var spellings: [String] = []
        if let configured, !configured.isEmpty { spellings.append(configured) }
        if isCurrent, let raw = env["CLAUDE_CONFIG_DIR"], !raw.isEmpty { spellings.append(raw) }
        let named = spellings
        for raw in named {
            spellings.append(Paths.expand(raw).path)
        }
        spellings.append(home.path)
        if home.path == defaultHome.path {
            // Claude Code run without CLAUDE_CONFIG_DIR, the usual case.
            if !(isCurrent && env["CLAUDE_CONFIG_DIR"].map { !$0.isEmpty } == true) { add(base) }
            for spelling in spellings { add(hashed(spelling)) }
            add(base)
        } else {
            for spelling in spellings { add(hashed(spelling)) }
        }
        return services
    }

    /// The `claudeAiOauth` login of a config home: its Keychain item, else its
    /// `.credentials.json`. Never printed, logged, or kept.
    static func storedLogin(_ home: URL, configured: String? = nil) -> JSONObject? {
        for service in keychainServices(home, configured: configured) {
            guard let secret = keychain(service) else { continue }
            // An item split across overflow items holds a pointer, not the
            // login; the file may still hold it.
            if let login = (parseJSON(Data(secret.utf8)) as? JSONObject)?["claudeAiOauth"] as? JSONObject { return login }
        }
        return readJSON(home.appendingPathComponent(".credentials.json"))["claudeAiOauth"] as? JSONObject
    }

    // The access token, its expiry, and the display-safe plan label from the
    // CLI's login. Nothing else leaves the credential store: the token goes
    // nowhere but the Authorization header of the limits probe, and only the
    // plan label may travel into the printed record.
    static func oauthLogin(_ home: URL, configured: String? = nil) -> (token: Token, plan: String) {
        guard let login = storedLogin(home, configured: configured) else { return (Token(), "") }
        // The profile's tier is asked first, but only one that names a multiplier
        // outranks the credentials'. The subscription still leads the label, so a
        // Team seat keeps reading Team.
        var tier = profileTier(home)
        if multiplier(tier) == nil { tier = truthy(login["rateLimitTier"]) ? str(login["rateLimitTier"]) : "" }
        let plan = planLabel(tier, truthy(login["subscriptionType"]) ? str(login["subscriptionType"]) : "")
        let token = Token(accessToken: truthy(login["accessToken"]) ? str(login["accessToken"]) : "",
                          expiresAtMs: number(login["expiresAt"]),
                          refreshExpiresAtMs: number(login["refreshTokenExpiresAt"]))
        return (token, plan)
    }

    static func truthy(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: return false
        case let s as String: return !s.isEmpty
        case let n as NSNumber: return n.doubleValue != 0
        default: return true
        }
    }

    // The credentials carry the tier their token was minted with, and an upgrade
    // does not restamp it: a refresh rewrites the file and keeps the old value, so
    // an account moved to Max 20x keeps reading Max 5x. The CLI's own profile is
    // refreshed against the account, so the tier it states there is asked first.
    static func profileTier(_ home: URL) -> String {
        guard let account = readJSON(profilePath(home))["oauthAccount"] as? JSONObject else { return "" }
        // A seat with no tier of its own is limited by its organization, which is
        // the shape a personal Max subscription takes.
        for key in ["userRateLimitTier", "organizationRateLimitTier"] where truthy(account[key]) {
            return str(account[key])
        }
        return ""
    }

    // The CLI's profile for a config home: a legacy .config.json inside it, else
    // ~/.claude.json for the default home and <home>/.claude.json for one it was
    // pointed at with CLAUDE_CONFIG_DIR. A copy anywhere else is never refreshed,
    // and another home's profile describes another account.
    static func profilePath(_ home: URL) -> URL {
        let legacy = home.appendingPathComponent(".config.json")
        if Paths.exists(legacy) { return legacy }
        let configured = Env.get("CLAUDE_CONFIG_DIR")
        if home.path == defaultHome.path && !(configured.map { expandPath($0).path == home.path } ?? false) {
            return Paths.home.appendingPathComponent(".claude.json")
        }
        return home.appendingPathComponent(".claude.json")
    }

    static func multiplier(_ tier: String) -> String? {
        guard !tier.isEmpty, let match = tier.range(of: #"max_(\d+x)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(tier[match].dropFirst(4))
    }

    // The rate-limit tier names the ceiling, not the plan: a Team premium seat
    // runs on `default_claude_max_5x` while paying for Team. Lead with the
    // subscription and keep the multiplier as its qualifier, so Max still reads
    // "Max 5x" and a Team seat reads "Team 5x" rather than passing as Max.
    static func planLabel(_ tier: String, _ subscription: String) -> String {
        let plan = subscription.isEmpty ? "" : subscription.prefix(1).uppercased() + subscription.dropFirst()
        guard let times = multiplier(tier) else { return plan }
        return (plan.isEmpty ? "Max" : plan) + " " + times
    }

    // Every utilization and percent this endpoint answers is a percentage: Claude
    // Code's own /usage renders each as `${Math.floor(utilization)}% used`, so 0.6
    // is 0.6%, not 60%. A value that isn't a number drops the window (-1).
    static func normalizeUtilization(_ value: Any?) -> Double {
        let text: String
        switch value {
        case let s as String: text = s
        case let n as NSNumber where !isJSONBool(n): text = n.stringValue
        default: return -1
        }
        guard let n = Double(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "")), n >= 0 else { return -1 }
        return min(1, n / 100)
    }

    // An entry's `kind` names its window the way the flat buckets' keys do
    // ("weekly_scoped", "five_hour_scoped"). The panel reads a window out of free
    // text, which cannot survive a model name like "Opus 5 (1M context)" — the
    // "1M" reads as a one-minute window — so the window is settled here instead
    // and travels as an explicit title. It is capitalized the way the flat windows
    // title themselves, so "Fable Weekly" sits beside "Weekly" rather than under it.
    static func scopedWindow(_ kind: String) -> String {
        let text = kind.lowercased()
        if text.contains("month") { return "Monthly" }
        if text.contains("week") || text.contains("day") { return "Weekly" }
        if text.contains("hour") || text.contains("session") { return "Session" }
        return ""
    }

    // Alongside the flat buckets, the payload carries a `limits` array, and that
    // array is the only place a model-scoped allowance shows up — a weekly window
    // that only Fable draws from, say. The matching legacy keys
    // (`seven_day_opus`, `seven_day_sonnet`, …) stayed behind at null, so a
    // collector that reads buckets alone silently drops a limit the account is
    // actually spending against. A model can hold more than one scoped window, and
    // only the pair of model and window tells them apart, so both make the title
    // and both make the key that keeps a repeat out.
    static func scopedLimits(_ payload: JSONObject) -> [JSONObject] {
        guard let entries = payload["limits"] as? [Any] else { return [] }
        var out: [JSONObject] = []
        var seen = Set<[String]>()
        for item in entries {
            guard let entry = item as? JSONObject, let scope = entry["scope"] as? JSONObject,
                  let model = scope["model"] as? JSONObject else { continue }
            // A display name is what the panel wants, but an entry carrying only an id
            // still names a window worth showing.
            let nameValue = truthy(model["display_name"]) ? model["display_name"] : model["id"]
            let name = (truthy(nameValue) ? str(nameValue) : "").trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = (truthy(entry["kind"]) ? str(entry["kind"]) : "").trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || seen.contains([name, kind]) { continue }
            let percent = normalizeUtilization(entry["percent"])
            if percent < 0 { continue }
            seen.insert([name, kind])
            let window = scopedWindow(kind)
            let title = window.isEmpty ? name : name + " " + window
            out.append(limitEntry(title, percent, ISOTime.normalizeReset(entry["resets_at"]), title: title))
        }
        return out
    }

    enum Probe {
        case ok([JSONObject])
        case failed(help: String, rateLimited: Bool = false, refused: Bool = false, transport: Bool = false)
    }

    static func probeLimits(_ accessToken: String) async -> Probe {
        let request = HTTP.request(usageEndpoint, headers: [
            "Authorization": "Bearer " + accessToken,
            "anthropic-beta": "oauth-2025-04-20",
            "Accept": "application/json",
        ])
        let answer: Any
        do {
            answer = try await HTTP.json(request, timeout: 10)
        } catch {
            if error.status != 0 {
                if error.status == 429 {
                    let retryAfter = error.header("retry-after")
                    return .failed(help: "Anthropic's usage endpoint is rate limiting checks right now"
                        + (retryAfter.isEmpty ? "" : " (retry after \(retryAfter)s)") + ". Local Claude Code stats are still shown.",
                        rateLimited: true)
                }
                if error.status == 401 || error.status == 403 {
                    return .failed(help: "Anthropic refused Claude Code's sign-in. Start Claude Code, or run `claude auth login`, to sign in again.",
                                   refused: true)
                }
                return .failed(help: "Anthropic's usage endpoint returned status \(error.status). Local Claude Code stats are still shown.")
            }
            if error.transport {
                // A transport failure reached no server at all — no route, no DNS. Any
                // real answer, including an error status, is a server we should stop
                // pestering; this is not.
                return .failed(help: "Couldn't reach Anthropic's usage endpoint. Retrying shortly. Local Claude Code stats are still shown.",
                               transport: true)
            }
            return .failed(help: "Anthropic's usage endpoint returned an invalid answer. Local Claude Code stats are still shown.")
        }
        let payload = answer as? JSONObject ?? [:]

        // The account's week is `seven_day`, the row Claude Code's own /usage titles
        // "Current week (all models)". `seven_day_oauth_apps` is a side bucket it
        // groups with cowork and omelette and never shows as the weekly limit.
        var limits: [JSONObject] = []
        if let session = payload["five_hour"] as? JSONObject {
            let percent = normalizeUtilization(session["utilization"])
            if percent >= 0 { limits.append(limitEntry("Session (5-hour)", percent, ISOTime.normalizeReset(session["resets_at"]))) }
        }
        if let weekly = payload["seven_day"] as? JSONObject {
            let percent = normalizeUtilization(weekly["utilization"])
            if percent >= 0 { limits.append(limitEntry("Weekly (7-day)", percent, ISOTime.normalizeReset(weekly["resets_at"]))) }
        }
        limits += scopedLimits(payload)

        if limits.isEmpty { return .failed(help: "Anthropic's usage endpoint returned no limits. Local Claude Code stats are still shown.") }
        return .ok(limits)
    }

    static func collectLimits(_ token: Token, force: Bool, cacheName: String = "claude-limits.json") async -> LimitsResult {
        // `live` says the numbers came from Anthropic just now (or within the reuse
        // window) rather than from a cache kept past a failed or impossible probe.
        // `fetchedAtMs` says when they were measured, so a stale account can say
        // how old they are.
        var result = LimitsResult()
        result.authHelpText = authHelp

        // A panel that is opened and shut repeatedly must not turn into a request
        // per flick, so recent probe results are reused for a short window — and
        // kept as the answer of record when a later probe fails. Every account
        // keeps its own, so one account's allowance never stands in for another's.
        // Elapsed windows come back at zero. A home that says who it's signed in as
        // keeps claude-limits-<subscription>.json, and one that doesn't the
        // single-account claude-limits.json.
        let cache = LimitsCache.named(cacheName)
        let (fallback, keptAt) = cache.kept()
        result.fetchedAtMs = keptAt
        let now = Double(nowMs())

        // Probing needs a live token and only the Claude Code CLI can mint one: it
        // refreshes the credential store when it runs, so a machine left alone long
        // enough finds the saved token lapsed. Say so — an empty limits list with
        // nothing else set hides the whole section and explains nothing — and keep
        // showing the last numbers, resetting elapsed windows to zero.
        if token.accessToken.isEmpty {
            result.limits = fallback
            result.usageStatusText = Status.waitingForAuth
            return result
        }
        if token.expiresAtMs > 0 && Double(token.expiresAtMs) <= now {
            result.limits = fallback
            // A lapsed access token is routine, not a sign-out: it lives about eight
            // hours, and the CLI mints a new one from the refresh token the next time
            // it runs. Only a lapsed *refresh* token is a sign-in a person must redo,
            // and saying so either way sends people to `claude auth login` nightly --
            // which does not restore anything the CLI would not have restored itself.
            if Double(token.refreshExpiresAtMs) > now {
                result.usageStatusText = Status.limitsPaused
                result.authHelpText = "Claude Code's access token has lapsed"
                    + (fallback.isEmpty ? "." : " — showing the last known limits.")
                    + " Start Claude Code to refresh it; signing in again is not needed."
                return result
            }
            result.usageStatusText = Status.signInExpired
            result.authHelpText = "Claude Code's saved sign-in expired"
                + (fallback.isEmpty ? "." : " — showing the last known limits.")
                + " Start Claude Code, or run `claude auth login`, to refresh it."
            return result
        }

        // --force is a person asking for fresh numbers, so it skips the reuse window
        // entirely; the interval is there to absorb repeated panel opens, not to
        // overrule someone who pressed refresh.
        if cache.fresh(force) {
            result.limits = fallback
            result.live = true
            result.authHelpText = ""
            return result
        }

        switch await probeLimits(token.accessToken) {
        case .ok(let limits):
            result.limits = limits
            result.live = true
            result.authHelpText = ""
            result.fetchedAtMs = cache.save(limits)
            return result
        case let .failed(help, rateLimited, refused, transport):
            // The first probe after login often fires before DHCP has handed out a
            // route. Ask the shell to try again sooner than its regular interval.
            if transport { result.retryAdvised = true }
            if !fallback.isEmpty {
                result.limits = fallback
                result.authHelpText = help
                // Anthropic rate-limits this endpoint readily, and a 429 only says "ask
                // later": numbers measured minutes ago still describe the account. Any
                // other failure leaves them stale, as the collector contract has it.
                result.live = rateLimited && cache.youngerThan(currentEnoughSeconds)
            } else {
                result.usageStatusText = Status.limitsUnavailable("Claude")
                result.authHelpText = help
            }
            if refused { result.usageStatusText = Status.signInExpired }
            return result
        }
    }

    // MARK: - Accounts

    static func currentAccountID(_ home: URL) -> String {
        guard let account = readJSON(profilePath(home))["oauthAccount"] as? JSONObject, truthy(account["accountUuid"]) else { return "" }
        return str(account["accountUuid"])
    }

    static func currentAccountEmail(_ home: URL) -> String {
        guard let account = readJSON(profilePath(home))["oauthAccount"] as? JSONObject, truthy(account["emailAddress"]) else { return "" }
        return str(account["emailAddress"])
    }

    // Switching moves logins between homes holding this lock, so where each login
    // is and the login itself are read under it together, never either side of a move.
    static func accountsLocked<T>(_ body: () -> T) -> T {
        let root = Paths.accountsDir
        guard Paths.isDir(root) else { return body() }
        let fd = open(root.appendingPathComponent(".claude.lock").path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        flock(fd, LOCK_SH)
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    struct Login {
        var token: Token
        var plan: String
        var identity: String
        var email: String
    }

    static func accountLogin(_ account: JSONObject) -> Login {
        // `login` is where the account's login is now: ~/.claude while it's the one
        // sessions use, its own home while another is.
        let whereValue = truthy(account["login"]) ? account["login"] : account["home"]
        let configured = truthy(whereValue) ? str(whereValue) : nil
        let home = configured.map(expandPath) ?? defaultHome
        let (token, plan) = oauthLogin(home, configured: configured)
        // Who the home is signed in as now, not when it was added: a `claude auth
        // login` run in it by hand makes it a different subscription.
        return Login(token: token, plan: plan, identity: currentAccountID(home), email: currentAccountEmail(home))
    }

    static func accountLimits(_ account: JSONObject, _ login: Login, force: Bool) async -> JSONObject {
        // Keyed by the subscription, not the label: forget "Work" and add a different
        // "Work", and the new one must never fall back on the old one's allowance.
        var key = (login.identity.isEmpty ? str(account["accountId"]) : login.identity).cacheSafe
        if key.isEmpty { key = str(account["id"]) }
        // The primary home is keyed the same way once it says who it's signed in
        // as, so signing it in to another subscription never inherits the last
        // one's numbers; until then it keeps the single-account cache.
        let cacheName = (account["primary"] as? Bool == true && login.identity.isEmpty) ? "claude-limits.json" : "claude-limits-\(key).json"
        let limits = await collectLimits(login.token, force: force, cacheName: cacheName)
        return Accounts.entry(account, limits: limits, plan: login.plan, extra: login.email.isEmpty ? [:] : ["email": login.email])
    }
}
