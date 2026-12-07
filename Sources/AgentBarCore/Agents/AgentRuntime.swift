import Darwin
import Foundation
@preconcurrency import UserNotifications

/// What the agent commands reach outside their own files through, each
/// swappable so tests never touch the real Keychain, processes, or
/// Notification Center.
public enum AgentRuntime {
    nonisolated(unsafe) public static var secrets: SecretStore = SecurityCLIStore()
    nonisolated(unsafe) public static var processes: ProcessProbe = SystemProcessProbe()
    nonisolated(unsafe) public static var notifier: AgentNotifier = SystemNotifier()
    /// Asks for fresh usage records after a change (`agentbar collect`), in the
    /// background. The CLI and the app set it; a library caller gets nothing.
    nonisolated(unsafe) public static var refresh: (_ provider: String, _ limitsOnly: Bool) -> Void = { _, _ in }
    /// Runs a program and waits; the add flow's logins and logouts go
    /// through it. Swapped in tests.
    nonisolated(unsafe) public static var run: (_ program: String, _ args: [String], _ input: Data?, _ env: [String: String]?) -> Shell.Result? = { program, args, input, env in
        Shell.run(program, args, input: input, timeout: 120, env: env)
    }
}

// MARK: - Processes

/// One running process of this user: its arguments and environment.
public struct RunningProcess {
    public var pid: Int32
    public var args: [String]
    public var env: [String: String]
    public init(pid: Int32, args: [String], env: [String: String]) {
        self.pid = pid; self.args = args; self.env = env
    }
}

public protocol ProcessProbe: AnyObject {
    /// Every process this user runs, other than this one.
    func processes() -> [RunningProcess]
    /// When a process started, as an opaque stamp; "" when it isn't running.
    func startStamp(_ pid: Int32) -> String
}

/// The upstream reads /proc/<pid>/environ; macOS hands a process's own
/// user the same through sysctl KERN_PROCARGS2.
public final class SystemProcessProbe: ProcessProbe {
    public init() {}

    public func processes() -> [RunningProcess] {
        let me = getpid()
        var count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 0, pid != me else { return nil }
            return Self.read(pid)
        }
    }

    static func read(_ pid: pid_t) -> RunningProcess? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = 4
        // The executable path, then padding NULs.
        while index < size && buffer[index] != 0 { index += 1 }
        while index < size && buffer[index] == 0 { index += 1 }
        var strings: [String] = []
        var start = index
        while index < size {
            if buffer[index] == 0 {
                if index == start { break }
                strings.append(String(decoding: buffer[start..<index], as: UTF8.self))
                start = index + 1
            }
            index += 1
        }
        let args = Array(strings.prefix(Int(max(0, argc))))
        var env: [String: String] = [:]
        for entry in strings.dropFirst(args.count) {
            guard let eq = entry.firstIndex(of: "=") else { continue }
            env[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return RunningProcess(pid: pid, args: args, env: env)
    }

    public func startStamp(_ pid: Int32) -> String {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return "" }
        return "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
    }
}

/// No processes at all, unless a test adds some.
public final class FakeProcessProbe: ProcessProbe, @unchecked Sendable {
    public var running: [RunningProcess] = []
    public var stamps: [Int32: String] = [:]
    public init() {}
    public func processes() -> [RunningProcess] { running }
    public func startStamp(_ pid: Int32) -> String { stamps[pid] ?? "" }
}

// MARK: - Notifications

public protocol AgentNotifier: AnyObject {
    /// `action` is the agentbar command a click runs, where clicks can run one.
    func post(title: String, body: String, action: [String]?)
}

/// Notification Center through `osascript`, which needs no bundle (the CLI
/// has none). It can't run anything on a click, so an offered action is
/// spelled out as the command to type. The app sets its own notifier,
/// built on UserNotifications, which can.
public final class SystemNotifier: AgentNotifier {
    public init() {}

    /// The category of a notification whose click runs its `action`
    /// (userInfo["action"], a agentbar argv); the app's delegate answers it.
    public static let actionCategory = "agentbar.action"

    /// Inside an .app bundle UserNotifications works; a bare executable
    /// (the CLI) has no bundle for it to post as.
    static var bundled: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app")
    }

    public func post(title: String, body: String, action: [String]?) {
        if Self.bundled {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if let action, !action.isEmpty {
                content.userInfo = ["action": action]
                content.categoryIdentifier = Self.actionCategory
            }
            let center = UNUserNotificationCenter.current()
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                if granted { center.add(request) }
            }
            return
        }
        var text = body
        if let action, !action.isEmpty { text += " Run: " + action.joined(separator: " ") }
        Shell.run("/usr/bin/osascript", [
            "-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run",
            title, text,
        ], timeout: 10)
    }
}

/// Keeps what would be posted, for tests.
public final class RecordingNotifier: AgentNotifier, @unchecked Sendable {
    public var posted: [(title: String, body: String, action: [String]?)] = []
    public init() {}
    public func post(title: String, body: String, action: [String]?) { posted.append((title, body, action)) }
}
