import Foundation

// Signing in to an agent subscription.
//
// --check prints, per provider, whether adding one now would be its first
// sign-in or an additional account. --events is for the panel: progress
// arrives as `@@agentbar <event> <detail>` lines (status, paste, key, done,
// error) mixed into the CLI's own output, which passes through line by line
// (it carries the device codes and sign-in URLs the panel scrapes); nothing
// waits on a terminal; a pasted code or key arrives on stdin; SIGTERM
// cancels. --reauth <account> signs an account that's already here in again,
// in its own home.

public enum AccountAdd {
    public static let eventPrefix = "@@agentbar"

    /// A provider the add flow knows: its display name, the app that's ready
    /// once signed in, the harness that codes on it, and how it signs in.
    public struct Provider {
        public var id: String
        public var name: String
        public var app: String
        public var harness: String
        /// The CLI's own login; empty for account providers (chosen per home)
        /// and key providers.
        public var login: [String] = []
        /// OpenCode's id for a pay-as-you-go key.
        public var keyProvider: String?
        public var accounts: Bool { AccountProvider(rawValue: id) != nil }
    }

    public static func provider(_ raw: String) -> Provider? {
        switch raw {
        case "claude": return Provider(id: "claude", name: "Claude", app: "Claude Code", harness: "claude", login: ["claude", "auth", "login"])
        case "codex": return Provider(id: "codex", name: "Codex", app: "Codex", harness: "codex", login: ["codex", "login"])
        case "grok": return Provider(id: "grok", name: "Grok", app: "Grok Build", harness: "grok", login: ["grok", "login"])
        // A Gemini subscription is signed in to through Antigravity, its harness.
        case "agy", "gemini": return Provider(id: "agy", name: "Gemini", app: "Antigravity", harness: "agy", login: ["agy", "acp", "--login"])
        case "muse": return Provider(id: "muse", name: "Muse", app: "Muse Code", harness: "muse", login: ["muse", "login"])
        // One OpenCode Console sign-in covers Zen and Go.
        case "opencode": return Provider(id: "opencode", name: "OpenCode", app: "OpenCode", harness: "opencode", login: ["opencode", "auth", "login", "opencode", "--method", "device"])
        case "copilot": return Provider(id: "copilot", name: "Copilot", app: "GitHub Copilot", harness: "copilot", login: ["copilot", "login"])
        case "cursor", "cursor-agent": return Provider(id: "cursor", name: "Cursor", app: "Cursor CLI", harness: "cursor-agent", login: ["cursor-agent", "login"])
        case "kimi": return Provider(id: "kimi", name: "Kimi", app: "Kimi", harness: "kimi", login: ["kimi", "login"])
        default:
            // No CLI of their own: an API key is the sign-in, and OpenCode runs on it.
            guard let key = AgentCatalog.keyProviders[raw] else { return nil }
            let name = AgentCatalog.names[raw] ?? raw
            return Provider(id: raw, name: name, app: name, harness: "opencode", keyProvider: key)
        }
    }

    /// Providers `--check` reports as signing in once each.
    public static let singleSignIn = ["agy", "copilot", "cursor", "kimi", "minimax", "muse", "opencode", "openrouter", "synthetic", "zai"]

    /// Whether a provider's own home (~/.claude, ~/.codex, ~/.grok) is signed
    /// in. For Claude that's whichever account sessions use.
    public static func primarySignedIn(_ provider: AccountProvider) -> Bool {
        let summary = AccountState.summary(provider, AccountState.load(provider))
        let home = AccountState.primaryHome(provider).path
        return arr(summary["accounts"]).compactMap { $0 as? JSONObject }.contains {
            str($0["home"]) == home && ($0["signedIn"] as? Bool ?? false)
        }
    }

    /// `--check`'s lines: `<id> first|additional`.
    public static func checkLines() -> [String] {
        AccountProvider.allCases.map { "\($0.rawValue) \(primarySignedIn($0) ? "additional" : "first")" }
            + singleSignIn.map { "\($0) first" }
    }

    /// What a key check's usage status means: nil when
    /// the provider vouched for the key, else the failure to report.
    public enum KeyVerdict: Equatable { case accepted, refused, unchecked }

