import Foundation
import AgentBarCore

/// The CLI's own wiring of the library's hooks: background usage refreshes
/// and API key checks both run this executable again.
enum CLIHooks {
    static var selfPath: String {
        if let path = Bundle.main.executablePath { return path }
        return Shell.which(CommandLine.arguments[0]) ?? CommandLine.arguments[0]
    }

    static func install() {
        AgentRuntime.refresh = { provider, limitsOnly in
            spawnDetached([selfPath, "collect", limitsOnly ? "--limits-only" : "--force", provider])
        }
        AccountAdd.keyCheck = { provider, key in checkKey(provider, key) }
    }

    static func spawnDetached(_ argv: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// The provider's collector, run in a sandbox home that holds nothing
    /// but this key (in its environment), says what the provider made of it.
    /// nil when the check couldn't run (no collector, no answer).
    static func checkKey(_ provider: String, _ key: String) -> String? {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("agentbar-keycheck-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: sandbox) }
        guard (try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)) != nil else { return nil }
        chmod(sandbox.path, 0o700)
        var env = Shell.environment
        for (name, sub) in [("HOME", ""), ("AGENTBAR_STATE_DIR", "state"), ("AGENTBAR_CACHE_DIR", "cache"), ("AGENTBAR_CONFIG_DIR", "config"),
                            ("XDG_CONFIG_HOME", ".config"), ("XDG_DATA_HOME", ".local/share"), ("XDG_STATE_HOME", ".local/state"),
                            ("XDG_CACHE_HOME", ".cache")] {
            env[name] = sub.isEmpty ? sandbox.path : sandbox.appendingPathComponent(sub).path
        }
        env["\(provider.uppercased())_API_KEY"] = key
        guard let result = Shell.run(selfPath, ["collect", "--print", "--force", provider], timeout: 60, env: env),
              result.status == 0, !result.timedOut else { return nil }
        for line in result.out.split(separator: "\n") {
            if let record = parseJSON(Data(line.utf8)) as? JSONObject { return str(record["usageStatusText"]) }
        }
        return nil
    }
}

enum AgentCommands {
    static let accountProviders = ["claude", "codex", "grok"]

    static func fail(_ error: Error) -> Int32 {
        if let error = error as? AccountError {
            stderr(error.message)
            return error.status
        }
        stderr("\(error)")
        return 1
    }

    /// The provider can be left out when it's your default agent:
    /// `agentbar account use work`.
    static func withDefaultProvider(_ args: [String]) -> [String] {
        if let first = args.first, accountProviders.contains(first) { return args }
        if let def = DefaultAgent.current, accountProviders.contains(def) { return [def] + args }
        return args
    }

    // MARK: - account

    static func account(_ argv: [String]) -> Int32 {
        guard let sub = argv.first else { stderr(usage); return 2 }
        let args = Array(argv.dropFirst())
        do {
            switch sub {
            case "list": return try list(args)
            case "add": return add(args)
            case "use":
                let a = withDefaultProvider(args)
                guard let p = a.first.flatMap(AccountProvider.init(rawValue:)) else {
                    stderr("Usage: agentbar account use [claude|codex|grok] [account|next]"); return 1
                }
                let result = try AccountState.use(p, a.count > 1 ? a[1] : "next")
                AgentRuntime.refresh(p.rawValue, true)
                let active = result.active.displayLabel + (result.active.plan.isEmpty ? "" : " (\(result.active.plan))")
                if result.previous.id == result.active.id && !result.followed.moved {
                    stdout("New \(p.name) sessions already use \(active).")
                } else if result.followed.seated {
                    // The login moved into the home every session runs in, so
                    // running sessions pick it up on their next message.
                    stdout("\(p.name) sessions now use \(active), running ones included.")
                } else {
                    stdout("New \(p.name) sessions now use \(active). Running sessions stay on \(result.followed.running ?? result.previous.displayLabel).")
                    if !result.followed.holders.isEmpty {
                        stdout("Sessions started as \(result.active.displayLabel) still hold its login (pid \(result.followed.holders.map(String.init).joined(separator: " "))). Once they quit, running sessions move to it too.")
                    }
                }
                return 0
            case "rename":
                let a = withDefaultProvider(args)
                guard a.count >= 3, let p = AccountProvider(rawValue: a[0]) else {
                    stderr("Usage: agentbar account rename [claude|codex|grok] <account> <name>"); return 1
                }
                let account = try AccountState.rename(p, a[1], a[2...].joined(separator: " "))
                AgentRuntime.refresh(p.rawValue, true)
                stdout("Renamed to \(account.displayLabel). Switch to it with: agentbar account use \(p.rawValue) \(account.id)")
                return 0
            case "remove": return remove(args)
            case "threshold":
                let a = withDefaultProvider(args)
                guard let p = a.first.flatMap(AccountProvider.init(rawValue:)) else {
                    stderr("Usage: agentbar account threshold [claude|codex|grok] [percent]"); return 1
                }
                if a.count > 1 { try AccountState.setThreshold(p, a[1]) }
                stdout("\(p.name) notifies at \(AccountState.load(p).threshold)% and switches when you say so.")
                return 0
            case "home":
                guard let p = args.first.flatMap(AccountProvider.init(rawValue:)) else {
                    stderr("Usage: agentbar account home <claude|codex|grok>"); return 1
                }
                if let home = AccountState.launchHome(p) { stdout(home) }
                return 0
            case "state": return try state(args)
            default:
                stderr(usage); return 2
            }
        } catch {
            return fail(error)
        }
    }

