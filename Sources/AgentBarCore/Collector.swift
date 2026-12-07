import Foundation

/// One agent or provider: prints one record. Collectors never write to an agent's own
/// files; credentials are only read.
public protocol Collector: Sendable {
    var id: String { get }
    var name: String { get }
    func collect(_ options: CollectOptions) async -> JSONObject
}

// MARK: - Settings (~/.config/agentbar/settings.json)

public struct Settings: Equatable, Sendable {
    /// Seconds between refreshes, 30…3600.
    public var refreshIntervalSec: Int = 900
    /// `providers.<id>.enabled` set to false.
    public var disabled: Set<String> = []
    /// Agents hidden by deleting their line (`agentbar account remove`), shown
    /// again by signing in.
    public var hidden: Set<String> = []
    public var terminal: String = ""

    public init() {}

    public static func load() -> Settings {
        let raw = readJSON(Paths.settingsFile)
        var s = Settings()
        if raw["refreshIntervalSec"] != nil { s.refreshIntervalSec = max(30, min(3600, number(raw["refreshIntervalSec"]))) }
        s.terminal = str(raw["terminal"])
        for (id, value) in obj(raw["providers"]) {
            let enabled = obj(value)["enabled"]
            if isJSONBool(enabled), !(enabled as! NSNumber).boolValue { s.disabled.insert(id) }
        }
        s.hidden = Set(arr(raw["hidden"]).map(str).filter { !$0.isEmpty })
        return s
    }

    /// Shown in the panel: neither disabled nor hidden.
    public func enabled(_ id: String) -> Bool { !disabled.contains(id) && !hidden.contains(id) }

    /// Change one key of the settings file in place, keeping the rest.
    public static func update(_ change: (inout JSONObject) -> Void) {
        var raw = readJSON(Paths.settingsFile)
        change(&raw)
        try? writeJSON(Paths.settingsFile, raw, sorted: true)
    }

    public static func setHidden(_ id: String, _ hidden: Bool) {
        update { raw in
            var list = Set(arr(raw["hidden"]).map(str))
            if hidden { list.insert(id) } else { list.remove(id) }
            raw["hidden"] = list.sorted()
        }
    }
}

// MARK: - Shared reader hooks
//
// The readers of other harnesses' stores live in Readers/. Every collector
// reading them calls through here.

public enum RefreshClock {
    /// When the current refresh began (AGENTBAR_REFRESH_AT), so forced reads within one refresh
    /// share what another already read.
    public static var startedAtMs: Int64 {
        if let raw = Env.get("AGENTBAR_REFRESH_AT"), let n = Int64(raw) { return n }
        return processStart
    }
    static let processStart = nowMs()
}
