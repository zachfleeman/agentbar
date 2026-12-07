import Foundation

/// The user-visible app name and the IPC name. Renaming the app is the
/// `name` line (scripts/bundle.sh reads it from here too).
enum AppInfo {
    static let name = "AgentBar"
    static let bundleId = "dev.agentbar"
    /// DistributedNotificationCenter name; userInfo `action` is open, close,
    /// toggle, refresh, show or hide, with `agent` (and `shown`) for show.
    static let ipcNotification = "dev.agentbar.panel"
}
