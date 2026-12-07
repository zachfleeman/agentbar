import AppKit
import Foundation
import AgentBarCore
import UserNotifications

/// Every external command the panel runs. AgentBar runs its own `agentbar` CLI (next to the app executable in
/// the bundle, else on PATH). All argv live here so they can be reconciled
/// with the CLI in one place. Usage refreshes don't go through here: the
/// store runs collectors in-process (`Refresh.run`).
enum Actions {
    // MARK: - The argv (without the leading `agentbar`)

    enum Argv {
        /// §7.2: `<id> <first|additional>` lines.
        static let check = ["account", "add", "--check"]
        /// §7.1 #6: add a sign-in, following the `@@agentbar` event stream (§7.3).
        static func add(_ agent: String, label: String) -> [String] {
            ["account", "add", "--events", agent] + (label.isEmpty ? [] : [label])
        }
        /// §7.1 #7: sign in again; `account` is an account id or ":primary".
        static func reauth(_ agent: String, account: String) -> [String] {
            ["account", "add", "--events", "--reauth", account, agent]
        }
        /// §7.1 #8/#9: `args` = signOutArgs (agent [, account id | "primary"]).
        /// Copilot too: the CLI opens a terminal for its sign-out itself.
        static func remove(_ args: [String]) -> [String] { ["account", "remove", "--yes", "--agent"] + args }
        /// §7.1 #10.
        static func rename(_ agent: String, account: String, label: String) -> [String] {
            ["account", "rename", agent, account, label]
        }
        /// §7.1 #11.
        static func use(_ agent: String, account: String) -> [String] { ["account", "use", agent, account] }
        /// §7.1 #12: a harness id or provider id (the CLI maps key
        /// providers to opencode).
        static func setDefault(_ id: String) -> [String] { ["default", "agent", "--select", id] }
        /// Prints the default agent's id, or nothing.
        static let readDefault = ["default", "agent"]
        /// §7.1 #13: the default agent with a picker (the CLI picks the terminal).
        static let launchDefault = ["launch", "--pick"]
        /// §7.1 #14/#15: a line. Key providers open in OpenCode with
        /// `--provider`; `--account` switches a non-active account first.
        static func launch(agent: String? = nil, provider: String? = nil, account: String? = nil) -> [String] {
            ["launch"] + (agent.map { ["--agent", $0] } ?? []) + (provider.map { ["--provider", $0] } ?? [])
                + (account.map { ["--account", $0] } ?? [])
        }
        // §7.1 #16/#17 `agentbar make`: dropped for now ("Make something cool" is out of scope).
        /// §7.1 #20.
        static func desktop(_ agent: String) -> [String] { ["launch", "--desktop", agent] }
        /// §7.1 #18.
        static let editInstructions = ["instructions", "--edit"]
        /// §7.1 #21: upstream runs `opencode auth login` in a terminal. The
        /// CLI has no such command yet, so this starts OpenCode, where
        /// `/connect` adds a provider. (Gap.)
        static let otherOpenCodeProvider = ["launch", "--agent", "opencode"]
    }

    // MARK: - Finding the CLI

    /// `agentbar` in Contents/Resources/bin (beside the executable would clash
    /// with `AgentBar` on a case-insensitive volume), else on PATH.
    static var cliPath: String? {
        let fm = FileManager.default
        if let bin = Bundle.main.resourceURL?.appendingPathComponent("bin/agentbar").path, fm.isExecutableFile(atPath: bin) { return bin }
        return Shell.which("agentbar")
    }

    private static func process(_ argv: [String]) -> Process? {
        guard let cli = cliPath else {
            NSLog("\(AppInfo.name): agentbar CLI not found; can't run agentbar \(argv.first ?? "")")
            return nil
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = argv
        p.environment = Shell.environment
        p.standardInput = FileHandle.nullDevice
        return p
    }

    /// Fire and forget (upstream's `Util.execArgv`).
    static func run(_ argv: [String]) {
        guard let p = process(argv) else { return }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { NSLog("\(AppInfo.name): agentbar \(argv.first ?? "") failed to start: \(error)") }
    }

    struct Output: Sendable { var status: Int32; var out: String }

    /// Run and read stdout and the exit code (stderr folded in).
    static func capture(_ argv: [String], mergeStderr: Bool = false) async -> Output? {
        guard let p = process(argv) else { return nil }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = mergeStderr ? pipe : FileHandle.nullDevice
        return await withCheckedContinuation { (cont: CheckedContinuation<Output?, Never>) in
            let reader = DispatchQueue(label: "agentbar.capture")
            reader.async {
                do { try p.run() } catch { cont.resume(returning: nil); return }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: Output(status: p.terminationStatus, out: String(decoding: data, as: UTF8.self)))
            }
        }
    }