    static func providers(_ args: [String]) throws -> [AccountProvider] {
        guard let first = args.first else { return AccountProvider.allCases }
        guard let p = AccountProvider(rawValue: first) else { throw AccountError("Name a provider: claude, codex, or grok") }
        return [p]
    }

    static func printJSON(_ value: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("null".utf8)
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    /// Machine-readable registry operations.
    static func state(_ argv: [String]) throws -> Int32 {
        guard let sub = argv.first else { stderr("Usage: agentbar account state <registry|list|homes|refresh|recover|alert> [provider]"); return 1 }
        let args = Array(argv.dropFirst())
        switch sub {
        case "registry":
            guard let p = args.first.flatMap(AccountProvider.init(rawValue:)) else { throw AccountError("Name a provider: claude, codex, or grok") }
            printJSON(AccountState.summary(p, AccountState.load(p)))
        case "list":
            printJSON(try providers(args).map { AccountState.summary($0, AccountState.load($0)) })
        case "homes":
            guard let p = args.first.flatMap(AccountProvider.init(rawValue:)) else { throw AccountError("Name a provider: claude, codex, or grok") }
            for h in AccountState.homes(p) { stdout([h.id, h.home.path, h.active ? "1" : "0", h.primary ? "1" : "0"].joined(separator: "\t")) }
        case "refresh":
            for p in try providers(args) where FileManager.default.fileExists(atPath: AccountState.registryPath(p).path)
                || Paths.isDir(AccountState.accountsRoot.appendingPathComponent(p.rawValue)) {
                try AccountState.refresh(p)
            }
        case "recover":
            guard let p = args.first.flatMap(AccountProvider.init(rawValue:)) else { throw AccountError("Name a provider: claude, codex, or grok") }
            printJSON(AccountState.recover(p).map(\.json))
        case "alert":
            for p in try providers(args) where FileManager.default.fileExists(atPath: AccountState.registryPath(p).path) {
                try AccountAlert.alert(p)
            }
        default:
            throw AccountError("Unknown command: \(sub)")
        }
        return 0
    }

    /// Each account joined with the limits its provider's usage record last
    /// saw. With a single account the collectors keep its limits at the
    /// record's top level.
    static func list(_ args: [String]) throws -> Int32 {
        var json = false
        var chosen: [String] = []
        for arg in args {
            if arg == "--json" { json = true } else if accountProviders.contains(arg) { chosen.append(arg) } else {
                stderr("Usage: agentbar account list [claude|codex|grok] [--json]"); return 1
            }
        }
        let list = try providers(chosen).map { p -> JSONObject in
            var summary = AccountState.summary(p, AccountState.load(p))
            let record = readJSON(Paths.appSupport.appendingPathComponent("usage/\(p.rawValue).json"))
            let recordAccounts = arr(record["accounts"]).compactMap { $0 as? JSONObject }
            summary["accounts"] = arr(summary["accounts"]).compactMap { $0 as? JSONObject }.map { account -> JSONObject in
                var a = account
                if !recordAccounts.isEmpty {
                    a["limits"] = recordAccounts.first(where: { str($0["id"]) == str(account["id"]) })?["limits"] ?? []
                } else {
                    a["limits"] = (account["primary"] as? Bool ?? false) ? (record["limits"] ?? []) : []
                }
                return a
            }
            return summary
        }
        if json { printJSON(list); return 0 }
        for summary in list {
            let accounts = arr(summary["accounts"]).compactMap { $0 as? JSONObject }
            // A provider nobody has signed in to has nothing to list.
            guard accounts.contains(where: { $0["signedIn"] as? Bool ?? false }) else { continue }
            stdout("\(str(summary["name"])) — notifies at \(number(summary["threshold"]))%")
            for a in accounts {
                let limits = arr(a["limits"]).compactMap { $0 as? JSONObject }.compactMap { l -> String? in
                    guard let p = jsonNumber(l["percent"]) else { return nil }
                    return "\(str(l["label"])): \(Int((p * 100).rounded()))%"
                }.joined(separator: ", ")
                let mark = (a["active"] as? Bool ?? false) ? "*" : " "
                stdout("  \(mark) " + [str(a["id"]), str(a["label"]), str(a["plan"]), str(a["email"]), limits].joined(separator: "\t"))
            }
            stdout("")
        }
        return 0
    }

    static func add(_ argv: [String]) -> Int32 {
        var check = false, events = false
        var reauth: String?
        var args = argv
        while let first = args.first, first.hasPrefix("--") {
            args.removeFirst()
            switch first {
            case "--check": check = true
            case "--events": events = true
            case "--reauth":
                guard let value = args.first, !value.hasPrefix("--") else { stderr(usage); return 1 }
                reauth = value; args.removeFirst()
            default: stderr(usage); return 1
            }
        }
        if check {
            for line in AccountAdd.checkLines() { stdout(line) }
            return 0
        }
        if args.first.flatMap(AccountAdd.provider) == nil, let def = DefaultAgent.current, accountProviders.contains(def) {
            args.insert(def, at: 0)
        }
        guard let first = args.first, let provider = AccountAdd.provider(first) else {
            stderr("Usage: agentbar account add [--check] [--events] [--reauth <account>] [agy|claude|codex|copilot|cursor|grok|kimi|minimax|muse|opencode|openrouter|synthetic|zai] [label]")
            return 1
        }
        let run = AccountAddRun(provider: provider, label: args.dropFirst().joined(separator: " "), events: events, reauth: reauth)
        // Cancel (SIGTERM from the panel, ^C at a prompt) stops the CLI's
        // login too, and leaves no half-made home behind.
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            // A handler, not SIG_IGN: an ignored signal stays ignored across exec,
            // so the login child would shrug off the SIGTERM cancel sends it.
            signal(sig) { _ in }
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { run.cancel(); exit(130) }
            source.resume()
            sources.append(source)
        }
        do {
            try run.run()
            return 0
        } catch let error as AccountError {
            // Already said, as an event or on stderr.
            return error.status
        } catch {
            return fail(error)
        }
    }

