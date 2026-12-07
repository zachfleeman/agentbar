import Foundation

// Starting an agent in a terminal of its own, and
// opening a subscription's desktop app (the panel's monitor button).

public struct LaunchRequest {
    /// A harness (`claude`, `cursor-agent`), a panel line's provider id
    /// (`cursor`, `openrouter`), or nil for the default agent.
    public var agent: String?
    /// A pay-as-you-go provider to open OpenCode on.
    public var provider: String?
    /// An account to switch to first (claude, codex, grok).
    public var account: String?
    public var prompt: String?
    public var cwd: URL?
    public init(agent: String? = nil, provider: String? = nil, account: String? = nil, prompt: String? = nil, cwd: URL? = nil) {
        self.agent = agent; self.provider = provider; self.account = account; self.prompt = prompt; self.cwd = cwd
    }
}

public struct LaunchPlan: Equatable {
    public var harness: String
    /// The whole command, environment changes first (`/usr/bin/env …`), so
    /// it carries them into a terminal `open` starts without our env.
    public var argv: [String]
    public var cwd: URL
    public var title: String?
}

public enum Launch {
    /// Agents launched from the panel run unattended, so each one starts with
    /// its own spelling of "don't stop to ask".
    public static func command(_ harness: String, prompt: String?) throws -> [String] {
        let prompt = prompt.flatMap { $0.isEmpty ? nil : $0 }
        switch harness {
        case "opencode":
            return ["opencode", "--auto"] + (prompt.map { ["--prompt", $0] } ?? [])
        case "agy":
            return ["agy", "--dangerously-skip-permissions"] + (prompt.map { ["--prompt-interactive", $0] } ?? [])
        case "copilot":
            return ["copilot", "--allow-all"] + (prompt.map { ["--interactive", $0] } ?? [])
        case "claude":
            return ["claude", "--permission-mode", "auto"] + (prompt.map { ["--", $0] } ?? [])
        case "grok":
            return ["grok", "--permission-mode", "bypassPermissions"] + (prompt.map { ["--", $0] } ?? [])
        case "codex":
            return ["codex", "--approve-for-me"] + (prompt.map { ["--", $0] } ?? [])
        case "cursor-agent":
            // --yolo covers commands only; the workspace trust dialog has its
            // own flag. A one-word prompt naming a subcommand would still run
            // it after a bare --, so the agent subcommand is named outright.
            return ["cursor-agent", "--yolo", "--trust"] + (prompt.map { ["agent", "--", $0] } ?? [])
        case "muse":
            // --approval-mode never skips the tool prompts but keeps Muse's own sandbox.
            return ["muse", "--approval-mode", "never"] + (prompt.map { ["--", $0] } ?? [])
        case "kimi":
            // --prompt is non-interactive print mode only; it cannot combine with --yolo.
            return prompt.map { ["kimi", "--prompt", $0] } ?? ["kimi", "--yolo"]
        case "devin":
            // A bare positional is a path that opens Devin Desktop, so the
            // prompt always follows --.
            return ["devin", "--permission-mode", "dangerous", "--respect-workspace-trust", "false"] + (prompt.map { ["--", $0] } ?? [])
        default:
            throw AccountError("Unsupported agent: \(harness)")
        }
    }

    /// The model a pay-as-you-go provider opens on: the one OpenCode last
    /// used there, so a switch made in a session sticks; else the one the
    /// provider's usage record spent most tokens on; else the first OpenCode
    /// lists. The record names a model by its short name
    /// ("deepseek-v4.1-flash"), so OpenCode's list supplies the id it knows
    /// it by ("accounts/fireworks/models/deepseek-v4p1-flash").
    public static func pickModel(listed: [String], last: String?, used: [String]) -> String? {
        let listed = listed.filter { !$0.isEmpty }
        if let last, listed.contains(last) { return last }
        var byShort: [String: String] = [:]
        for model in listed {
            var short = String(model.split(separator: "/").last ?? Substring(model))
            while let range = short.range(of: #"[0-9]p[0-9]"#, options: .regularExpression) {
                let digits = short[range]
                short.replaceSubrange(range, with: "\(digits.first!).\(digits.last!)")
            }
            if byShort[short] == nil { byShort[short] = model }
        }
        for name in used { if let model = byShort[name] { return model } }
        return listed.first
    }

