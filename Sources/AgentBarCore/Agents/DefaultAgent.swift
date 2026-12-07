import Foundation

// The default coding agent, kept in
// ~/.config/agentbar/default-agent.json as {"agent": "<harness>"}.
// AgentBar picks no agent for you: unset until one is chosen, then the first
// sign-in with a harness of its own fills it if nobody has.

public enum DefaultAgent {
    public static var file: URL {
        if let dir = Env.get("AGENTBAR_CONFIG_DIR") { return Paths.expand(dir).appendingPathComponent("default-agent.json") }
        return Paths.home.appendingPathComponent(".config/agentbar/default-agent.json")
    }

    /// The default harness, nil when none was chosen.
    public static var current: String? {
        let agent = str(readJSON(file)["agent"])
        return agent.isEmpty ? nil : agent
    }

    public static func set(_ harness: String) throws {
        var raw = readJSON(file)
        raw["agent"] = harness
        try writeJSON(file, raw, sorted: true, mode: 0o600)
    }

    /// The first agent signed in on a machine with none chosen becomes the
    /// default. A default someone already picked is never touched.
    public static func setIfUnset(_ harness: String) {
        if current == nil { try? set(harness) }
    }

    public static func installed(_ harness: String) -> Bool { Shell.which(harness) != nil }

    /// What the panel's star chooses (`--select <line>`): a provider line
    /// (`claude`, `openrouter`), an account line (`claude:work`, which also
    /// switches to that account), or a harness name. A pay-as-you-go provider
    /// chooses OpenCode, where its key is saved. Returns the harness chosen.
    @discardableResult
    public static func select(_ line: String) throws -> String {
        var provider = line, account: String?
        if let colon = line.firstIndex(of: ":") {
            provider = String(line[..<colon])
            account = String(line[line.index(after: colon)...])
        }
        let harness: String
        if AgentCatalog.keyProviders[provider] != nil {
            harness = "opencode"
        } else if let h = AgentCatalog.harnesses[provider] {
            harness = h
        } else if let h = AgentCatalog.normalizeHarness(provider) {
            harness = h
        } else {
            throw AccountError("\(provider) can't be the default agent.")
        }
        guard installed(harness) else { throw AccountError(AgentCatalog.missingMessage(harness)) }
        if let account, !account.isEmpty {
            guard let p = AccountProvider(rawValue: provider) else { throw AccountError("\(provider) has no accounts to choose from.") }
            _ = try AccountState.use(p, account)
            AgentRuntime.refresh(p.rawValue, true)
        }
        try set(harness)
        return harness
    }
}