    static func remove(_ argv: [String]) -> Int32 {
        var confirm = true, explicit = false
        var args = argv
        while let first = args.first, first == "--yes" || first == "--agent" {
            if first == "--yes" { confirm = false } else { explicit = true }
            args.removeFirst()
        }
        let agents: Set<String> = AccountRemove.providers.union(["gemini", "cursor-agent", "kimi", "grokbot", "devin", "ollama"])
        // The provider can be left out when it's your default agent; an
        // account of the default agent named like another agent is still
        // that account.
        if !explicit, let def = DefaultAgent.current, accountProviders.contains(def) {
            let first = args.first ?? ""
            let namesAccount = args.count == 1 && !accountProviders.contains(first) && AccountState.load(AccountProvider(rawValue: def)!).find(first) != nil
            if !agents.contains(first) || namesAccount { args.insert(def, at: 0) }
        }
        guard let first = args.first, agents.contains(first),
              !(accountProviders.contains(first) && args.count < 2) else {
            stderr("Usage: agentbar account remove [--yes] [--agent] <agy|claude|codex|copilot|cursor|grok|minimax|muse|opencode|openrouter|synthetic|zai> [account]")
            return 1
        }
        let interactive = isatty(0) != 0
        if confirm && interactive {
            FileHandle.standardError.write(Data("Forget \(args.count > 1 ? args[1] : first)? You'd have to sign in again to add it back. [y/N] ".utf8))
            guard let answer = readLine(), answer.lowercased().hasPrefix("y") else { return 130 }
        }
        do {
            stdout(try AccountRemove.run(first, account: args.count > 1 ? args[1] : nil, interactive: interactive, selfPath: CLIHooks.selfPath))
            return 0
        } catch {
            return fail(error)
        }
    }

    // MARK: - default

    static func defaultAgent(_ argv: [String]) -> Int32 {
        var args = argv
        guard let sub = args.first else { stderr(usage); return 2 }
        args.removeFirst()
        do {
            switch sub {
            case "set":
                guard args.count == 1 else { stderr("Usage: agentbar default set <line>"); return 1 }
                try DefaultAgent.select(args[0])
            case "agent":
                if args.isEmpty {
                    // Silent when unset rather than defaulting.
                    if let agent = DefaultAgent.current { stdout(agent) }
                } else if args[0] == "--select" {
                    guard args.count == 2 else { stderr("Usage: agentbar default agent --select <line>"); return 1 }
                    try DefaultAgent.select(args[1])
                } else {
                    guard args.count == 1 else { stderr("Usage: agentbar default agent [<agent> | --select <line>]"); return 1 }
                    let harness = try DefaultAgent.select(args[0])
                    stdout("\(AgentCatalog.harnessNames[harness] ?? harness) is the default agent.")
                }
            default:
                stderr(usage); return 2
            }
            return 0
        } catch {
            return fail(error)
        }
    }