    public static func keyVerdict(provider: String, status: String?) -> KeyVerdict {
        // A key the provider answered for is fine even when the account is
        // empty, and OpenRouter says its balance is unavailable only after
        // the key itself was accepted; any other status means the provider
        // wasn't reached.
        guard let status else { return .unchecked }
        switch status {
        case Status.healthy, Status.outOfCredits: return .accepted
        case Status.signInExpired: return .refused
        case Status.balanceUnavailable: return provider == "openrouter" ? .accepted : .unchecked
        default: return .unchecked
        }
    }

    /// Asks the provider about a key: the usage status its collector
    /// reports, run in a sandbox home with only that key, or nil when the
    /// check couldn't run. The CLI sets it (it runs `agentbar collect`).
    nonisolated(unsafe) public static var keyCheck: (_ provider: String, _ key: String) -> String? = { _, _ in nil }
}

/// One run of `agentbar account add`.
public final class AccountAddRun {
    public let provider: AccountAdd.Provider
    public var label: String
    public let events: Bool
    public let reauth: String?
    var output: (String) -> Void
    /// A half-made home to remove on cancel or failure.
    var pendingHome: URL?
    var browserShim: URL?
    var child: Process?

    public init(provider: AccountAdd.Provider, label: String = "", events: Bool, reauth: String? = nil,
                output: @escaping (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }) {
        self.provider = provider; self.label = label; self.events = events; self.reauth = reauth; self.output = output
    }

    func emit(_ event: String, _ detail: String) { output("\(AccountAdd.eventPrefix) \(event) \(detail)") }

    func say(_ text: String) { events ? emit("status", text) : output(text) }

    func fail(_ text: String, status: Int32 = 1) -> AccountError {
        if events {
            emit("error", text)
            AgentRuntime.notifier.post(title: "Couldn't add \(provider.name)", body: text, action: nil)
        } else {
            FileHandle.standardError.write(Data((text + "\n").utf8))
        }
        return AccountError(text, status: status)
    }

    enum Ready { case ready, more(String), again(Bool), unswitched(String) }

    /// A first sign-in announces the agent as ready, an added account that
    /// it's ready for more, and signing in again that it's ready again;
    /// clicking one starts the agent.
    func finish(_ message: String, _ kind: Ready) {
        // An agent hidden from the panel, as removing its sign-in does, shows
        // again however it was signed in to.
        Settings.setHidden(provider.id, false)
        let start = ["agentbar", "launch", "--agent", provider.harness]
        if events {
            emit("done", message)
            switch kind {
            case .ready:
                AgentRuntime.notifier.post(title: "\(provider.app) is ready to code", body: "Click to start it.", action: start)
            case .more(let label):
                AgentRuntime.notifier.post(title: "\(provider.app) is ready for more", body: "New sessions use \(label).", action: start)
            case .again(let active):
                AgentRuntime.notifier.post(title: "\(provider.app) is ready again", body: "Signed in again.", action: active ? start : nil)
            case .unswitched(let label):
                AgentRuntime.notifier.post(title: "Added \(label)", body: "Sessions couldn't switch to it yet. Switch from the panel.", action: nil)
            }
        } else {
            output("")
            output(message)
        }
    }

    // MARK: - Running a CLI's login

