import Foundation

// "Make something cool": the panel's starter
// tiles and each line's make icons hand a task to an agent. On a Mac the four
// are a native app, a menu bar plugin for AgentBar, a web app, and a game, each
// started in a fresh folder under ~/Developer/agentbar-make/<kind>-<date>.

public enum Make {
    public enum Kind: String, CaseIterable, Sendable {
        case app, plugin, web, game

        /// `theme` is accepted as an alias for the web app.
        public init?(argument: String) {
            switch argument.lowercased() {
            case "app", "mac", "macos": self = .app
            case "plugin", "menubar", "menu-bar": self = .plugin
            case "web", "webapp", "web-app", "theme": self = .web
            case "game": self = .game
            default: return nil
            }
        }

        public var prompt: String {
            switch self {
            case .app:
                "Make me a new native macOS app in this folder. Ask me what it should do, then build it in Swift and SwiftUI as a Swift package or Xcode project, follow the macOS Human Interface Guidelines, and build and launch it so I can try it."
            case .plugin:
                "Make me a new menu bar plugin for AgentBar, the macOS menu bar app that shows my coding agents' usage. Ask me what it should show or do, then build it in this folder as a small Swift menu bar extra that reads AgentBar's usage records (one JSON file per agent in ~/Library/Application Support/AgentBar/usage/), and build and launch it so it shows up in my menu bar."
            case .web:
                "Make me a new web app in this folder. Ask me what it should do, then build it, start it on a local port, and open it in my browser."
            case .game:
                "Make me a new game I can play on my Mac. Ask me what kind of game I'd like, then build it in this folder, as a browser game in HTML, CSS and JavaScript or a native SwiftUI/SpriteKit game, and launch it so I can play."
            }
        }
    }

    public static var root: URL { Paths.home.appendingPathComponent("Developer/agentbar-make", isDirectory: true) }

    /// A new folder for the task, `<kind>-<yyyy-MM-dd>`, numbered when that
    /// day already has one. With `create` false it only names it (a --print dry run).
    public static func folder(_ kind: Kind, date: Date = Date(), create: Bool = true) throws -> URL {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        let base = "\(kind.rawValue)-\(format.string(from: date))"
        let fm = FileManager.default
        if create { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        var name = base, n = 2
        while fm.fileExists(atPath: root.appendingPathComponent(name).path) { name = "\(base)-\(n)"; n += 1 }
        let dir = root.appendingPathComponent(name, isDirectory: true)
        if create { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        return dir
    }

    /// Start the agent (the default, or the one named) on the task in a new
    /// folder. Returns the plan it ran.
    @discardableResult
    public static func run(_ kind: Kind, agent: String? = nil, provider: String? = nil, open: Bool = true) throws -> LaunchPlan {
        if agent == nil && provider == nil && DefaultAgent.current == nil {
            throw AccountError("Choose a default agent with: agentbar default agent <name>")
        }
        // Resolve before making a folder, so a missing agent leaves none behind.
        _ = try Launch.plan(LaunchRequest(agent: agent, provider: provider, prompt: kind.prompt, cwd: Paths.home))
        let dir = try folder(kind, create: open)
        let plan = try Launch.plan(LaunchRequest(agent: agent, provider: provider, prompt: kind.prompt, cwd: dir))
        if open { try Launch.open(plan) }
        return plan
    }
}

// One set of personal agent rules, kept
// in ~/.agents/AGENTS.md and linked into the place each harness reads its
// global instructions from. Only run when asked (`agentbar instructions`): it
// moves files in the agents' own homes.
public enum AgentInstructions {
    public static var canonical: URL { Paths.home.appendingPathComponent(".agents/AGENTS.md") }
    static let header = "<!-- Your instructions for every coding agent. AgentBar links this file into each agent harness (Claude Code, Codex, OpenCode, and the rest), so what you write here applies to all of them. -->"

    /// harness → where it reads global instructions. Claude, Codex and Grok
    /// are linked in their primary homes; each account home links that file
    /// back to the primary one. Kimi reads ~/.agents/AGENTS.md itself; Muse
    /// and Devin read ~/.claude/CLAUDE.md, and Cursor keeps user rules in its
    /// cloud dashboard.
    public static var links: [String: URL] {
        let home = Paths.home
        let config = Paths.xdgConfigHome
        return [
            "claude": home.appendingPathComponent(".claude/CLAUDE.md"),
            "codex": home.appendingPathComponent(".codex/AGENTS.md"),
            "opencode": (Env.get("OPENCODE_CONFIG_DIR").map(Paths.expand) ?? config.appendingPathComponent("opencode")).appendingPathComponent("AGENTS.md"),
            "agy": home.appendingPathComponent(".gemini/config/AGENTS.md"),
            "grok": home.appendingPathComponent(".grok/AGENTS.md"),
            "copilot": (Env.get("COPILOT_HOME").map(Paths.expand) ?? home.appendingPathComponent(".copilot")).appendingPathComponent("copilot-instructions.md"),
        ]
    }

    /// Nothing but the explanatory header, or nothing at all, counts as no
    /// rules yet.
    static func blank() -> Bool {
        let text = (try? String(contentsOf: canonical, encoding: .utf8)) ?? ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == header
    }

    /// Link the named harnesses, or every harness whose config directory
    /// exists. A file already there holds rules someone wrote: the first one
    /// found becomes the shared file when there is none yet; one that matches
    /// it is replaced by the link; any other is kept beside it as .bak.
    /// Returns what it did, a line each.
    public static func ensure() throws {
        try FileManager.default.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        if blank() { try Data((header + "\n").utf8).write(to: canonical) }
    }

    public static func link(_ harnesses: [String] = []) throws -> [String] {
        let fm = FileManager.default
        var said: [String] = []
        try ensure()
        let all = links
        let targets: [URL] = harnesses.isEmpty
            ? all.keys.sorted().compactMap { all[$0] }.filter { Paths.isDir($0.deletingLastPathComponent()) }
            : harnesses.compactMap { all[$0] }
        for target in targets {
            if target.resolvingSymlinksInPath().path == canonical.resolvingSymlinksInPath().path { continue }
            if Paths.isFile(target) {
                if blank() {
                    if AccountState.isSymlink(target) {
                        try? fm.removeItem(at: canonical)
                        try fm.createSymbolicLink(at: canonical, withDestinationURL: target.resolvingSymlinksInPath())
                    } else {
                        try? fm.removeItem(at: canonical)
                        try fm.moveItem(at: target, to: canonical)
                    }
                } else if (try? Data(contentsOf: target)) != (try? Data(contentsOf: canonical)) {
                    var backup = target.appendingPathExtension("bak")
                    if AccountState.lexists(backup) {
                        let stamp = DateFormatter()
                        stamp.dateFormat = "yyyyMMddHHmmss"
                        backup = URL(fileURLWithPath: target.path + ".\(stamp.string(from: Date())).bak")
                    }
                    try fm.moveItem(at: target, to: backup)
                    said.append("Kept your previous instructions as \(backup.path)")
                }
            } else if AccountState.lexists(target) && !AccountState.isSymlink(target) {
                said.append("Skipping \(target.path): not a file")
                continue
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            try fm.createSymbolicLink(at: target, withDestinationURL: canonical)
            said.append("Linked \(target.path)")
        }
        return said
    }
}
