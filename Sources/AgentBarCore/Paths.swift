import Foundation

// Where AgentBar keeps its own files on macOS, and where agents keep theirs.
//
// AgentBar's own files:
//   usage records        ~/Library/Application Support/AgentBar/usage/<id>.json
//   accounts, order      ~/Library/Application Support/AgentBar
//   caches               ~/Library/Caches/AgentBar/agent-usage
//   per-agent config     ~/.config/agentbar/agents/<id>.json
//
// AGENTBAR_STATE_DIR, AGENTBAR_CACHE_DIR and AGENTBAR_CONFIG_DIR move each root
// wholesale, which is what tests use. Agent CLIs keep their own paths.

public enum Env {
    public static func get(_ key: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

public enum Paths {
    /// $HOME when set (as Python's Path.home() reads it, so tests can move
    /// it), else the account's home.
    public static var home: URL {
        if let h = Env.get("HOME") { return URL(fileURLWithPath: h, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// `~`, `$VAR` and `${VAR}` expanded, then made absolute and standardized.
    public static func expand(_ path: String) -> URL {
        var text = path
        if text == "~" || text.hasPrefix("~/") { text = home.path + text.dropFirst() }
        text = expandVars(text)
        return URL(fileURLWithPath: text).standardizedFileURL
    }

    public static func expandVars(_ text: String) -> String {
        guard text.contains("$") else { return text }
        let regex = try! NSRegularExpression(pattern: #"\$(\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))"#)
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let nameRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
            guard let r = Range(nameRange, in: text), let whole = Range(match.range, in: result) else { continue }
            if let value = ProcessInfo.processInfo.environment[String(text[r])] {
                result.replaceSubrange(whole, with: value)
            }
        }
        return result
    }

    public static var appSupport: URL {
        if let dir = Env.get("AGENTBAR_STATE_DIR") { return expand(dir) }
        return home.appendingPathComponent("Library/Application Support/AgentBar", isDirectory: true)
    }

    /// The usage records the panel watches: `<id>.json` each.
    public static var usageDir: URL { ensure(appSupport.appendingPathComponent("usage", isDirectory: true)) }

    /// Account registries (`accounts/<agent>.json`).
    public static var accountsDir: URL { appSupport.appendingPathComponent("accounts", isDirectory: true) }

    public static var cacheRoot: URL {
        if let dir = Env.get("AGENTBAR_CACHE_DIR") { return ensure(expand(dir)) }
        return ensure(home.appendingPathComponent("Library/Caches/AgentBar/agent-usage", isDirectory: true))
    }

    /// AgentBar's per-agent config (`<id>.json` each).
    public static var agentConfigDir: URL {
        if let dir = Env.get("AGENTBAR_CONFIG_DIR") { return expand(dir).appendingPathComponent("agents", isDirectory: true) }
        return home.appendingPathComponent(".config/agentbar/agents", isDirectory: true)
    }

    public static var settingsFile: URL {
        if let dir = Env.get("AGENTBAR_CONFIG_DIR") { return expand(dir).appendingPathComponent("settings.json") }
        return home.appendingPathComponent(".config/agentbar/settings.json")
    }

    public static var xdgConfigHome: URL { Env.get("XDG_CONFIG_HOME").map(expand) ?? home.appendingPathComponent(".config") }
    public static var xdgDataHome: URL { Env.get("XDG_DATA_HOME").map(expand) ?? home.appendingPathComponent(".local/share") }
    public static var xdgCacheHome: URL { Env.get("XDG_CACHE_HOME").map(expand) ?? home.appendingPathComponent(".cache") }
    public static var xdgStateHome: URL { Env.get("XDG_STATE_HOME").map(expand) ?? home.appendingPathComponent(".local/state") }
    public static var libraryAppSupport: URL { home.appendingPathComponent("Library/Application Support") }

    @discardableResult
    public static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    public static func isDir(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }
    public static func isFile(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && !dir.boolValue
    }
}

/// A diagnostic on stderr, named for the collector. Never a credential.
public func warn(_ message: String, collector: String = "agentbar") {
    FileHandle.standardError.write(Data("\(collector): \(message)\n".utf8))
}
