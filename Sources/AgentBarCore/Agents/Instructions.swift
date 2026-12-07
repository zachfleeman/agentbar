import Foundation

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