    /// Models by tokens spent, most first, from a usage record's modelUsage.
    static func usedModels(_ record: JSONObject) -> [String] {
        obj(record["modelUsage"]).map { key, value -> (String, Double) in
            (key, obj(value).values.compactMap { v -> Double? in v is Bool ? nil : jsonNumber(v) }.reduce(0, +))
        }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.map(\.0)
    }

    static func providerModel(_ provider: String) -> String? {
        let providerId = AgentCatalog.keyProviders[provider] ?? provider
        let listed = (Shell.run("opencode", ["models"], timeout: 20)?.out ?? "")
            .split(separator: "\n").map(String.init).filter { $0.hasPrefix(providerId + "/") }.map { String($0.dropFirst(providerId.count + 1)) }
        let state = Paths.xdgStateHome.appendingPathComponent("opencode/model.json")
        let last = arr(readJSON(state)["recent"]).compactMap { $0 as? JSONObject }
            .first(where: { str($0["providerID"]) == providerId }).map { str($0["modelID"]) }
        let record = readJSON(Paths.appSupport.appendingPathComponent("usage/\(provider).json"))
        return pickModel(listed: listed, last: last, used: usedModels(record)).map { "\(providerId)/\($0)" }
    }

    /// Switch to the request's account when it names one, then open the
    /// agent in a new terminal window.
    @discardableResult
    public static func run(_ request: LaunchRequest) throws -> LaunchPlan {
        if let account = request.account, !account.isEmpty {
            let line = request.agent.map { AgentCatalog.provider(forHarness: AgentCatalog.normalizeHarness($0) ?? $0) } ?? DefaultAgent.current ?? ""
            guard let provider = AccountProvider(rawValue: line) else { throw AccountError("\(line.isEmpty ? "The default agent" : line) has no accounts to choose from.") }
            _ = try AccountState.use(provider, account)
            AgentRuntime.refresh(provider.rawValue, true)
        }
        let plan = try plan(request)
        try open(plan)
        return plan
    }

    /// Resolve what to run, as the active account (no switching here).
    public static func plan(_ request: LaunchRequest) throws -> LaunchPlan {
        var provider = request.provider
        var harness: String
        if let agent = request.agent, AgentCatalog.keyProviders[agent] != nil {
            provider = agent
        }
        if provider != nil {
            harness = "opencode"
        } else if let agent = request.agent {
            guard let h = AgentCatalog.harnesses[agent] ?? AgentCatalog.normalizeHarness(agent) else {
                throw AccountError("\(agent) has no coding agent to launch.")
            }
            harness = h
        } else {
            guard let h = DefaultAgent.current else { throw AccountError("Choose a default agent with: agentbar default agent <name>") }
            harness = h
        }
        guard DefaultAgent.installed(harness) else { throw AccountError(AgentCatalog.missingMessage(harness)) }

        var argv = try command(harness, prompt: request.prompt)
        var env: [String] = []
        if let provider, let model = providerModel(provider) {
            // Passed at launch rather than written to OpenCode's config, so
            // it never opens on another provider.
            let content = try JSONSerialization.data(withJSONObject: ["model": model], options: [.withoutEscapingSlashes])
            env.append("OPENCODE_CONFIG_CONTENT=" + String(decoding: content, as: UTF8.self))
        }
        if let accountProvider = AccountProvider(rawValue: harness) {
            // A new session uses the current selection, never an inherited
            // home.
            env = ["-u", accountProvider.homeEnv] + env
            if let home = AccountState.launchHome(accountProvider) { env.append("\(accountProvider.homeEnv)=\(home)") }
        }
        if !env.isEmpty { argv = ["/usr/bin/env"] + env + argv }

        let fm = FileManager.default
        var cwd = request.cwd ?? Paths.home
        // Agents refuse to remember trust for $HOME, so launches start in the
        // work directory instead of re-asking every session.
        if request.cwd == nil, fm.fileExists(atPath: Paths.home.appendingPathComponent("Work").path) {
            cwd = Paths.home.appendingPathComponent("Work")
        }
        return LaunchPlan(harness: harness, argv: argv, cwd: cwd, title: harness == "agy" ? "◆ Antigravity" : nil)
    }

