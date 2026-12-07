import XCTest
@testable import AgentBarCore

final class AccountsSystemTests: AccountsTestCase {
    /// The real probe sees another process's environment (what keeps a
    /// login from being pulled out from under a running session).
    func testSystemProcessProbeSeesEnvironment() throws {
        // Apple's own binaries keep their environment from sysctl; Claude
        // Code, Codex and the rest (Developer ID) don't, so use a copy.
        let copy = root.appendingPathComponent("agent-sleep")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: copy.path)
        // Re-signed ad hoc: a copied platform binary keeps a signature that
        // no longer matches where it lives.
        XCTAssertEqual(Shell.run("/usr/bin/codesign", ["-f", "-s", "-", copy.path])?.status, 0)
        let sleeper = Process()
        sleeper.executableURL = copy
        sleeper.arguments = ["30"]
        sleeper.environment = ["CLAUDE_CONFIG_DIR": "/tmp/agentbar-probe-home"]
        try sleeper.run()
        defer { sleeper.terminate() }
        usleep(500_000)
        XCTAssertTrue(sleeper.isRunning)
        let probe = SystemProcessProbe()
        let found = probe.processes().first { $0.pid == sleeper.processIdentifier }
        XCTAssertEqual(found?.env["CLAUDE_CONFIG_DIR"], "/tmp/agentbar-probe-home")
        XCTAssertEqual(found?.args.first, copy.path)
        XCTAssertFalse(probe.startStamp(sleeper.processIdentifier).isEmpty)
        AgentRuntime.processes = probe
        XCTAssertEqual(AccountState.homeUsers(.claude, URL(fileURLWithPath: "/tmp/agentbar-probe-home")), [sleeper.processIdentifier])
    }

    /// The string a home is exported as is the one its Keychain service
    /// hashes, for every kind of home.
    func testExportedHomeMatchesKeychainService() throws {
        try signInClaude(claudeHome, token: "t-main", uuid: "u-main", email: "me@example.com")
        let pending = try AccountState.begin(.claude, label: "Work")
        XCTAssertEqual(ClaudeLogin.service(for: pending), ClaudeLogin.service(configDir: AccountState.envPath(pending)))
        try signInClaude(pending, token: "t-work", uuid: "u-work", email: "work@example.com")
        let entry = try AccountState.register(.claude, label: "Work", pending: pending)

        // Held back by a session in work's home: new sessions start there.
        processes.running = [RunningProcess(pid: 1, args: ["claude"], env: ["CLAUDE_CONFIG_DIR": entry.home])]
        _ = try AccountState.use(.claude, "work")
        let exported = try XCTUnwrap(AccountState.launchHome(.claude))
        XCTAssertEqual(exported, entry.home)
        XCTAssertNotNil(keychain.read(service: ClaudeLogin.service(configDir: exported), account: "tester"))

        // Work seated, main parked in .primary; a session there holds main back.
        processes.running = []
        _ = try AccountState.use(.claude, "work")
        let parkedHome = Paths.accountsDir.appendingPathComponent("claude/.primary")
        processes.running = [RunningProcess(pid: 3, args: ["claude"], env: ["CLAUDE_CONFIG_DIR": parkedHome.path])]
        _ = try AccountState.use(.claude, "main")
        let parked = try XCTUnwrap(AccountState.launchHome(.claude))
        XCTAssertEqual(parked, AccountState.envPath(parkedHome))
        XCTAssertNotNil(keychain.read(service: ClaudeLogin.service(configDir: parked), account: "tester"))
    }

    func fakeCLI(_ name: String, _ body: String) throws {
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
        chmod(file.path, 0o755)
        savedEnv["PATH"] = savedEnv["PATH"] ?? ProcessInfo.processInfo.environment["PATH"]
        setenv("PATH", bin.path + ":/usr/bin:/bin", 1)
    }

    var pendingEntries: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: Paths.accountsDir.appendingPathComponent("codex/.pending").path)) ?? []
    }

    /// The panel's contract: a first sign-in, then an added account, as the
    /// event stream and the CLI's own lines.
    func testAddFlowEvents() throws {
        setenv("FAKE_MAIN", Self.jwt(["email": "me@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "a-main"]]), 1)
        setenv("FAKE_SIDE", Self.jwt(["email": "side@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "a-side"]]), 1)
        defer { unsetenv("FAKE_MAIN"); unsetenv("FAKE_SIDE") }
        try fakeCLI("codex", """
        dir="${CODEX_HOME:-$HOME/.codex}"; mkdir -p "$dir"
        if [ -n "$CODEX_HOME" ]; then t="$FAKE_SIDE"; a=a-side; else t="$FAKE_MAIN"; a=a-main; fi
        echo "Open https://auth.openai.com/device to sign in"
        echo "Enter code: ABCD-EFGH"
        printf '{"tokens":{"id_token":"%s","account_id":"%s"}}' "$t" "$a" > "$dir/auth.json"
        """)
        var lines: [String] = []
        try AccountAddRun(provider: AccountAdd.provider("codex")!, events: true, output: { lines.append($0) }).run()
        XCTAssertEqual(lines, ["@@agentbar status Sign in to Codex in your browser.", "Open https://auth.openai.com/device to sign in",
                               "Enter code: ABCD-EFGH", "@@agentbar done Signed in to Codex."])
        XCTAssertEqual(DefaultAgent.current, "codex", "the first sign-in becomes the default")
        XCTAssertEqual(notifier.posted.last?.action ?? [], ["agentbar", "launch", "--agent", "codex"])

        lines = []
        try AccountAddRun(provider: AccountAdd.provider("codex")!, label: "Side", events: true, output: { lines.append($0) }).run()
        XCTAssertEqual(lines.first, "@@agentbar status Sign in as the account you're adding in the private window that opens.")
        XCTAssertTrue(lines.contains("Enter code: ABCD-EFGH"))
        XCTAssertEqual(lines.last, "@@agentbar done Added Side (side@example.com).")
        let registry = AccountState.load(.codex)
        XCTAssertEqual(registry.accounts.map(\.id), ["main", "side"])
        XCTAssertEqual(registry.active, "side", "the newest account is the one sessions use")
        XCTAssertTrue(pendingEntries.isEmpty)

        // The same account again is refused, and leaves nothing behind.
        setenv("FAKE_SIDE", Self.jwt(["email": "me@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "a-main"]]), 1)
        lines = []
        XCTAssertThrowsError(try AccountAddRun(provider: AccountAdd.provider("codex")!, events: true, output: { lines.append($0) }).run())
        XCTAssertTrue(lines.last?.hasPrefix("@@agentbar error That's Side") ?? false, "\(lines)")
        XCTAssertTrue(pendingEntries.isEmpty)
    }

    func testCancelStopsLoginAndRemovesPendingHome() throws {
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        try fakeCLI("codex", "echo waiting; exec /bin/sleep 30")
        let run = AccountAddRun(provider: AccountAdd.provider("codex")!, events: true, output: { _ in })
        let done = expectation(description: "login returns")
        let started = Date()
        DispatchQueue.global().async { _ = try? run.run(); done.fulfill() }
        while pendingEntries.isEmpty && Date().timeIntervalSince(started) < 5 { usleep(50_000) }
        usleep(300_000)
        run.cancel()
        wait(for: [done], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(pendingEntries.isEmpty)
    }
}
