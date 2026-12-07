import Foundation

// The account registry behind `agentbar account`.
//
// An account is a Claude Code, Codex, or Grok login AgentBar keeps a home for.
// The login you already have stays where the CLI put it (~/.claude, ~/.codex,
// ~/.grok) and is the primary account; added accounts get a home of their own
// under <accountsDir>/<provider>/<id>/ that holds only that account's
// credentials and links everything else back to the primary home, so
// conversation history, settings and skills stay one set across accounts.
//
// Each provider's registry is one JSON file beside those homes. It records
// which account is active — the one new sessions start as — how switching
// happens, and display-safe identity. Tokens never enter it and never leave
// this process.
//
// Claude sessions all start in ~/.claude, which holds the login of the seated
// account; every other Claude login waits in its own home. Switching moves the
// chosen login into ~/.claude, and running sessions follow on their next
// message. On macOS "the login" of a Claude home is its Keychain items
// (ClaudeLogin) plus the oauthAccount profile in its account file.

public struct AccountError: Error, CustomStringConvertible {
    public let message: String
    /// The exit status a command reports it with.
    public var status: Int32 = 1
    public init(_ message: String, status: Int32 = 1) { self.message = message; self.status = status }
    public var description: String { message }
}

public enum AccountProvider: String, CaseIterable, Sendable {
    case claude, codex, grok

    public var name: String {
        switch self { case .claude: "Claude"; case .codex: "Codex"; case .grok: "Grok" }
    }

    public var homeEnv: String {
        switch self { case .claude: "CLAUDE_CONFIG_DIR"; case .codex: "CODEX_HOME"; case .grok: "GROK_HOME" }
    }

    /// Everything a session reads or writes that isn't tied to the login. A
    /// missing directory is created in the primary home first; a missing file
    /// is linked anyway, so whichever account writes it first writes it there.
    var sharedDirs: [String] {
        switch self {
        case .claude: ["projects", "skills", "agents", "commands", "plugins", "hooks", "themes", "output-styles", "file-history", "todos", "plans"]
        case .codex: ["sessions", "archived_sessions", "prompts", "skills", "rules", "plugins"]
        case .grok: ["sessions", "skills", "agents", "plugins", "installed-plugins", "marketplace-cache", "hooks", "memory", "memory-v2", "rules", "commands", "workflows", "personas", "worktrees"]
        }
    }

    var sharedFiles: [String] {
        switch self {
        case .claude: ["settings.json", "CLAUDE.md", "history.jsonl", "keybindings.json"]
        case .codex: ["config.toml", "AGENTS.md", "history.jsonl", "hooks.json"]
        case .grok: ["config.toml", "AGENTS.md", "settings.json", "lsp.json", "pager.toml", "sandbox.toml", "trusted_folders.toml", "statusline.sh", "worktrees.db"]
        }
    }

    /// Keys copied from the primary's ~/.claude.json into a new account's, so a
    /// second login keeps MCP servers, folder trust and onboarding choices.
    var carriedKeys: [String] {
        self == .claude ? ["mcpServers", "projects", "theme", "hasCompletedOnboarding", "lastOnboardingVersion", "editorMode"] : []
    }

    /// Providers whose running sessions follow a switch: Claude Code re-reads
    /// its credentials when they change, while Codex keeps the account it
    /// started as.
    public var seated: Bool { self == .claude }

    /// The files a login is, in a home of Codex or Grok; Claude's is its
    /// Keychain items plus the profile in its account file.
    var loginFiles: [String] {
        switch self { case .claude: []; case .codex: ["auth.json"]; case .grok: ["auth.json", "settings_cache.json"] }
    }
}

/// One registered account. Unknown keys ride along in `extra`.
public struct AccountEntry {
    public var id = ""
    public var label = ""
    public var home = ""
    public var primary = false
    public var accountId = ""
    public var email = ""
    public var org = ""
    public var plan = ""
    public var extra: JSONObject = [:]

    static let known: Set<String> = ["id", "label", "home", "primary", "accountId", "email", "org", "plan", "login"]

    public init() {}

    public init(json: JSONObject) {
        id = str(json["id"]); label = str(json["label"]); home = str(json["home"])
        primary = json["primary"] as? Bool ?? false
        accountId = str(json["accountId"]); email = str(json["email"]); org = str(json["org"]); plan = str(json["plan"])
        extra = json.filter { !Self.known.contains($0.key) }
    }

    public var json: JSONObject {
        var out = extra
        out["id"] = id; out["label"] = label; out["home"] = home; out["primary"] = primary
        out["accountId"] = accountId; out["email"] = email; out["org"] = org; out["plan"] = plan
        return out
    }

    public var displayLabel: String { label.isEmpty ? id : label }

    mutating func update(_ identity: AccountIdentity) {
        accountId = identity.accountId; email = identity.email; org = identity.org; plan = identity.plan
    }
}

public struct AccountIdentity: Equatable {
    public var accountId = "", email = "", org = "", plan = ""
}

public final class AccountRegistry {
    public let provider: AccountProvider
    public var active = "main"
    public var threshold = AccountState.defaultThreshold
    public var alert = ""
    public var held = ""
    public var seated = ""
    public var accounts: [AccountEntry] = []

    init(provider: AccountProvider) { self.provider = provider }

    /// An account by id; `primary` names the login that was there first,
    /// whatever it's called now.
    public func index(_ id: String) -> Int? {
        if let i = accounts.firstIndex(where: { $0.id == id }) { return i }
        if id == "primary" { return accounts.firstIndex(where: \.primary) }
        return nil
    }

    public func find(_ id: String) -> AccountEntry? { index(id).map { accounts[$0] } }

    public var activeIndex: Int { index(active) ?? 0 }
    public var activeAccount: AccountEntry { accounts[activeIndex] }