    // MARK: - launch / make / instructions

    struct LaunchArgs {
        var request = LaunchRequest()
        var desktop: String?
        var pick = false
        var printOnly = false
        var rest: [String] = []
    }

    static func parseLaunch(_ argv: [String]) throws -> LaunchArgs {
        var out = LaunchArgs()
        var i = 0
        func value() throws -> String {
            guard i + 1 < argv.count else { throw AccountError("\(argv[i]) needs a value") }
            i += 1
            return argv[i]
        }
        while i < argv.count {
            let arg = argv[i]
            switch arg {
            case "--agent": out.request.agent = try value()
            case "--provider": out.request.provider = try value()
            case "--account": out.request.account = try value()
            case "--prompt": out.request.prompt = try value()
            case "--cwd": out.request.cwd = Paths.expand(try value())
            case "--desktop": out.desktop = try value()
            case "--pick": out.pick = true
            case "--print": out.printOnly = true
            default:
                if arg.hasPrefix("--") { throw AccountError("Unknown option \(arg)") }
                out.rest.append(arg)
            }
            i += 1
        }
        return out
    }

    static func describe(_ plan: LaunchPlan) {
        printJSON(["harness": plan.harness, "argv": plan.argv, "cwd": plan.cwd.path, "title": plan.title ?? ""] as JSONObject)
    }

    static func launch(_ argv: [String]) -> Int32 {
        do {
            var parsed = try parseLaunch(argv)
            if let desktop = parsed.desktop {
                try Launch.openDesktop(desktop)
                return 0
            }
            if parsed.request.agent == nil, let first = parsed.rest.first { parsed.request.agent = first; parsed.rest.removeFirst() }
            guard parsed.rest.isEmpty else { throw AccountError("To pass a prompt: agentbar launch --prompt \"\(parsed.rest.joined(separator: " "))\"") }
            if parsed.request.agent == nil && parsed.request.provider == nil && DefaultAgent.current == nil {
                // Nothing to launch until a default is picked. A prompt waits
                // on the clipboard to paste into whichever agent is chosen.
                if parsed.pick, let prompt = parsed.request.prompt {
                    _ = Shell.run("/usr/bin/pbcopy", [], input: Data(prompt.utf8))
                    AgentRuntime.notifier.post(title: "Choose an agent for this prompt", body: "The prompt is on the clipboard to paste in.", action: nil)
                }
                throw AccountError("Choose a default agent with: agentbar default agent <name>")
            }
            if parsed.printOnly {
                describe(try Launch.plan(parsed.request))
            } else {
                try Launch.run(parsed.request)
            }
            return 0
        } catch {
            return fail(error)
        }
    }

    static func make(_ argv: [String]) -> Int32 {
        do {
            let parsed = try parseLaunch(argv)
            guard parsed.rest.count == 1, let kind = Make.Kind(argument: parsed.rest[0]) else {
                stderr("Usage: agentbar make [--agent <agent> | --provider <id>] [--account <id>] <app|plugin|web|game>")
                return 1
            }
            if let account = parsed.request.account {
                let line = parsed.request.agent.map { AgentCatalog.provider(forHarness: AgentCatalog.normalizeHarness($0) ?? $0) } ?? DefaultAgent.current ?? ""
                guard let p = AccountProvider(rawValue: line) else { throw AccountError("\(line) has no accounts to choose from.") }
                _ = try AccountState.use(p, account)
                AgentRuntime.refresh(p.rawValue, true)
            }
            let plan = try Make.run(kind, agent: parsed.request.agent, provider: parsed.request.provider, open: !parsed.printOnly)
            if parsed.printOnly { describe(plan) }
            return 0
        } catch {
            return fail(error)
        }
    }

    static func instructions(_ argv: [String]) -> Int32 {
        var args = argv
        var edit = false
        if args.first == "--edit" { edit = true; args.removeFirst() }
        do {
            if edit {
                // Opening the rules never moves another harness's files:
                // linking is its own step (`agentbar instructions [harness…]`).
                try AgentInstructions.ensure()
                _ = Shell.run("/usr/bin/open", ["-t", AgentInstructions.canonical.path], timeout: 15)
                return 0
            }
            for line in try AgentInstructions.link(args) { stderr(line) }
            return 0
        } catch {
            return fail(error)
        }
    }
}