    /// Remove a sign-in; a notification says so when it fails (§6.7).
    static func remove(_ args: [String], title: String, agent: String) {
        Task {
            guard let out = await capture(Argv.remove(args), mergeStderr: true) else { return }
            if out.status != 0 { await notify(title: title, body: out.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
    }

    @MainActor
    static func notify(title: String, body: String) async {
        guard Bundle.main.bundleIdentifier != nil else { NSLog("\(title): \(body)"); return }
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert])
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: - The followed add (§7.3)

    /// A running `agentbar account add --events`: stdout lines and the exit
    /// arrive on the main queue; stdin takes pasted codes; cancel = SIGTERM.
    final class Follower: @unchecked Sendable {
        private let process: Process
        private let stdin = Pipe()
        private var buffer = Data()

        init?(_ argv: [String], onLine: @escaping @MainActor (String) -> Void, onExit: @escaping @MainActor () -> Void) {
            guard let p = Actions.process(argv) else { return nil }
            process = p
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = stdin
            out.fileHandleForReading.readabilityHandler = { [weak self] h in
                let chunk = h.availableData
                guard let self else { return }
                if chunk.isEmpty { h.readabilityHandler = nil; return }
                self.buffer.append(chunk)
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: self.buffer[self.buffer.startIndex..<nl], as: UTF8.self)
                    self.buffer.removeSubrange(self.buffer.startIndex...nl)
                    let text = line.hasSuffix("\r") ? String(line.dropLast()) : line
                    DispatchQueue.main.async { MainActor.assumeIsolated { onLine(text) } }
                }
            }
            p.terminationHandler = { _ in
                // Let the last lines land before the exit.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { onExit() } }
            }
            do { try p.run() } catch { return nil }
        }

        var running: Bool { process.isRunning }
        func write(_ text: String) {
            guard process.isRunning else { return }
            try? stdin.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        }
        func terminate() { if process.isRunning { process.terminate() } }
    }

    // MARK: - Desktop apps (§6.8, §9.3 #12)

    /// Candidate bundle ids per agent. None of these apps is installed on
    /// the Mac this was written on (checked /Applications with mdls), so
    /// every id is UNVERIFIED. Agents without a known Mac app are left out.
    static let desktopApps: [String: [String]] = [
        "claude": ["com.anthropic.claudefordesktop"],   // unverified
        "codex": ["com.openai.chat"],                   // ChatGPT; unverified
        "cursor": ["com.todesktop.230313mzl4w4u92"],    // unverified
    ]

    struct DesktopApp: Hashable { var bundleId: String; var url: URL; var name: String }

    static func desktopApp(_ providerId: String) -> DesktopApp? {
        for id in desktopApps[providerId] ?? [] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                return DesktopApp(bundleId: id, url: url, name: name)
            }
        }
        return nil
    }

    /// Activate the running app, else launch it through the CLI, else
    /// NSWorkspace. (NSWorkspace decides whether the button shows.)
    @MainActor
    static func openDesktop(_ providerId: String) {
        guard let app = desktopApp(providerId) else { return }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleId).first {
            running.activate()
            return
        }
        if cliPath != nil { run(Argv.desktop(providerId)); return }
        NSWorkspace.shared.openApplication(at: app.url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Sign-in pages open in the default browser; there is no generic
    /// private mode on macOS (§9.3 #13), so `isPrivate` is ignored.
    @MainActor
    static func openURL(_ text: String, isPrivate: Bool = false) {
        guard let url = URL(string: text), url.scheme == "https" else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Default agent

    /// `agentbar default agent` (an id or nothing), else
    /// ~/.config/agentbar/default-agent.json.
    static func readDefaultAgent() async -> String {
        if let out = await capture(Argv.readDefault), out.status == 0 {
            return out.out.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        }
        let file = Paths.home.appendingPathComponent(".config/agentbar/default-agent.json")
        return (try? Data(contentsOf: file)).flatMap(parseDefault) ?? ""
    }

    static var defaultAgentFile: URL { Paths.home.appendingPathComponent(".config/agentbar/default-agent.json") }

    /// A JSON string, or an object with `agent` / `id` / `default`.
    static func parseDefault(_ data: Data) -> String? {
        guard let v = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            let t = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty || t.contains(" ") || t.contains("{") ? nil : t
        }
        if let s = v as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let o = v as? [String: Any] {
            for k in ["agent", "id", "default"] { if let s = o[k] as? String { return s.trimmingCharacters(in: .whitespaces) } }
            if o.keys.contains("agent") { return "" }
        }
        return nil
    }
}