    func json() -> JSONObject {
        var out: JSONObject = ["active": active, "threshold": threshold, "alert": alert, "held": held]
        if provider.seated { out["seated"] = seated }
        out["accounts"] = accounts.map { account -> JSONObject in
            var entry = account.json
            if provider.seated { entry["login"] = AccountState.loginHome(provider, self, account).path }
            return entry
        }
        return out
    }
}

public enum AccountState {
    public static let defaultThreshold = 95
    /// Ids an account can't take because something else already answers to
    /// them: `use next` cycles, a provider name is read as the provider when
    /// it comes first, and the menu's Add Account row is `.add`.
    static let reservedIds: Set<String> = ["next", "add", "claude", "codex", "grok", "primary"]
    static let loginReceipt = ".agentbar-login.json"

    // MARK: - Paths

    public static var accountsRoot: URL { Paths.accountsDir }

    public static func registryPath(_ provider: AccountProvider) -> URL { accountsRoot.appendingPathComponent("\(provider.rawValue).json") }

    static func usageRecordPath(_ provider: AccountProvider) -> URL { Paths.appSupport.appendingPathComponent("usage/\(provider.rawValue).json") }

    static func providerRoot(_ provider: AccountProvider) -> URL { accountsRoot.appendingPathComponent(provider.rawValue, isDirectory: true) }

    static func pendingRoot(_ provider: AccountProvider) -> URL { providerRoot(provider).appendingPathComponent(".pending", isDirectory: true) }

    /// The primary home is where the CLI keeps a login when nothing tells it
    /// otherwise. It is deliberately not read from CLAUDE_CONFIG_DIR /
    /// CODEX_HOME / GROK_HOME: those are how an added account is selected, so
    /// honoring them here would make whichever account launched this command
    /// look like the primary.
    public static func primaryHome(_ provider: AccountProvider) -> URL {
        Paths.home.appendingPathComponent(".\(provider.rawValue)", isDirectory: true)
    }

    static func accountHome(_ provider: AccountProvider, _ account: AccountEntry) -> URL {
        account.home.isEmpty ? primaryHome(provider) : URL(fileURLWithPath: account.home, isDirectory: true)
    }

    /// Claude keeps its account file beside the config dir for the default
    /// home (~/.claude.json) and inside it for any other.
    static func claudeAccountFile(_ home: URL) -> URL {
        same(home, primaryHome(.claude)) ? Paths.home.appendingPathComponent(".claude.json") : home.appendingPathComponent(".claude.json")
    }

    /// Where an account's login waits while another account is seated. The
    /// primary's login gets a home of its own the first time it's moved out.
    static func storeHome(_ provider: AccountProvider, _ account: AccountEntry) -> URL {
        if provider.seated && account.primary { return providerRoot(provider).appendingPathComponent(".primary", isDirectory: true) }
        return accountHome(provider, account)
    }

    /// Where an account's login is right now.
    static func loginHome(_ provider: AccountProvider, _ registry: AccountRegistry, _ account: AccountEntry) -> URL {
        if provider.seated { return account.id == registry.seated ? primaryHome(provider) : storeHome(provider, account) }
        return accountHome(provider, account)
    }

    /// The one string a home is exported as (CLAUDE_CONFIG_DIR, CODEX_HOME,
    /// GROK_HOME). Claude Code hashes that exact string into its Keychain
    /// service name, so ClaudeLogin keys a home by it too.
    public static func envPath(_ home: URL) -> String { home.standardizedFileURL.path }

    static func same(_ a: URL, _ b: URL) -> Bool { a.standardizedFileURL.path == b.standardizedFileURL.path }

    static func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

    // MARK: - Identity