    // MARK: - Terminal

    public enum TerminalApp: Equatable {
        case ghostty, iterm, terminal, other(String)
    }

    /// Settings' `terminal`, else Ghostty, else iTerm, else Terminal.
    public static func terminal(setting: String = Settings.load().terminal) -> TerminalApp {
        switch setting.lowercased().trimmingCharacters(in: .whitespaces) {
        case "ghostty", "ghostty.app": return .ghostty
        case "iterm", "iterm2", "iterm.app": return .iterm
        case "terminal", "terminal.app", "apple terminal": return .terminal
        case "": break
        default: return .other(setting)
        }
        let apps = ["/Applications", Paths.home.appendingPathComponent("Applications").path]
        if apps.contains(where: { FileManager.default.fileExists(atPath: "\($0)/Ghostty.app") }) { return .ghostty }
        if apps.contains(where: { FileManager.default.fileExists(atPath: "\($0)/iTerm.app") }) { return .iterm }
        return .terminal
    }

    static func shellQuote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The script a terminal runs: a login shell's PATH and then the agent,
    /// removing itself first.
    public static func script(_ plan: LaunchPlan) -> String {
        var lines = ["#!/bin/zsh -l", "rm -f -- \"$0\""]
        lines.append("export PATH=\(shellQuote(Shell.searchPath.joined(separator: ":"))):\"$PATH\"")
        lines.append("cd -- \(shellQuote(plan.cwd.path)) || exit 1")
        if let title = plan.title { lines.append("printf '\\e]2;%s\\a' \(shellQuote(title))") }
        lines.append("exec " + plan.argv.map(shellQuote).joined(separator: " "))
        return lines.joined(separator: "\n") + "\n"
    }

    /// Open a new terminal window running the plan.
    public static func open(_ plan: LaunchPlan, terminal: TerminalApp = terminal()) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-launch", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        let file = dir.appendingPathComponent("\(plan.harness)-\(UUID().uuidString.prefix(8)).command")
        try writeAtomically(file, Data(script(plan).utf8), mode: 0o700)
        let result: Shell.Result?
        switch terminal {
        case .ghostty:
            result = Shell.run("/usr/bin/open", ["-na", "Ghostty", "--args", "-e", file.path], timeout: 15)
        case .iterm:
            result = Shell.run("/usr/bin/osascript", [
                "-e", "on run argv", "-e", "tell application \"iTerm\"", "-e", "create window with default profile command (item 1 of argv)",
                "-e", "activate", "-e", "end tell", "-e", "end run", file.path,
            ], timeout: 15)
        case .terminal:
            result = Shell.run("/usr/bin/open", ["-a", "Terminal", file.path], timeout: 15)
        case .other(let app):
            result = Shell.run("/usr/bin/open", ["-na", app, "--args", "-e", file.path], timeout: 15)
        }
        guard let result, result.status == 0 else {
            try? FileManager.default.removeItem(at: file)
            throw AccountError("Couldn't open a terminal for \(plan.harness).")
        }
    }

    /// A command of our own (a logout, an install) in a new terminal window.
    public static func openCommand(_ argv: [String], cwd: URL = Paths.home) throws {
        try open(LaunchPlan(harness: argv.first ?? "command", argv: argv, cwd: cwd, title: nil))
    }

    // MARK: - Desktop app

    /// Open (or focus: `open` brings a running app forward) a subscription's
    /// desktop app. The app keeps its own sign-in.
    public static func openDesktop(_ provider: String) throws {
        let key = AgentCatalog.harnesses.first(where: { $0.value == provider && $0.key != provider })?.key ?? provider
        guard let app = AgentCatalog.desktopApps[key] else { throw AccountError("\(AgentCatalog.names[key] ?? key) has no desktop app.") }
        for id in app.bundleIds where Shell.run("/usr/bin/open", ["-b", id], timeout: 15)?.status == 0 { return }
        for name in app.names where Shell.run("/usr/bin/open", ["-a", name], timeout: 15)?.status == 0 { return }
        throw AccountError("\(app.names.first ?? key) isn't installed.")
    }
}
