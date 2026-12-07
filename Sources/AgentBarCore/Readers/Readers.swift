import Foundation

// The shared readers' public surface. Each enum's body lives in its own file
// (ClaudeCode.swift, Codex.swift, Pi.swift, OpenCode.swift). The signatures
// here are the contract collectors are written against; implementations follow
// the shared collector contract.
//
// Every reader returns (rows, complete): `complete` false means a source
// couldn't be read in full, so the scan isn't cached.

/// Claude Code's, MiniMax Code's and Codex's usage another collector bills
/// (collectors.py scan_routed / routed_sources / routed_match): Claude Code
/// by Routing.claudeCodeOwner, MiniMax Code by MiniMaxCode.routeOwner, and
/// Codex rollouts routed by base URL.
public enum Routed {
    /// `reuse: false` reads every Codex rollout again rather than from its
    /// per-file cache. The local collector reads Codex with a rule of its own.
    public static func scan(owner: String, reuse: Bool = true) -> (rows: [UsageRow], complete: Bool) {
        let (claude, claudeComplete) = ClaudeCode.usage(owner: owner, reread: !reuse)
        let (mcode, mcodeComplete) = MiniMaxCode.scan(owner: owner)
        let (codex, codexComplete) = owner == "local" ? ([], true) : Codex.routed(owner: owner, reuse: reuse)
        return (claude + mcode + codex, claudeComplete && mcodeComplete && codexComplete)
    }

    public static var sources: [String] {
        [ClaudeCode.dir.appendingPathComponent("projects").path, MiniMaxCode.dataDir.path,
         Codex.home.appendingPathComponent("sessions").path]
    }

    public static var match: JSONObject {
        ClaudeCode.scanMatch().merging(MiniMaxCode.scanMatch()) { _, new in new }.merging(Codex.scanMatch()) { _, new in new }
    }
}