    static func readAny(_ url: URL) -> Any? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return parseJSON(data)
    }

    static func planLabel(tier: String, subscription: String) -> String {
        if let range = tier.range(of: #"max_(\d+x)"#, options: [.regularExpression, .caseInsensitive]) {
            let match = tier[range]
            return "Max " + match.dropFirst(4)
        }
        guard let first = subscription.first else { return "" }
        return first.uppercased() + subscription.dropFirst()
    }

    /// Who a home is signed in as, from what the CLI wrote at login. Only
    /// display-safe fields come out; an empty accountId means nobody is
    /// signed in.
    public static func identity(_ provider: AccountProvider, _ home: URL) -> AccountIdentity {
        switch provider {
        case .claude:
            let account = obj(obj(readAny(claudeAccountFile(home)))["oauthAccount"])
            let login = ClaudeLogin.oauth(home)
            return AccountIdentity(accountId: str(account["accountUuid"]), email: str(account["emailAddress"]),
                                   org: str(account["organizationName"]),
                                   plan: planLabel(tier: str(login["rateLimitTier"]), subscription: str(login["subscriptionType"])))
        case .grok:
            // Grok keeps one login per issuer in auth.json, and the plan only
            // in the settings it caches from xAI, as a JSON string inside
            // that file.
            let auth = obj(readAny(home.appendingPathComponent("auth.json")))
            let login = auth.keys.sorted().lazy.compactMap { auth[$0] as? JSONObject }.first ?? [:]
            let payload = str(obj(readAny(home.appendingPathComponent("settings_cache.json")))["payload"])
            let settings = obj(obj(parseJSON(Data((payload.isEmpty ? "{}" : payload).utf8)))["settings"])
            return AccountIdentity(accountId: str(login["user_id"]), email: str(login["email"]), org: "",
                                   plan: str(settings["subscription_tier_display"]))
        case .codex:
            let tokens = obj(obj(readAny(home.appendingPathComponent("auth.json")))["tokens"])
            let claims = JWT.claims(str(tokens["id_token"]))
            let openai = obj(claims["https://api.openai.com/auth"])
            let plan = str(openai["chatgpt_plan_type"])
            let id = str(tokens["account_id"]).isEmpty ? str(openai["chatgpt_account_id"]) : str(tokens["account_id"])
            return AccountIdentity(accountId: id, email: str(claims["email"]), org: "",
                                   plan: plan.isEmpty ? "" : plan.prefix(1).uppercased() + plan.dropFirst())
        }
    }

    // MARK: - Registry

    static func slug(_ label: String) -> String {
        label.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func primaryEntry(_ provider: AccountProvider) -> AccountEntry {
        var entry = AccountEntry()
        entry.id = "main"; entry.label = "Main"; entry.primary = true
        entry.update(identity(provider, primaryHome(provider)))
        return entry
    }

    static func normalized(_ provider: AccountProvider, _ data: Any?) -> AccountRegistry {
        let registry = AccountRegistry(provider: provider)
        let raw = obj(data)
        if raw["active"] != nil { registry.active = str(raw["active"]) }
        if raw["alert"] != nil { registry.alert = str(raw["alert"]) }
        if raw["held"] != nil { registry.held = str(raw["held"]) }
        if raw["seated"] != nil { registry.seated = str(raw["seated"]) }
        var accounts = arr(raw["accounts"]).compactMap { $0 as? JSONObject }.filter { !str($0["id"]).isEmpty }.map(AccountEntry.init(json:))
        if !accounts.contains(where: \.primary) { accounts.insert(primaryEntry(provider), at: 0) }
        registry.accounts = accounts
        let threshold = raw["threshold"]
        if let n = jsonNumber(threshold), n.isFinite {
            registry.threshold = max(50, min(100, Int(n)))
        } else if let s = threshold as? String, let n = Int(s.trimmingCharacters(in: .whitespaces)) {
            registry.threshold = max(50, min(100, n))
        } else {
            registry.threshold = defaultThreshold
        }
        if registry.find(registry.active) == nil { registry.active = accounts[0].id }
        // A registry from before seating has the primary's login in ~/.claude.
        if provider.seated && !accounts.contains(where: { $0.id == registry.seated }) {
            registry.seated = accounts.first(where: \.primary)!.id
        }
        return registry
    }

    public static func load(_ provider: AccountProvider) -> AccountRegistry {
        normalized(provider, readAny(registryPath(provider)))
    }

    static func save(_ registry: AccountRegistry) throws {
        let path = registryPath(registry.provider)
        let dir = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        let data = try JSONSerialization.data(withJSONObject: registry.json(), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try writeAtomically(path, data + Data("\n".utf8), mode: 0o600)
    }

    /// Every change is read-modify-write under one lock per provider, so the
    /// panel, the limit alert run after each usage update, and a command typed
    /// at a prompt can't interleave and drop each other's edits. The usage
    /// collectors take the same lock (`<accountsDir>/.<provider>.lock`)
    /// before reading where each login is.
    public static func locked<T>(_ provider: AccountProvider, save saving: Bool = true, _ body: (AccountRegistry) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: accountsRoot, withIntermediateDirectories: true)
        return try withExclusiveLock(lockPath(provider)) {
            let registry = load(provider)
            let result = try body(registry)
            if saving { try save(registry) }
            return result
        }
    }

    public static func lockPath(_ provider: AccountProvider) -> URL { accountsRoot.appendingPathComponent(".\(provider.rawValue).lock") }

    // MARK: - Homes

    static func lexists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Lay the links that make an added account share everything but its
    /// login with the primary home. Safe to repeat: an existing link or real
    /// file is left as it is, so nothing an account wrote for itself is ever
    /// replaced.
    static func linkShared(_ provider: AccountProvider, _ home: URL) throws {
        let fm = FileManager.default
        let primary = primaryHome(provider)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        chmod(home.path, 0o700)
        for name in provider.sharedDirs {
            let shared = primary.appendingPathComponent(name)
            // A dangling symlink is the person's own setup, such as a dotfiles
            // link whose target hasn't synced yet, so leave it for its target
            // to appear.
            if isSymlink(shared) && !fm.fileExists(atPath: shared.path) { continue }
            try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        }
        for name in provider.sharedDirs + provider.sharedFiles {
            let target = home.appendingPathComponent(name)
            if lexists(target) { continue }
            try fm.createSymbolicLink(atPath: target.path, withDestinationPath: primary.appendingPathComponent(name).path)
        }
    }

    static func carrySettings(_ provider: AccountProvider, _ home: URL) throws {
        let keys = provider.carriedKeys
        guard !keys.isEmpty else { return }
        let source = obj(readAny(claudeAccountFile(primaryHome(provider))))
        let path = claudeAccountFile(home)
        var data = obj(readAny(path))
        for key in keys where source[key] != nil && data[key] == nil { data[key] = source[key] }
        try writePrivate(path, json: data)
    }

    static func writePrivate(_ path: URL, json: JSONObject) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .withoutEscapingSlashes])
        try writePrivate(path, data)
    }

    /// A dotfiles symlink stays a symlink; its target is what's replaced.
    static func writePrivate(_ path: URL, _ data: Data) throws {
        try writeAtomically(path.resolvingSymlinksInPath(), data, mode: 0o600)
    }

    static func writeReceipt(_ home: URL, _ receipt: JSONObject) throws {
        try writePrivate(home.appendingPathComponent(loginReceipt), json: receipt)
    }

    /// A login in progress gets a scratch home beside the real ones. Its
    /// receipt lets a completed login survive interruption without exposing
    /// credentials.
    public static func begin(_ provider: AccountProvider, label: String = "", owner: Int32 = 0) throws -> URL {
        let pending = pendingRoot(provider)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        chmod(pending.deletingLastPathComponent().path, 0o700)
        var template = Array(pending.appendingPathComponent("login-XXXXXX").path.utf8CString)
        guard let made = mkdtemp(&template) else { throw AccountError("Couldn't make a home for the sign-in.") }
        let home = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        do {
            try linkShared(provider, home)
            try writeReceipt(home, ["label": label, "owner": Int(owner), "started": owner > 0 ? AgentRuntime.processes.startStamp(owner) : ""])
        } catch {
            discardHome(provider, home)
            throw error
        }
        return home
    }

    /// A home's directory and, for Claude, the Keychain login filed under it.
    static func discardHome(_ provider: AccountProvider, _ home: URL) {
        if provider == .claude && !same(home, primaryHome(.claude)) { ClaudeLogin.forget(home) }
        try? FileManager.default.removeItem(at: home)
    }

    static func isPending(_ provider: AccountProvider, _ home: URL) -> Bool {
        same(home.deletingLastPathComponent(), pendingRoot(provider))
    }

    /// Moves a Claude login filed under one home's path to another's.
    static func moveClaudeLogin(from source: URL, to target: URL) throws {
        guard let blob = ClaudeLogin.read(source) else { return }
        try ClaudeLogin.write(target, blob)
        ClaudeLogin.forget(source)
    }

    /// Adds the login made in a pending home as a new account.
    @discardableResult
    public static func register(_ provider: AccountProvider, label rawLabel: String, pending: URL) throws -> AccountEntry {
        let pending = pending.standardizedFileURL
        guard isPending(provider, pending) else { throw AccountError("\(pending.path) is not a pending \(provider.name) login") }

        let found = identity(provider, pending)
        if found.accountId.isEmpty || (provider == .claude && !ClaudeLogin.hasLogin(pending)) {
            discardHome(provider, pending)
            throw AccountError("The login didn't finish, so no account was added.")
        }

        return try locked(provider, save: false) { registry in
            try settle(provider, registry)
            // Each home is asked who it is now, not trusted from when it was
            // added: a `claude auth login` run by hand in ~/.claude changes
            // the primary.
            for i in registry.accounts.indices {
                registry.accounts[i].update(identity(provider, loginHome(provider, registry, registry.accounts[i])))
            }
            if let existing = registry.accounts.first(where: { $0.accountId == found.accountId }) {
                discardHome(provider, pending)
                if !found.email.isEmpty {
                    throw AccountError("That's \(existing.displayLabel) (\(found.email)). Try again, and sign in as the other account in the private window.")
                }
                throw AccountError("That's \(existing.displayLabel) (already added). Try again, and sign in as the other account in the private window.")
            }

            var label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if label.isEmpty { label = found.email.split(separator: "@").first.map(String.init) ?? "" }
            if label.isEmpty { label = "Account" }
            let id = uniqueId(provider, registry, label)

            // A failed write goes back to pending for recovery. The receipt
            // also covers abrupt death between moving the home and saving the
            // registry, and names where a Claude login was filed before.
            try carrySettings(provider, pending)
            let home = providerRoot(provider).appendingPathComponent(id, isDirectory: true)
            var entry = AccountEntry()
            entry.id = id; entry.label = label; entry.home = home.path; entry.primary = false
            entry.update(found)
            var receipt = obj(readAny(pending.appendingPathComponent(loginReceipt)))
            receipt["entry"] = entry.json
            receipt["pending"] = pending.path
            try writeReceipt(pending, receipt)
            try FileManager.default.moveItem(at: pending, to: home)
            do {
                if provider == .claude { try moveClaudeLogin(from: pending, to: home) }
                registry.accounts.append(entry)
                try save(registry)
            } catch {
                if registry.accounts.last?.id == id { registry.accounts.removeLast() }
                if provider == .claude { try? moveClaudeLogin(from: home, to: pending) }
                try? FileManager.default.moveItem(at: home, to: pending)
                throw error
            }
            try? FileManager.default.removeItem(at: home.appendingPathComponent(loginReceipt))
            return entry
        }
    }

    static func recoverHome(_ provider: AccountProvider, _ home: URL) throws -> AccountEntry? {
        let receiptURL = home.appendingPathComponent(loginReceipt)
        guard let receipt = readAny(receiptURL) as? JSONObject else { return nil }
        let owner = Int32(truncatingIfNeeded: number(receipt["owner"]))
        if owner > 0, !str(receipt["started"]).isEmpty, AgentRuntime.processes.startStamp(owner) == str(receipt["started"]) { return nil }
        // A surviving CLI may still be writing credentials after its parent died.
        if homeInUse(provider, home) { return nil }
        // A crash between moving a Claude home and moving its login leaves
        // the login filed under the pending path the receipt names.
        if provider == .claude, !isPending(provider, home), !ClaudeLogin.hasLogin(home), !str(receipt["pending"]).isEmpty {
            try? moveClaudeLogin(from: URL(fileURLWithPath: str(receipt["pending"]), isDirectory: true), to: home)
        }
        if identity(provider, home).accountId.isEmpty { return nil }
        // Claude writes its identity and credentials separately. An identity
        // alone does not mean the OAuth exchange finished.
        if provider == .claude && !ClaudeLogin.hasLogin(home) { return nil }
        if isPending(provider, home) {
            do {
                return try register(provider, label: str(receipt["label"]), pending: home)
            } catch let error as AccountError {
                // Duplicate and unfinished logins are removed by register itself.
                if FileManager.default.fileExists(atPath: home.path) { throw error }
                return nil
            }
        }

        // A crash between moving the home and saving the registry is also
        // recoverable: the receipt holds the exact entry prepared before moving.
        return try locked(provider, save: false) { registry -> AccountEntry? in
            // Another recovery or removal may have changed the home while we waited.
            guard Paths.isDir(home), let receipt = readAny(receiptURL) as? JSONObject else { return nil }
            let found = identity(provider, home)
            if found.accountId.isEmpty || homeInUse(provider, home) { return nil }
            if registry.accounts.contains(where: { same(accountHome(provider, $0), home) }) {
                // A committed account may have been renamed since the crash.
                try? FileManager.default.removeItem(at: receiptURL)
                return nil
            }
            guard let raw = receipt["entry"] as? JSONObject, str(raw["home"]) == home.path, str(raw["id"]) == home.lastPathComponent else { return nil }
            var entry = AccountEntry(json: raw)
            if registry.accounts.contains(where: { identity(provider, loginHome(provider, registry, $0)).accountId == found.accountId }) {
                // A retry may already have registered this login under another home.
                discardHome(provider, home)
                return nil
            }
            if registry.find(entry.id) != nil {
                // Preserve the login, but choose a free name rather than blocking adds.
                entry.id = uniqueId(provider, registry, entry.label)
            }
            entry.update(found)
            registry.accounts.append(entry)
            try save(registry)
            try? FileManager.default.removeItem(at: receiptURL)
            return entry
        }
    }

    public static func recover(_ provider: AccountProvider) -> [AccountEntry] {
        let fm = FileManager.default
        let root = providerRoot(provider)
        let pending = ((try? fm.contentsOfDirectory(atPath: pendingRoot(provider).path)) ?? []).filter { $0.hasPrefix("login-") }.sorted()
            .map { pendingRoot(provider).appendingPathComponent($0, isDirectory: true) }
        let homes = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            .map { root.appendingPathComponent($0, isDirectory: true) }.filter { Paths.isDir($0) }
        var recovered: [AccountEntry] = []
        for home in pending + homes {
            do {
                if let entry = try recoverHome(provider, home) { recovered.append(entry) }
            } catch {
                // Keep the receipt for another attempt; one failed candidate
                // must not prevent other accounts and providers from refreshing.
                warn("Could not recover \(provider.rawValue) account \(home.lastPathComponent): \(error)")
            }
        }
        return recovered
    }

    /// The id an account answers to, from its label. It can't clash with
    /// another account, a routing keyword, or a home left under that name by
    /// an account that has since been renamed.
    static func uniqueId(_ provider: AccountProvider, _ registry: AccountRegistry, _ label: String, keep: Int? = nil) -> String {
        let base = slug(label).isEmpty ? "account" : slug(label)
        var id = base, n = 2
        while true {
            let taken = registry.accounts.firstIndex(where: { $0.id == id }) ?? (id == "primary" ? registry.index(id) : nil)
            if !reservedIds.contains(id) && (taken == nil || taken == keep) {
                if keep != nil || !lexists(providerRoot(provider).appendingPathComponent(id)) { return id }
            }
            id = "\(base)-\(n)"; n += 1
        }
    }

    /// A new label, and the id that follows from it. The home stays where it
    /// is: sessions already running in it hold that path.
    @discardableResult
    public static func rename(_ provider: AccountProvider, _ target: String, _ rawLabel: String) throws -> AccountEntry {
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { throw AccountError("Give the account a name") }
        return try locked(provider) { registry in
            guard let i = registry.index(target) else { throw AccountError("No \(provider.name) account named \(target)") }
            let old = registry.accounts[i].id
            let newId = uniqueId(provider, registry, label, keep: i)
            if !registry.accounts[i].primary && registry.accounts[i].home.isEmpty {
                registry.accounts[i].home = accountHome(provider, registry.accounts[i]).path
            }
            if registry.active == old { registry.active = newId }
            if registry.held == old { registry.held = newId }
            if registry.seated == old { registry.seated = newId }
            registry.alert = ""
            registry.accounts[i].id = newId
            registry.accounts[i].label = label
            return registry.accounts[i]
        }
    }

    /// Save who each home is signed in as now. A login run in a home, through
    /// the panel or the CLI, changes it, and the usage records take their
    /// names and emails from here.
    public static func refresh(_ provider: AccountProvider) throws {
        _ = recover(provider)
        try locked(provider) { registry in
            try settle(provider, registry)
            for i in registry.accounts.indices {
                registry.accounts[i].update(identity(provider, loginHome(provider, registry, registry.accounts[i])))
            }
        }
    }

    public struct Followed {
        public var seated = false
        public var moved = false
        public var holders: [Int32] = []
        public var running: String?
        public var json: JSONObject {
            var out: JSONObject = ["seated": seated, "moved": moved, "holders": holders.map(Int.init)]
            if let running { out["running"] = running }
            return out
        }
    }

    /// Makes an account active and, for Claude, moves its login into
    /// ~/.claude so running sessions follow; says whether they did, and what
    /// held them back.
    public static func use(_ provider: AccountProvider, _ rawTarget: String) throws -> (previous: AccountEntry, active: AccountEntry, followed: Followed) {
        try locked(provider) { registry in
            try settle(provider, registry)
            let previous = registry.activeAccount
            var target = rawTarget
            if target == "next" {
                let ids = registry.accounts.map(\.id)
                target = ids[((ids.firstIndex(of: previous.id) ?? 0) + 1) % ids.count]
            }
            guard let account = registry.find(target) else { throw AccountError("No \(provider.name) account named \(target)") }
            registry.active = account.id
            registry.alert = ""
            // Every caller is a person choosing, so nothing is said about how
            // full it is.
            registry.held = account.id
            let followed = try follow(provider, registry, account)
            if provider.seated {
                if !followed.seated { _ = try prepareStore(provider, account) }
            } else if !account.primary {
                try linkShared(provider, accountHome(provider, account))
            }
            return (previous, account, followed)
        }
    }

    // MARK: - Processes holding a home

    /// The processes started in this home, other than this one. Moving or
    /// removing its login would pull it out from under them, which must
    /// never happen.
    static func homeUsers(_ provider: AccountProvider, _ home: URL) -> [Int32] {
        let want = resolved(home)
        return AgentRuntime.processes.processes().filter { process in
            guard let value = process.env[provider.homeEnv], !value.isEmpty else { return false }
            return resolved(URL(fileURLWithPath: value)) == want
        }.map(\.pid)
    }

    /// The CLI's processes started as the primary, which name no home:
    /// they're found by the program they run instead.
    static func primaryUsers(_ provider: AccountProvider) -> [Int32] {
        AgentRuntime.processes.processes().filter { process in
            guard process.args.prefix(2).contains(where: { !$0.isEmpty && (URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent == provider.rawValue) }) else { return false }
            return (process.env[provider.homeEnv] ?? "").isEmpty
        }.map(\.pid)
    }

    static func homeInUse(_ provider: AccountProvider, _ home: URL) -> Bool { !homeUsers(provider, home).isEmpty }

    // MARK: - Seating

    /// An account's own home, ready to hold its login or start a session in.
    /// The primary's is made the first time it's needed, with the primary's
    /// settings.
    static func prepareStore(_ provider: AccountProvider, _ account: AccountEntry) throws -> URL {
        let home = storeHome(provider, account)
        let fresh = !lexists(home)
        try linkShared(provider, home)
        if fresh { try carrySettings(provider, home) }
        return home
    }

    /// Claude Code's own lock directories, each stale once its mtime is that
    /// old: a refresh holds <home>/.oauth_refresh.lock and <home>.lock, a
    /// config write ~/.claude.json.lock. (Still in Claude Code 2.1.337.)
    static func claudeLocks(_ homes: [URL]) -> [(URL, TimeInterval)] {
        var seen = Set<String>(), locks: [(URL, TimeInterval)] = []
        for home in homes where seen.insert(home.standardizedFileURL.path).inserted {
            locks.append((home.appendingPathComponent(".oauth_refresh.lock"), 60))
            locks.append((URL(fileURLWithPath: resolved(home) + ".lock"), 60))
        }
        return locks + [(URL(fileURLWithPath: claudeAccountFile(primaryHome(.claude)).path + ".lock"), 10)]
    }

    static func withLockDirs<T>(_ locks: [(URL, TimeInterval)], wait: TimeInterval = 15, _ body: () throws -> T) throws -> T {
        var held: [URL] = []
        defer { for path in held.reversed() { rmdir(path.path) } }
        let deadline = Date().addingTimeInterval(wait)
        for (path, stale) in locks {
            while true {
                if mkdir(path.path, 0o755) == 0 { held.append(path); break }
                if errno != EEXIST {
                    // The directory holding it isn't there yet: nobody holds it.
                    if errno == ENOENT { try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true); continue }
                    throw AccountError("Couldn't take \(path.lastPathComponent).")
                }
                if let mtime = (try? FileManager.default.attributesOfItem(atPath: path.path))?[.modificationDate] as? Date,
                   Date().timeIntervalSince(mtime) > stale {
                    rmdir(path.path)
                    continue
                }
                if Date() > deadline { throw AccountError("A Claude session is renewing its sign-in. Try again in a moment.") }
                usleep(200_000)
            }
        }
        return try body()
    }

    /// Refuses an account file that exists but doesn't parse: ~/.claude.json
    /// holds far more than the login, and rewriting it from empty would lose
    /// the rest.
    static func accountConfig(_ path: URL) throws -> JSONObject {
        guard lexists(path) else { return [:] }
        guard let data = readAny(path) as? JSONObject else { throw AccountError("\(path.path) can't be read, so no login was moved.") }
        return data
    }

    static func putLogin(_ home: URL, _ blob: ClaudeLogin.Blob, profile: Any?) throws {
        let path = claudeAccountFile(home)
        var config = try accountConfig(path)
        if let profile, !(profile is NSNull) { config["oauthAccount"] = profile } else { config.removeValue(forKey: "oauthAccount") }
        try ClaudeLogin.write(home, blob)
        try writePrivate(path, json: config)
    }

    /// Swaps the target's login into ~/.claude under Claude's locks, so no
    /// session refreshes mid-move. Returns the processes holding the
    /// target's home, which block it.
    static func seat(_ provider: AccountProvider, _ registry: AccountRegistry, _ target: AccountEntry) throws -> [Int32] {
        guard provider.seated, registry.seated != target.id else { return [] }
        let source = storeHome(provider, target)
        let primary = primaryHome(provider)
        var users = homeUsers(provider, source)
        if !users.isEmpty || !ClaudeLogin.hasLogin(source) { return users }
        guard let current = registry.find(registry.seated) else { return [] }
        let park = try prepareStore(provider, current)
        return try withLockDirs(claudeLocks([primary, source, park])) {
            // A session may have started there while the locks were awaited.
            users = homeUsers(provider, source)
            if !users.isEmpty { return users }
            let seatedLogin = ClaudeLogin.hasLogin(primary) ? ClaudeLogin.read(primary) : nil
            let seatedProfile = try accountConfig(claudeAccountFile(primary))["oauthAccount"]
            guard let login = ClaudeLogin.read(source) else { return [] }
            let profile = try accountConfig(claudeAccountFile(source))["oauthAccount"]
            if let seatedLogin { try putLogin(park, seatedLogin, profile: seatedProfile) }
            do {
                try putLogin(primary, login, profile: profile)
            } catch {
                // Half a move would leave ~/.claude's token and profile naming
                // two different accounts. The parked copy is cleared by the
                // next settle.
                if let seatedLogin { try? putLogin(primary, seatedLogin, profile: seatedProfile) }
                throw error
            }
            users = homeUsers(provider, source)
            if !users.isEmpty {
                if let seatedLogin { try putLogin(primary, seatedLogin, profile: seatedProfile) }
                return users
            }
            registry.seated = target.id
            try save(registry)
            // Only now that ~/.claude has it: a login is kept in one place,
            // since a refresh token works once and a copy left here would die
            // at the next one.
            ClaudeLogin.forget(source)
            return []
        }
    }

    /// A move cut short leaves ~/.claude's very token in some home as well:
    /// that account is seated, the copy goes, and ~/.claude takes its profile
    /// again.
    static func settle(_ provider: AccountProvider, _ registry: AccountRegistry) throws {
        guard provider.seated else { return }
        let primary = primaryHome(provider)
        let login = ClaudeLogin.oauth(primary)
        guard !login.isEmpty else { return }
        guard let holder = registry.accounts.first(where: { NSDictionary(dictionary: ClaudeLogin.oauth(storeHome(provider, $0))).isEqual(to: login) }) else { return }
        let store = storeHome(provider, holder)
        let profile = try accountConfig(claudeAccountFile(store))["oauthAccount"]
        let path = claudeAccountFile(primary)
        let config = try accountConfig(path)
        if let profile = profile as? JSONObject, str(obj(config["oauthAccount"])["accountUuid"]) != str(profile["accountUuid"]) {
            try withLockDirs(claudeLocks([])) {
                var config = try accountConfig(path)
                config["oauthAccount"] = profile
                try writePrivate(path, json: config)
            }
        }
        // Saved before the copy goes, since the copy is the only other record
        // of whose token ~/.claude holds, and the command that called this
        // may fail.
        if registry.seated != holder.id {
            registry.seated = holder.id
            try save(registry)
        }
        if !homeInUse(provider, store) { ClaudeLogin.forget(store) }
    }

    /// A Claude account signed in again in a scratch home, installed where
    /// its login lives under the same locks as a move, and only if it's the
    /// same account.
    @discardableResult
    public static func relogin(_ provider: AccountProvider, _ target: String, pending rawPending: URL) throws -> AccountEntry {
        let pending = rawPending.standardizedFileURL
        guard provider.seated, isPending(provider, pending) else { throw AccountError("\(pending.path) is not a pending \(provider.name) login") }
        defer { discardHome(provider, pending) }
        let found = identity(provider, pending)
        guard !found.accountId.isEmpty, let blob = ClaudeLogin.read(pending), ClaudeLogin.hasLogin(pending) else {
            throw AccountError("The \(provider.name) sign-in didn't finish.")
        }
        return try locked(provider) { registry in
            try settle(provider, registry)
            guard let i = registry.index(target) else { throw AccountError("No \(provider.name) account named \(target)") }
            let account = registry.accounts[i]
            if !account.accountId.isEmpty && account.accountId != found.accountId {
                throw AccountError("That's \(found.email.isEmpty ? found.accountId : found.email), not \(account.displayLabel). Try again, and sign in as \(account.displayLabel).")
            }
            let home = loginHome(provider, registry, account)
            if !same(home, primaryHome(provider)) { _ = try prepareStore(provider, account) }
            let profile = try accountConfig(claudeAccountFile(pending))["oauthAccount"]
            try withLockDirs(claudeLocks([home])) { try putLogin(home, blob, profile: profile) }
            registry.accounts[i].update(identity(provider, home))
            return registry.accounts[i]
        }
    }

    static func follow(_ provider: AccountProvider, _ registry: AccountRegistry, _ account: AccountEntry) throws -> Followed {
        guard provider.seated else { return Followed() }
        let before = registry.seated
        let holders = try seat(provider, registry, account)
        return Followed(seated: registry.seated == account.id, moved: registry.seated != before, holders: holders,
                        running: registry.find(registry.seated)?.displayLabel)
    }

    static func refuseInUse(_ provider: AccountProvider, _ home: URL, _ account: AccountEntry) throws {
        if homeInUse(provider, home) {
            throw AccountError("A running \(provider.name) session uses \(account.displayLabel). Quit it first, then remove the account.")
        }
    }

    /// Only an account's own directory goes. Its links point into the primary
    /// home, and removing a directory removes a link without following it.
    static func removeHome(_ provider: AccountProvider, _ home: URL) {
        guard same(home.deletingLastPathComponent(), providerRoot(provider)) else { return }
        discardHome(provider, home)
    }

    /// Signs a home out here without logging out, which would revoke the
    /// sign-in everywhere else it's used too.
    static func forgetLogin(_ provider: AccountProvider, _ home: URL) throws {
        if provider == .claude {
            try withLockDirs(claudeLocks([home])) {
                // Read first: an account file that can't be read stops this
                // before the credentials go.
                let path = claudeAccountFile(home)
                var config = try accountConfig(path)
                ClaudeLogin.forget(home)
                if config.removeValue(forKey: "oauthAccount") != nil { try writePrivate(path, json: config) }
            }
        } else {
            for name in provider.loginFiles { try? FileManager.default.removeItem(at: home.appendingPathComponent(name)) }
        }
    }

    /// The primary home is shared by every account, so it stays: the account
    /// taking over as primary puts its login in it. Returns the homes to
    /// delete once the registry is saved, so a save that fails leaves every
    /// login somewhere a retry finds it.
    static func promote(_ provider: AccountProvider, _ registry: AccountRegistry, old: AccountEntry, successor: Int) throws -> [URL] {
        let own = accountHome(provider, registry.accounts[successor])
        try refuseInUse(provider, own, registry.accounts[successor])
        var gone: [URL]
        if provider.seated {
            // Seated already, so its login is in ~/.claude and the old
            // primary's in the store primaries keep theirs in, which goes
            // with it.
            let parked = storeHome(provider, old)
            try refuseInUse(provider, parked, old)
            gone = [parked, own]
        } else {
            let primary = primaryHome(provider)
            try refuseInUse(provider, primary, old)
            if !primaryUsers(provider).isEmpty {
                throw AccountError("A running \(provider.name) session uses \(old.displayLabel). Quit it first, then remove the account.")
            }
            // Copied, not moved: its own home keeps the login until the
            // registry says the primary home holds it.
            let fm = FileManager.default
            for name in provider.loginFiles {
                let target = primary.appendingPathComponent(name).resolvingSymlinksInPath()
                let source = own.appendingPathComponent(name)
                if fm.fileExists(atPath: source.path) {
                    let staged = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).agentbar")
                    try? fm.removeItem(at: staged)
                    try fm.copyItem(at: source, to: staged)
                    guard Darwin.rename(staged.path, target.path) == 0 else { throw AccountError("Couldn't move \(name) into \(primary.path).") }
                } else {
                    try? fm.removeItem(at: target)
                }
            }
            gone = [own]
        }
        registry.accounts[successor].home = ""
        registry.accounts[successor].primary = true
        return gone
    }

    /// Forgets an account. One that sessions use hands them to another
    /// account first, the primary hands that role on, and the only one is
    /// signed out here. The account comes back with `last` saying whether it
    /// was the only one.
    public static func remove(_ provider: AccountProvider, _ target: String) throws -> (account: AccountEntry, last: Bool) {
        try locked(provider, save: false) { registry in
            try settle(provider, registry)
            guard let index = registry.index(target) else { throw AccountError("No \(provider.name) account named \(target)") }
            var account = registry.accounts[index]
            let others = registry.accounts.filter { $0.id != account.id }
            if others.isEmpty {
                // The only account is the primary, its login in the primary home.
                let home = primaryHome(provider)
                try forgetLogin(provider, home)
                account.update(identity(provider, home))
                registry.accounts[index] = account
                registry.alert = ""; registry.held = ""
                try save(registry)
                return (account, true)
            }
            // The account seated in ~/.claude takes over, so no login moves
            // twice; else the primary, else the next one.
            let successor = others.first(where: { provider.seated && $0.id == registry.seated })
                ?? others.first(where: \.primary) ?? others[0]
            if provider.seated && registry.seated == account.id {
                let holders = try seat(provider, registry, successor)
                if registry.seated == account.id {
                    if !holders.isEmpty {
                        throw AccountError("A running \(provider.name) session uses \(successor.displayLabel), so sessions can't move to it. Quit it first, then remove \(account.displayLabel).")
                    }
                    throw AccountError("\(successor.displayLabel) isn't signed in, so sessions can't move to it. Sign it in again first, then remove \(account.displayLabel).")
                }
            }

            var gone: [URL]
            if account.primary {
                gone = try promote(provider, registry, old: account, successor: registry.index(successor.id)!)
            } else {
                let home = accountHome(provider, account)
                try refuseInUse(provider, home, account)
                gone = [home]
            }
            registry.accounts.removeAll { $0.id == account.id }
            if registry.active == account.id { registry.active = successor.id }
            registry.alert = ""
            if registry.held == account.id { registry.held = "" }
            try save(registry)
            for home in gone { removeHome(provider, home) }
            return (account, false)
        }
    }

    @discardableResult
    public static func setThreshold(_ provider: AccountProvider, _ raw: String) throws -> Int {
        guard let value = Int(raw.trimmingCharacters(in: .whitespaces)) else { throw AccountError("The threshold is a percentage between 50 and 100") }
        return try locked(provider) { registry in
            registry.threshold = max(50, min(100, value))
            registry.alert = ""
            return registry.threshold
        }
    }

    // MARK: - Reading

    /// The registry as the panel reads it. Identity is re-read from each home
    /// rather than trusted from the registry: a `claude auth login` run by
    /// hand in a home changes who it is.
    public static func summary(_ provider: AccountProvider, _ registry: AccountRegistry) -> JSONObject {
        for i in registry.accounts.indices {
            registry.accounts[i].update(identity(provider, loginHome(provider, registry, registry.accounts[i])))
        }
        return [
            "provider": provider.rawValue,
            "name": provider.name,
            "active": registry.active,
            "threshold": registry.threshold,
            "accounts": registry.accounts.map { account -> JSONObject in
                ["id": account.id, "label": account.label, "email": account.email, "org": account.org, "plan": account.plan,
                 "primary": account.primary, "home": loginHome(provider, registry, account).path,
                 "active": account.id == registry.active, "signedIn": !account.accountId.isEmpty]
            },
        ]
    }

    /// The CLAUDE_CONFIG_DIR / CODEX_HOME / GROK_HOME new sessions start
    /// with: nil for the primary home, so launching there needs no
    /// environment at all. A Claude account starts in its own home only
    /// while its login couldn't move into ~/.claude.
    public static func launchHome(_ provider: AccountProvider) -> String? {
        guard let raw = readAny(registryPath(provider)) else { return nil }
        let registry = normalized(provider, raw)
        let account = registry.activeAccount
        if provider.seated {
            return account.id != registry.seated ? envPath(storeHome(provider, account)) : nil
        }
        return account.primary ? nil : envPath(accountHome(provider, account))
    }

    /// Where each account's login is now, for signing it in again there.
    public static func homes(_ provider: AccountProvider) -> [(id: String, home: URL, active: Bool, primary: Bool)] {
        let registry = load(provider)
        return registry.accounts.map { ($0.id, loginHome(provider, registry, $0), $0.id == registry.active, $0.primary) }
    }
}