    /// Your main browser is almost certainly signed in to the account you
    /// already have, and a login would quietly reuse it. CLIs that open their
    /// page through $BROWSER get a private window instead (Chrome or Firefox
    /// when installed). Best-effort: a CLI that calls `open` directly uses
    /// the default browser.
    func privateBrowser() -> URL? {
        let fm = FileManager.default
        var opener = "exec /usr/bin/open \"$1\""
        if fm.fileExists(atPath: "/Applications/Google Chrome.app") {
            opener = "exec /usr/bin/open -na 'Google Chrome' --args --incognito \"$1\""
        } else if fm.fileExists(atPath: "/Applications/Firefox.app") {
            opener = "exec /usr/bin/open -na Firefox --args --private-window \"$1\""
        }
        let dir = fm.temporaryDirectory.appendingPathComponent("agentbar-browser-\(UUID().uuidString.prefix(8))")
        let file = dir.appendingPathComponent("browser")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try writeAtomically(file, Data("#!/bin/sh\n\(opener)\n".utf8), mode: 0o700)
        } catch { return nil }
        browserShim = dir
        return file
    }

    /// Run a login, its output passed through line by line, its stdin ours
    /// (where the panel sends a pasted code). Returns its exit status.
    func runLogin(_ argv: [String], env extra: [String: String] = [:], unset: [String] = []) -> Int32 {
        guard let path = Shell.which(argv[0]) else { return 127 }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = Array(argv.dropFirst())
        var env = Shell.environment
        for key in unset { env.removeValue(forKey: key) }
        env.merge(extra) { _, new in new }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.standardInput
        child = process
        do { try process.run() } catch { return 127 }
        let handle = pipe.fileHandleForReading
        var buffer = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                if !line.isEmpty { output(line) }
            }
            // A prompt waiting on input ends without a newline ("Paste code
            // here if prompted >"), so it's passed on as it stands.
            if !buffer.isEmpty, String(decoding: buffer, as: UTF8.self).range(of: "paste code", options: .caseInsensitive) != nil {
                output(String(decoding: buffer, as: UTF8.self))
                buffer.removeAll()
            }
        }
        if !buffer.isEmpty { output(String(decoding: buffer, as: UTF8.self)) }
        process.waitUntilExit()
        child = nil
        return process.terminationStatus
    }

    /// Cancelling stops the CLI's login too, and leaves no half-made home.
    public func cancel() {
        child?.terminate()
        cleanup()
    }

    func cleanup() {
        if let browserShim { try? FileManager.default.removeItem(at: browserShim) }
        if let home = pendingHome, let p = AccountProvider(rawValue: provider.id), AccountState.isPending(p, home) {
            AccountState.discardHome(p, home)
        }
        pendingHome = nil
    }

    // MARK: - Keys

    /// Pay-as-you-go providers have no login to run: an API key is the
    /// sign-in. It's saved in OpenCode, which runs on it, and travels only
    /// through memory and stdin, never a command line.
    func keyLogin(_ opencodeProvider: String, key rawKey: String?) throws {
        let key = (rawKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw fail("\(provider.name) sign-in didn't finish.") }
        switch AccountAdd.keyVerdict(provider: provider.id, status: AccountAdd.keyCheck(provider.id, key)) {
        case .accepted: break
        case .refused: throw fail("\(provider.name) didn't accept that key.")
        case .unchecked: throw fail("Couldn't reach \(provider.name) to check the key. Try again.")
        }
        // OpenCode imports a credential as inactive when it already has one.
        let id = "agentbar-\(Int(Date().timeIntervalSince1970))"
        let payload: [JSONObject] = [["id": id, "integrationID": opencodeProvider, "label": provider.name, "active": true,
                                      "value": ["type": "key", "key": key]]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard AgentRuntime.run("opencode", ["auth", "import"], data, nil)?.status == 0,
              AgentRuntime.run("opencode", ["auth", "switch", opencodeProvider, id], nil, nil)?.status == 0 else {
            throw fail("OpenCode didn't save the \(provider.name) key.")
        }
    }

    static func readLine() -> String? {
        Swift.readLine(strippingNewline: true)
    }

    // MARK: - The flow

    public func run() throws {
        defer { cleanup() }
        guard Shell.which(provider.harness) != nil else { throw fail(AgentCatalog.missingMessage(provider.harness)) }

        if !provider.accounts {
            // Gemini's page ends on a code to paste back, and a key is all
            // there is to a key's sign-in; the panel shows a field for either.
            if events && provider.id == "agy" { emit("paste", "Once you've signed in, paste the code the page shows here.") }
            if let keyProvider = provider.keyProvider {
                let hint = "Paste your \(provider.name) API key"
                if events {
                    emit("key", hint); emit("status", hint)
                    try keyLogin(keyProvider, key: Self.readLine())
                } else {
                    let key = getpass("\(provider.name) API key: ").map { String(cString: $0) }
                    try keyLogin(keyProvider, key: key)
                }
            } else {
                say("Sign in to \(provider.name) in your browser.")
                if runLogin(provider.login) != 0 { throw fail("The \(provider.name) sign-in didn't finish.") }
            }
            AgentRuntime.refresh(provider.id, false)
            DefaultAgent.setIfUnset(provider.harness)
            finish("Signed in to \(provider.name).", .ready)
            return
        }

        let p = AccountProvider(rawValue: provider.id)!
        let unset = AccountProvider.allCases.map(\.homeEnv)

        // Signing an account that's already here in again: the primary
        // through the normal browser, an added one through a private window.
        // Its home is never recreated or removed.
        if let reauth {
            guard let found = AccountState.homes(p).first(where: { $0.id == reauth || (reauth == ":primary" && $0.primary) }) else {
                throw fail("No \(provider.name) account named \(reauth).")
            }
            // A Claude login can move while the browser is open, so it signs
            // in to a scratch home and is installed wherever the account's
            // login is by then.
            var target = found.home
            if p == .claude {
                do { pendingHome = try AccountState.begin(p, owner: getpid()) } catch { throw fail("Couldn't make a home for the sign-in.") }
                target = pendingHome!
            }
            var env: [String: String] = [:]
            if !AccountState.same(target, AccountState.primaryHome(p)) { env[p.homeEnv] = AccountState.envPath(target) }
            if found.primary {
                say("Sign in to \(provider.name) again in your browser.")
            } else {
                say("Sign in again in the private window that opens.")
                if let shim = privateBrowser() { env["BROWSER"] = shim.path }
            }
            if runLogin(provider.login, env: env, unset: unset) != 0 { throw fail("The \(provider.name) sign-in didn't finish.") }
            if p == .claude {
                do {
                    try AccountState.relogin(p, found.id, pending: target)
                    pendingHome = nil
                } catch { throw fail("\(error)") }
            }
            AgentRuntime.refresh(provider.id, false)
            finish("Signed in to \(provider.name) again.", .again(found.active))
            return
        }

        // The first subscription signs in where the CLI always looks, through
        // your normal browser: nothing is signed in there yet that it could
        // be mistaken for.
        if !AccountAdd.primarySignedIn(p) {
            say("Sign in to \(provider.name) in your browser.")
            guard runLogin(provider.login, unset: unset) == 0, AccountAdd.primarySignedIn(p) else {
                throw fail("The \(provider.name) sign-in didn't finish.")
            }
            DefaultAgent.setIfUnset(provider.harness)
            AgentRuntime.refresh(provider.id, false)
            finish("Signed in to \(provider.name).", .ready)
            return
        }

        // Retry the final registration of a completed, interrupted sign-in
        // before asking for another browser login.
        let recovered = AccountState.recover(p)
        if !recovered.isEmpty {
            announceAdded(p, recovered)
            return
        }

        if events {
            say("Sign in as the account you're adding in the private window that opens.")
        } else {
            output("""

            Sign in as the account you're adding in the private window that opens.
            If a private window was already open, close it first, or the site may reuse whoever it has signed in.

            Don't log out of the \(provider.name) CLI to do this: logging out revokes the saved sign-in.

            """)
        }
        let home: URL
        do { home = try AccountState.begin(p, label: label, owner: getpid()) } catch { throw fail("Couldn't make a home for the sign-in.") }
        pendingHome = home
        var env = [p.homeEnv: AccountState.envPath(home)]
        if let shim = privateBrowser() { env["BROWSER"] = shim.path }
        _ = runLogin(provider.login, env: env, unset: unset)
        do {
            let account = try AccountState.register(p, label: label, pending: home)
            pendingHome = nil
            announceAdded(p, [account])
        } catch {
            // register removes a login that didn't finish or duplicates one;
            // a storage failure keeps the home and its receipt for the next
            // refresh to recover.
            pendingHome = nil
            throw fail("\(error)")
        }
    }

    /// Accounts just added, fresh or recovered, are the ones you want tokens
    /// from next, so sessions switch to the newest.
    func announceAdded(_ p: AccountProvider, _ added: [AccountEntry]) {
        let names = added.map { $0.email.isEmpty ? $0.displayLabel : "\($0.displayLabel) (\($0.email))" }.joined(separator: ", ")
        let newest = added.last!
        AgentRuntime.refresh(p.rawValue, false)
        if let used = try? AccountState.use(p, newest.id) {
            finish("Added \(names).", .more(newest.displayLabel))
            if !events {
                output(used.followed.seated ? "\(p.name) sessions now use \(newest.displayLabel), running ones included."
                                            : "New \(p.name) sessions now use \(newest.displayLabel).")
            }
        } else {
            finish("Added \(names), but sessions couldn't switch to it.", .unswitched(newest.displayLabel))
        }
    }
}
