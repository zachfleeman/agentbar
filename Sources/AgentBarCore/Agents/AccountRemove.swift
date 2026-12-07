import Foundation

// Forgetting a sign-in. Removing
// deletes the sign-in here; where a CLI's logout would revoke it for every
// other copy too, its saved credential is deleted instead. Then the agent is
// hidden, so a key it still reads from the environment doesn't bring it
// back; signing in again shows it.

public enum AccountRemove {
    public static let providers: Set<String> = ["agy", "claude", "codex", "copilot", "cursor", "grok", "minimax", "muse", "opencode", "openrouter", "synthetic", "zai"]

    /// The OpenCode integrations each key provider's usage is read from.
    public static let opencodeIntegrations: [String: [String]] = [
        "minimax": ["minimax", "minimax-cn", "minimax-coding-plan", "minimax-cn-coding-plan"],
        "opencode": ["opencode", "opencode-go"],
        "zai": ["zai", "zhipuai"],
        "openrouter": ["openrouter"],
        "synthetic": ["synthetic"],
    ]

    public static func canonical(_ raw: String) -> String {
        switch raw { case "gemini": "agy"; case "cursor-agent": "cursor"; default: raw }
    }

    /// Gemini's sign-in: agy keeps it in the Keychain (service `gemini`,
    /// account `antigravity`), or in a file where there's none, and has no
    /// logout of its own.
    static func forgetGemini() throws {
        let store = AgentRuntime.secrets
        let account = "antigravity"
        if store.exists(service: "gemini", account: account) {
            store.delete(service: "gemini", account: account)
            if store.exists(service: "gemini", account: account) {
                throw AccountError("Couldn't clear Gemini's sign-in from the Keychain.")
            }
        }
        let dir = Env.get("AGY_DIR").map(Paths.expand) ?? Paths.home.appendingPathComponent(".gemini/antigravity-cli")
        let token = dir.appendingPathComponent("antigravity-oauth-token")
        if AccountState.lexists(token) {
            do { try FileManager.default.removeItem(at: token) } catch { throw AccountError("Couldn't remove \(token.path).") }
        }
    }

    /// Every OpenCode credential under the integrations given, as `agentbar
    /// account add` saves a key there. The export carries the secrets, which
    /// stay in this process's memory.
    static func opencodeLogout(_ integrations: [String]) throws {
        guard let export = AgentRuntime.run("opencode", ["auth", "export"], nil, nil), export.status == 0 else {
            throw AccountError("Couldn't read OpenCode's sign-ins.")
        }
        for case let credential as JSONObject in arr(parseJSON(export.stdout)) {
            let integration = str(credential["integrationID"]), id = str(credential["id"])
            guard integrations.contains(integration), !id.isEmpty else { continue }
            guard AgentRuntime.run("opencode", ["auth", "logout", integration, id], nil, nil)?.status == 0 else {
                throw AccountError("OpenCode didn't sign out of \(integration).")
            }
        }
    }

    /// Forget a sign-in. Returns what to say. `interactive`: stdin is a
    /// terminal (Copilot signs out only from inside a session).
    @discardableResult
    public static func run(_ rawProvider: String, account: String?, interactive: Bool, selfPath: String) throws -> String {
        let provider = canonical(rawProvider)
        var name = AgentCatalog.names[provider] ?? provider
        var hides = true
        if let p = AccountProvider(rawValue: provider) {
            guard let account, !account.isEmpty else { throw AccountError("Name the \(p.name) account to remove.") }
            // The removal says, under the registry's lock, whether it was the last.
            let removed = try AccountState.remove(p, account)
            name = removed.account.displayLabel
            hides = removed.last
        } else {
            switch provider {
            case "agy": try forgetGemini()
            case "muse":
                guard AgentRuntime.run("muse", ["logout"], nil, nil)?.status == 0 else { throw AccountError("Muse didn't sign out.") }
            case "cursor":
                guard AgentRuntime.run("cursor-agent", ["logout"], nil, nil)?.status == 0 else { throw AccountError("Cursor didn't sign out.") }
            case "copilot":
                if interactive {
                    let process = Process()
                    guard let path = Shell.which("copilot") else { throw AccountError(AgentCatalog.missingMessage("copilot")) }
                    process.executableURL = URL(fileURLWithPath: path)
                    process.arguments = ["-i", "/logout"]
                    try process.run()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else { throw AccountError("Copilot didn't sign out.") }
                } else {
                    // Copilot signs out from its own session, which needs a
                    // terminal: this command runs again in one.
                    try Launch.openCommand([selfPath, "account", "remove", "--yes", "--agent", "copilot"])
                    return "Signing out of Copilot in a terminal."
                }
            default:
                if let integrations = opencodeIntegrations[provider] {
                    try opencodeLogout(integrations)
                }
                // Kimi, Grok Bot, Devin, Ollama: no sign-in of AgentBar's to
                // forget, only hidden.
            }
        }
        // Hidden once its last sign-in is gone. Signing in again shows it.
        if hides { Settings.setHidden(provider, true) }
        AgentRuntime.refresh(provider, true)
        return "Forgot \(name)."
    }
}
