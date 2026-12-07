import Foundation

/// The panel's agents: which harness each line opens, which providers run in
/// OpenCode on a saved key, and the desktop app a subscription has.
public enum AgentCatalog {
    /// Panel line (provider id) → the coding harness its terminal button
    /// opens (upstream Panel.qml `harnesses`). Grok Bot, Ollama and the key
    /// providers have none of their own.
    public static let harnesses: [String: String] = [
        "agy": "agy", "claude": "claude", "codex": "codex", "copilot": "copilot", "cursor": "cursor-agent",
        "devin": "devin", "grok": "grok", "kimi": "kimi", "muse": "muse", "opencode": "opencode",
    ]

    /// Providers whose key or plan the panel saves in OpenCode, and the id
    /// OpenCode knows each by. They open there, on the model used most.
    public static let keyProviders: [String: String] = [
        "openrouter": "openrouter", "minimax": "minimax", "synthetic": "synthetic", "zai": "zai",
    ]

    /// Display names.
    public static let names: [String: String] = [
        "agy": "Gemini", "claude": "Claude", "codex": "Codex", "copilot": "Copilot", "cursor": "Cursor", "devin": "Devin",
        "grok": "Grok", "grokbot": "Grok Bot", "kimi": "Kimi", "muse": "Muse", "opencode": "OpenCode", "openrouter": "OpenRouter",
        "minimax": "MiniMax", "synthetic": "Synthetic", "zai": "Z.ai", "ollama": "Ollama Cloud",
    ]

    /// The harness names the default agent can be, with their aliases
    /// (local models and harnesses outside the panel's subscriptions left out).
    public static let harnessNames: [String: String] = [
        "opencode": "OpenCode", "claude": "Claude Code", "codex": "Codex", "grok": "Grok", "agy": "Antigravity",
        "copilot": "GitHub Copilot", "muse": "Muse Code", "cursor-agent": "Cursor CLI", "kimi": "Kimi", "devin": "Devin CLI",
    ]

    public static func normalizeHarness(_ raw: String) -> String? {
        switch raw.lowercased() {
        case "opencode", "open-code": "opencode"
        case "claude", "claude-code": "claude"
        case "codex": "codex"
        case "grok": "grok"
        case "agy", "antigravity", "antigravity-cli", "gemini", "gemini-cli": "agy"
        case "copilot", "github-copilot": "copilot"
        case "muse", "muse-code", "musecode": "muse"
        case "cursor", "cursor-agent": "cursor-agent"
        case "kimi", "kimi-code": "kimi"
        case "devin", "devin-cli": "devin"
        default: nil
        }
    }

    /// The provider id a harness answers for (cursor-agent → cursor).
    public static func provider(forHarness harness: String) -> String {
        harnesses.first(where: { $0.value == harness })?.key ?? harness
    }

    /// Install hints for a harness that isn't on PATH. AgentBar doesn't install
    /// CLIs itself; a harness without a hint here just says it's missing.
    public static let installHints: [String: String] = [
        "claude": "curl -fsSL https://claude.ai/install.sh | bash",
        "codex": "brew install codex",
        "copilot": "npm install -g @github/copilot",
        "cursor-agent": "curl https://cursor.com/install -fsS | bash",
        "opencode": "brew install opencode",
    ]

    public static func missingMessage(_ harness: String) -> String {
        let name = harnessNames[harness] ?? harness
        if let hint = installHints[harness] { return "\(name) isn't installed. Install it with: \(hint)" }
        return "\(name) isn't installed (no \(harness) on PATH)."
    }

    /// The desktop app a subscription has: bundle ids first (`open -b`), then
    /// the app's name (`open -a`). Only the well-known bundle ids are listed
    /// (none of these apps is installed here to check); the rest open by
    /// name, so a wrong id can never open some other app.
    public static let desktopApps: [String: (bundleIds: [String], names: [String])] = [
        "claude": (["com.anthropic.claudefordesktop"], ["Claude"]),
        "codex": (["com.openai.chat"], ["ChatGPT"]),
        "cursor": (["com.todesktop.230313mzl4w4u92"], ["Cursor"]),
        "agy": ([], ["Antigravity"]),
        "opencode": ([], ["OpenCode"]),
        "grok": ([], ["Grok"]),
        "grokbot": ([], ["Grok"]),
    ]
}
