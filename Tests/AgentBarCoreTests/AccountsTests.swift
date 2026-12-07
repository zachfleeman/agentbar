import XCTest
@testable import AgentBarCore

/// Shared sandbox: a temp HOME and AgentBar roots, an in-memory Keychain, no
/// processes, notifications recorded. Never the real Keychain or home.
class AccountsTestCase: XCTestCase {
    var root: URL!
    var keychain: MemorySecretStore!
    var processes: FakeProcessProbe!
    var notifier: RecordingNotifier!
    var savedEnv: [String: String?] = [:]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-accounts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = root.resolvingSymlinksInPath()
        for (key, value) in ["HOME": root.path, "AGENTBAR_STATE_DIR": root.appendingPathComponent("state").path,
                             "AGENTBAR_CACHE_DIR": root.appendingPathComponent("cache").path,
                             "AGENTBAR_CONFIG_DIR": root.appendingPathComponent("config").path,
                             "USER": "tester", "XDG_STATE_HOME": root.appendingPathComponent(".local/state").path] {
            savedEnv[key] = ProcessInfo.processInfo.environment[key]
            setenv(key, value, 1)
        }
        keychain = MemorySecretStore()
        processes = FakeProcessProbe()
        notifier = RecordingNotifier()
        AgentRuntime.secrets = keychain
        AgentRuntime.processes = processes
        AgentRuntime.notifier = notifier
        AgentRuntime.refresh = { _, _ in }
    }

    override func tearDownWithError() throws {
        for (key, value) in savedEnv {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        AgentRuntime.secrets = SecurityCLIStore()
        AgentRuntime.processes = SystemProcessProbe()
        AgentRuntime.notifier = SystemNotifier()
        try? FileManager.default.removeItem(at: root)
    }

    var home: URL { root }
    var claudeHome: URL { root.appendingPathComponent(".claude") }

    func writeJSONFile(_ url: URL, _ value: Any) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: value).write(to: url)
    }

    func credentials(_ token: String, tier: String = "default_claude_max_20x") -> String {
        "{\"claudeAiOauth\":{\"accessToken\":\"\(token)\",\"refreshToken\":\"r-\(token)\",\"rateLimitTier\":\"\(tier)\",\"subscriptionType\":\"max\"}}"
    }

    /// A Claude login in a home: its Keychain item and its profile.
    func signInClaude(_ home: URL, token: String, uuid: String, email: String, tier: String = "default_claude_max_20x") throws {
        try keychain.write(service: ClaudeLogin.service(for: home), account: "tester", value: credentials(token, tier: tier))
        let file = AccountState.claudeAccountFile(home)
        var config = obj(AccountState.readAny(file))
        config["oauthAccount"] = ["accountUuid": uuid, "emailAddress": email]
        try writeJSONFile(file, config)
    }

    func token(_ home: URL) -> String? { str(ClaudeLogin.oauth(home)["accessToken"]).isEmpty ? nil : str(ClaudeLogin.oauth(home)["accessToken"]) }

    func registryJSON(_ provider: String) -> JSONObject { readJSON(Paths.accountsDir.appendingPathComponent("\(provider).json")) }

    static func jwt(_ claims: JSONObject) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "e30.\(payload).sig"
    }

    func signInCodex(_ home: URL, account: String, email: String, plan: String = "pro") throws {
        let token = Self.jwt(["email": email, "https://api.openai.com/auth": ["chatgpt_plan_type": plan, "chatgpt_account_id": account]])
        try writeJSONFile(home.appendingPathComponent("auth.json"), ["tokens": ["id_token": token, "account_id": account]])
    }
}

final class AccountsKeychainTests: AccountsTestCase {
    /// Confirmed against Claude Code 2.1.337 with a stand-in `security`
    /// that logged the service it was asked for.
    func testServiceNamingMatchesClaudeCode() {
        XCTAssertEqual(ClaudeLogin.service(configDir: nil), "Claude Code-credentials")
        XCTAssertEqual(ClaudeLogin.service(configDir: "/private/tmp/claude-501/s/609020997660/scratchpad/h1"), "Claude Code-credentials-606bb5f0")
        XCTAssertEqual(ClaudeLogin.service(configDir: "/private/tmp/claude-501/s/609020997660/scratchpad/h1/"), "Claude Code-credentials-1708166f")
        XCTAssertEqual(ClaudeLogin.service(for: claudeHome), "Claude Code-credentials")
        XCTAssertEqual(ClaudeLogin.service(for: root.appendingPathComponent("x")), ClaudeLogin.service(configDir: root.appendingPathComponent("x").path))
    }

    func testReadFallsBackToCredentialsFile() throws {
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data(credentials("file-token").utf8).write(to: other.appendingPathComponent(".credentials.json"))
        XCTAssertEqual(token(other), "file-token")
        XCTAssertTrue(ClaudeLogin.read(other)!.fromFile)
    }

    func testSecurityQuoting() {
        XCTAssertEqual(SecurityCLIStore.quote("a\"b"), "\"a\\\"b\"")
        XCTAssertEqual(SecurityCLIStore.unhex(SecurityCLIStore.hex(Data("{\"x\":1}".utf8))), Data("{\"x\":1}".utf8))
    }
}

final class AccountsRegistryTests: AccountsTestCase {
    func testEmptyRegistryHasPrimary() {
        let registry = AccountState.load(.claude)
        XCTAssertEqual(registry.accounts.map(\.id), ["main"])
        XCTAssertTrue(registry.accounts[0].primary)
        XCTAssertEqual(registry.threshold, 95)
        XCTAssertEqual(registry.seated, "main")
        XCTAssertEqual(registry.find("primary")?.id, "main")
    }

    func testNormalizedClampsThresholdAndActive() throws {
        let r = AccountState.normalized(.codex, ["active": "gone", "threshold": "30", "accounts": [["id": "main", "primary": true], ["label": "no id"]]])
        XCTAssertEqual(r.threshold, 50)
        XCTAssertEqual(r.active, "main")
        XCTAssertEqual(r.accounts.count, 1)
        XCTAssertEqual(AccountState.normalized(.codex, ["threshold": 140]).threshold, 100)
        XCTAssertEqual(AccountState.normalized(.codex, ["threshold": "x"]).threshold, 95)
    }

    func testPlanLabel() {
        XCTAssertEqual(AccountState.planLabel(tier: "default_claude_max_5x", subscription: "max"), "Max 5x")
        XCTAssertEqual(AccountState.planLabel(tier: "", subscription: "pro"), "Pro")
        XCTAssertEqual(AccountState.planLabel(tier: "", subscription: ""), "")
    }

    func testRegisterClaudeMovesKeychainLoginWithHome() throws {
        try signInClaude(claudeHome, token: "t-main", uuid: "u-main", email: "me@example.com")
        let pending = try AccountState.begin(.claude, label: "Work", owner: 0)
        try signInClaude(pending, token: "t-work", uuid: "u-work", email: "work@example.com", tier: "default_claude_max_5x")
        let pendingService = ClaudeLogin.service(for: pending)
        // A shared dir links back to the primary home.
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: pending.appendingPathComponent("projects").path),
                       claudeHome.appendingPathComponent("projects").path)

        let entry = try AccountState.register(.claude, label: "Work", pending: pending)
        XCTAssertEqual(entry.id, "work")
        XCTAssertEqual(entry.plan, "Max 5x")
        let home = Paths.accountsDir.appendingPathComponent("claude/work")
        XCTAssertTrue(Paths.isDir(home))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertFalse(keychain.exists(service: pendingService, account: "tester"))
        XCTAssertEqual(token(home), "t-work")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(AccountState.loginReceipt).path))

        // The registry keeps Auth.swift's shape, and says where each login is.
        let json = registryJSON("claude")
        XCTAssertEqual(str(json["active"]), "main")
        let accounts = arr(json["accounts"]).compactMap { $0 as? JSONObject }
        XCTAssertEqual(accounts.map { str($0["id"]) }, ["main", "work"])
        XCTAssertEqual(str(accounts[0]["login"]), claudeHome.path)
        XCTAssertEqual(str(accounts[1]["login"]), home.path)
        XCTAssertEqual(Accounts.registered("claude").map { str($0["id"]) }, ["main", "work"])
    }

    func testRegisterRefusesSameAccountAndUnfinished() throws {
        try signInClaude(claudeHome, token: "t-main", uuid: "u-main", email: "me@example.com")
        let same = try AccountState.begin(.claude)
        try signInClaude(same, token: "t-again", uuid: "u-main", email: "me@example.com")
        XCTAssertThrowsError(try AccountState.register(.claude, label: "", pending: same)) { error in
            XCTAssertTrue("\(error)".contains("That's Main (me@example.com)"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: same.path))
        XCTAssertFalse(keychain.exists(service: ClaudeLogin.service(for: same), account: "tester"))

        let unfinished = try AccountState.begin(.claude)
        XCTAssertThrowsError(try AccountState.register(.claude, label: "", pending: unfinished))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unfinished.path))
    }

    func addClaudeWork() throws -> URL {
        try signInClaude(claudeHome, token: "t-main", uuid: "u-main", email: "me@example.com")
        try writeJSONFile(root.appendingPathComponent(".claude.json").deletingLastPathComponent().appendingPathComponent(".claude.json"),
                          ["oauthAccount": ["accountUuid": "u-main", "emailAddress": "me@example.com"], "theme": "dark", "mcpServers": ["x": [:]]])
        let pending = try AccountState.begin(.claude, label: "Work")
        try signInClaude(pending, token: "t-work", uuid: "u-work", email: "work@example.com")
        try AccountState.register(.claude, label: "Work", pending: pending)
        return Paths.accountsDir.appendingPathComponent("claude/work")
    }

    func testUseSeatsClaudeLoginInPrimaryHome() throws {
        let work = try addClaudeWork()
        // An overflow section travels with its item.
        try keychain.write(service: ClaudeLogin.service(for: work) + "-overflow-a", account: "tester", value: "sealed")

        let result = try AccountState.use(.claude, "work")
        XCTAssertEqual(result.previous.id, "main")
        XCTAssertTrue(result.followed.seated)
        XCTAssertTrue(result.followed.moved)
        XCTAssertEqual(token(claudeHome), "t-work")
        XCTAssertEqual(keychain.read(service: "Claude Code-credentials-overflow-a", account: "tester"), "sealed")
        XCTAssertNil(token(work), "a login is kept in one place")
        XCTAssertFalse(keychain.exists(service: ClaudeLogin.service(for: work) + "-overflow-a", account: "tester"))
        let parked = Paths.accountsDir.appendingPathComponent("claude/.primary")
        XCTAssertEqual(token(parked), "t-main")
        XCTAssertEqual(str(obj(readJSON(root.appendingPathComponent(".claude.json"))["oauthAccount"])["accountUuid"]), "u-work")
        // The parked primary carries the settings its account file had.
        XCTAssertEqual(str(readJSON(parked.appendingPathComponent(".claude.json"))["theme"]), "dark")
        let json = registryJSON("claude")
        XCTAssertEqual(str(json["seated"]), "work")
        XCTAssertEqual(str(json["active"]), "work")
        XCTAssertNil(AccountState.launchHome(.claude), "sessions start in ~/.claude, which holds the seated login")

        // And back.
        let back = try AccountState.use(.claude, "next")
        XCTAssertEqual(back.active.id, "main")
        XCTAssertEqual(token(claudeHome), "t-main")
        XCTAssertEqual(token(work), "t-work")
        XCTAssertNil(token(parked))
    }

    func testUseHeldBackBySessionInTargetHome() throws {
        let work = try addClaudeWork()
        processes.running = [RunningProcess(pid: 4242, args: ["claude"], env: ["CLAUDE_CONFIG_DIR": work.path])]
        let result = try AccountState.use(.claude, "work")
        XCTAssertFalse(result.followed.seated)
        XCTAssertEqual(result.followed.holders, [4242])
        XCTAssertEqual(result.followed.running, "Main")
        XCTAssertEqual(token(claudeHome), "t-main")
        XCTAssertEqual(AccountState.launchHome(.claude), work.path, "new sessions start in the account's own home")

        // Once the session quits, the alert run catches up.
        processes.running = []
        try AccountAlert.alert(.claude)
        XCTAssertEqual(token(claudeHome), "t-work")
        XCTAssertEqual(notifier.posted.first?.title, "Claude sessions now use Work")
    }

    func testSettleClearsCopyLeftByCutShortMove() throws {
        let work = try addClaudeWork()
        // ~/.claude got work's token, but the copy in work's home stayed.
        try keychain.write(service: "Claude Code-credentials", account: "tester", value: credentials("t-work"))
        try AccountState.refresh(.claude)
        XCTAssertEqual(str(registryJSON("claude")["seated"]), "work")
        XCTAssertNil(token(work))
        XCTAssertEqual(str(obj(readJSON(root.appendingPathComponent(".claude.json"))["oauthAccount"])["accountUuid"]), "u-work")
    }

    func testRemoveSeatedAccountHandsSessionsOn() throws {
        let work = try addClaudeWork()
        _ = try AccountState.use(.claude, "work")
        let removed = try AccountState.remove(.claude, "work")
        XCTAssertFalse(removed.last)
        XCTAssertEqual(token(claudeHome), "t-main")
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.path))
        XCTAssertEqual(keychain.services, ["Claude Code-credentials"])
        let json = registryJSON("claude")
        XCTAssertEqual(str(json["active"]), "main")
        XCTAssertEqual(str(json["seated"]), "main")
    }

    func testRemoveRefusesHomeInUse() throws {
        let work = try addClaudeWork()
        processes.running = [RunningProcess(pid: 7, args: ["claude"], env: ["CLAUDE_CONFIG_DIR": work.path + "/"])]
        XCTAssertThrowsError(try AccountState.remove(.claude, "work")) { XCTAssertTrue("\($0)".contains("Quit it first")) }
    }

    func testRemoveOnlyAccountSignsOut() throws {
        try signInClaude(claudeHome, token: "t-main", uuid: "u-main", email: "me@example.com")
        let removed = try AccountState.remove(.claude, "main")
        XCTAssertTrue(removed.last)
        XCTAssertNil(token(claudeHome))
        XCTAssertNil(readJSON(root.appendingPathComponent(".claude.json"))["oauthAccount"])
    }

    func testCodexAccountsAndPromote() throws {
        let primary = AccountState.primaryHome(.codex)
        try signInCodex(primary, account: "a-main", email: "me@example.com")
        let pending = try AccountState.begin(.codex, label: "Side")
        try signInCodex(pending, account: "a-side", email: "side@example.com", plan: "plus")
        let side = try AccountState.register(.codex, label: "Side", pending: pending)
        XCTAssertEqual(side.plan, "Plus")
        let result = try AccountState.use(.codex, "side")
        XCTAssertFalse(result.followed.seated)
        XCTAssertEqual(AccountState.launchHome(.codex), side.home)

        // Removing the primary promotes Side: its login moves into ~/.codex.
        let removed = try AccountState.remove(.codex, "primary")
        XCTAssertEqual(removed.account.id, "main")
        XCTAssertEqual(AccountState.identity(.codex, primary).accountId, "a-side")
        XCTAssertFalse(FileManager.default.fileExists(atPath: side.home))
        let registry = AccountState.load(.codex)
        XCTAssertEqual(registry.accounts.map(\.id), ["side"])
        XCTAssertTrue(registry.accounts[0].primary)
        XCTAssertNil(AccountState.launchHome(.codex))
    }

    func testCodexPromoteRefusedWhilePrimarySessionRuns() throws {
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        let pending = try AccountState.begin(.codex)
        try signInCodex(pending, account: "a-side", email: "side@example.com")
        try AccountState.register(.codex, label: "Side", pending: pending)
        processes.running = [RunningProcess(pid: 9, args: ["/opt/homebrew/bin/codex"], env: [:])]
        XCTAssertThrowsError(try AccountState.remove(.codex, "main"))
    }

    func testRenameFollowsActiveAndAvoidsReserved() throws {
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        let pending = try AccountState.begin(.codex)
        try signInCodex(pending, account: "a-side", email: "side@example.com")
        try AccountState.register(.codex, label: "", pending: pending)
        XCTAssertEqual(AccountState.load(.codex).accounts.map(\.id), ["main", "side"], "label falls back to the email's name")
        _ = try AccountState.use(.codex, "side")
        let renamed = try AccountState.rename(.codex, "side", "Next")
        XCTAssertEqual(renamed.id, "next-2")
        XCTAssertEqual(AccountState.load(.codex).active, "next-2")
        XCTAssertThrowsError(try AccountState.rename(.codex, "nobody", "X"))
        XCTAssertThrowsError(try AccountState.rename(.codex, "main", "  "))
    }

    func testRecoverPendingLoginWhoseOwnerDied() throws {
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        processes.stamps[555] = "100.0"
        let pending = try AccountState.begin(.codex, label: "Later", owner: 555)
        try signInCodex(pending, account: "a-later", email: "later@example.com")
        XCTAssertTrue(AccountState.recover(.codex).isEmpty, "a live sign-in is never recovered")
        processes.stamps[555] = nil
        XCTAssertEqual(AccountState.recover(.codex).map(\.id), ["later"])
    }

    func testThreshold() throws {
        XCTAssertEqual(try AccountState.setThreshold(.grok, "42"), 50)
        XCTAssertEqual(AccountState.load(.grok).threshold, 50)
        XCTAssertThrowsError(try AccountState.setThreshold(.grok, "lots"))
    }

    func testGrokIdentity() throws {
        let grok = AccountState.primaryHome(.grok)
        try writeJSONFile(grok.appendingPathComponent("auth.json"), ["https://auth.x.ai": ["user_id": "g1", "email": "g@example.com"]])
        let payload = String(data: try JSONSerialization.data(withJSONObject: ["settings": ["subscription_tier_display": "SuperGrok"]]), encoding: .utf8)!
        try writeJSONFile(grok.appendingPathComponent("settings_cache.json"), ["payload": payload])
        XCTAssertEqual(AccountState.identity(.grok, grok), AccountIdentity(accountId: "g1", email: "g@example.com", org: "", plan: "SuperGrok"))
    }
}

final class AccountsAlertTests: AccountsTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func iso(_ offset: TimeInterval) -> String {
        let f = ISO8601DateFormatter()
        return f.string(from: now.addingTimeInterval(offset))
    }

    func registry(active: String = "a", held: String = "", alert: String = "") -> AccountRegistry {
        let r = AccountState.normalized(.codex, ["active": active, "held": held, "alert": alert, "threshold": 90,
                                                 "accounts": [["id": "a", "primary": true], ["id": "b"], ["id": "c"]]])
        return r
    }

    func limits(_ percent: Double, resets: TimeInterval = 3600) -> [JSONObject] { [["percent": percent, "resetsAt": iso(resets)]] }

    func testNotifyOffersAccountWithMostRoom() {
        let d = AccountAlert.decide(registry(), usage: ["a": limits(0.95), "b": limits(0.5), "c": limits(0.2)], now: now)
        XCTAssertEqual(d, .notify(alert: "notify:a:c", from: "a", to: "c", fromPeak: 95, toPeak: 20))
        XCTAssertNil(AccountAlert.decide(registry(alert: "notify:a:c"), usage: ["a": limits(0.95), "b": limits(0.5), "c": limits(0.2)], now: now))
    }

    func testFreshBeatsStaleButRoomComesFirst() {
        let usage: [String: Any] = ["a": limits(0.95), "b": limits(0.3), "c": limits(0.2)]
        XCTAssertEqual(AccountAlert.decide(registry(), usage: usage, now: now, stale: ["c"]),
                       .notify(alert: "notify:a:b", from: "a", to: "b", fromPeak: 95, toPeak: 30))
        // Within 15 points of the threshold is near the limit however fresh.
        let near: [String: Any] = ["a": limits(0.95), "b": limits(0.8), "c": limits(0.4)]
        XCTAssertEqual(AccountAlert.decide(registry(), usage: near, now: now, stale: ["c"]),
                       .notify(alert: "notify:a:c", from: "a", to: "c", fromPeak: 95, toPeak: 40))
    }

    /// Parsed from disk, a whole 1 or 0 is an NSNumber that also casts to
    /// Bool; it is still a percent, not an unknown.
    func testParsedWholePercentsAreKnown() throws {
        func parsed(_ percent: String) throws -> Any {
            try JSONSerialization.jsonObject(with: Data("[{\"percent\": \(percent), \"resetsAt\": \"\(iso(3600))\"}]".utf8))
        }
        XCTAssertEqual(AccountAlert.peak(try parsed("1"), now), 100)
        XCTAssertEqual(AccountAlert.peak(try parsed("0"), now), 0)
        XCTAssertEqual(AccountAlert.decide(registry(), usage: ["a": try parsed("1"), "b": try parsed("0.5"), "c": try parsed("0")], now: now),
                       .notify(alert: "notify:a:c", from: "a", to: "c", fromPeak: 100, toPeak: 0))
        XCTAssertNil(AccountAlert.peak(try parsed("true"), now))
    }

    func testResetWindowCountsAsEmpty() {
        XCTAssertEqual(AccountAlert.peak(limits(0.99, resets: -60), now), 0)
        XCTAssertNil(AccountAlert.peak([], now))
        XCTAssertNil(AccountAlert.decide(registry(), usage: ["a": limits(0.99, resets: -60)], now: now))
    }

    func testHeldAccountSaysNothingUntilFreshlyUnder() {
        XCTAssertNil(AccountAlert.decide(registry(held: "a"), usage: ["a": limits(0.95), "b": limits(0.1)], now: now))
        XCTAssertEqual(AccountAlert.decide(registry(held: "a"), usage: ["a": limits(0.5)], now: now), .clear(release: true))
        XCTAssertNil(AccountAlert.decide(registry(held: "a"), usage: ["a": limits(0.5)], now: now, stale: ["a"]))
    }

    func testExhaustedOnlyWhenEveryAccountKnown() {
        let all: [String: Any] = ["a": limits(0.95, resets: 7200), "b": limits(0.99, resets: 600), "c": limits(0.91, resets: 3600)]
        XCTAssertEqual(AccountAlert.decide(registry(), usage: all, now: now),
                       .exhausted(alert: "exhausted:a", from: "a", fromPeak: 95, soonest: now.addingTimeInterval(600), soonestAccount: "b"))
        var partial = all
        partial.removeValue(forKey: "c")
        XCTAssertNil(AccountAlert.decide(registry(), usage: partial, now: now))
    }

    func testDuration() {
        XCTAssertEqual(AccountAlert.duration(30), "1m")
        XCTAssertEqual(AccountAlert.duration(3 * 3600 + 120), "3h 2m")
        XCTAssertEqual(AccountAlert.duration(50 * 3600), "2d 2h")
    }

    func testAlertPostsOnceFromUsageRecord() throws {
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        let pending = try AccountState.begin(.codex)
        try signInCodex(pending, account: "a-side", email: "side@example.com")
        try AccountState.register(.codex, label: "Side", pending: pending)
        let soon = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        try writeJSONFile(Paths.appSupport.appendingPathComponent("usage/codex.json"), ["accounts": [
            ["id": "main", "limits": [["percent": 0.97, "resetsAt": soon]]],
            ["id": "side", "limits": [["percent": 0.1, "resetsAt": soon]]],
        ]])
        try AccountAlert.alert(.codex)
        try AccountAlert.alert(.codex)
        XCTAssertEqual(notifier.posted.count, 1)
        XCTAssertEqual(notifier.posted[0].title, "Main is at 97% of a Codex limit")
        XCTAssertEqual(notifier.posted[0].action ?? [], ["agentbar", "account", "use", "codex", "side"])
        XCTAssertEqual(str(registryJSON("codex")["alert"]), "notify:main:side")
    }
}

final class AccountsCommandsTests: AccountsTestCase {
    /// Fake CLIs on PATH, so "installed" checks see them.
    func installFakes(_ names: [String]) throws {
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in names {
            let file = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            chmod(file.path, 0o755)
        }
        savedEnv["PATH"] = savedEnv["PATH"] ?? ProcessInfo.processInfo.environment["PATH"]
        setenv("PATH", bin.path + ":/usr/bin:/bin", 1)
    }

    func testLaunchCommands() throws {
        XCTAssertEqual(try Launch.command("claude", prompt: "hi"), ["claude", "--permission-mode", "auto", "--", "hi"])
        XCTAssertEqual(try Launch.command("codex", prompt: nil), ["codex", "--approve-for-me"])
        XCTAssertEqual(try Launch.command("cursor-agent", prompt: "update"), ["cursor-agent", "--yolo", "--trust", "agent", "--", "update"])
        XCTAssertEqual(try Launch.command("kimi", prompt: "x"), ["kimi", "--prompt", "x"])
        XCTAssertEqual(try Launch.command("agy", prompt: "x"), ["agy", "--dangerously-skip-permissions", "--prompt-interactive", "x"])
        XCTAssertEqual(try Launch.command("opencode", prompt: ""), ["opencode", "--auto"])
        XCTAssertThrowsError(try Launch.command("nope", prompt: nil))
    }

    func testPickModel() {
        let listed = ["accounts/fireworks/models/deepseek-v4p1-flash", "accounts/fireworks/models/kimi-k2"]
        XCTAssertEqual(Launch.pickModel(listed: listed, last: "accounts/fireworks/models/kimi-k2", used: ["deepseek-v4.1-flash"]), listed[1])
        XCTAssertEqual(Launch.pickModel(listed: listed, last: "gone", used: ["deepseek-v4.1-flash"]), listed[0])
        XCTAssertEqual(Launch.pickModel(listed: listed, last: nil, used: ["other"]), listed[0])
        XCTAssertNil(Launch.pickModel(listed: [], last: nil, used: []))
        XCTAssertEqual(Launch.usedModels(["modelUsage": ["a": ["input": 1, "output": 1], "b": ["input": 10]]]), ["b", "a"])
    }

    func testPlanCarriesAccountHome() throws {
        try installFakes(["codex", "claude"])
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        let pending = try AccountState.begin(.codex)
        try signInCodex(pending, account: "a-side", email: "side@example.com")
        let side = try AccountState.register(.codex, label: "Side", pending: pending)
        _ = try AccountState.use(.codex, "side")
        let plan = try Launch.plan(LaunchRequest(agent: "codex", prompt: "go"))
        XCTAssertEqual(plan.argv, ["/usr/bin/env", "-u", "CODEX_HOME", "CODEX_HOME=\(side.home)", "codex", "--approve-for-me", "--", "go"])
        XCTAssertEqual(plan.cwd.path, root.path)
        let script = Launch.script(plan)
        XCTAssertTrue(script.contains("exec '/usr/bin/env' '-u' 'CODEX_HOME'"))
        XCTAssertTrue(script.hasPrefix("#!/bin/zsh -l\n"))
        XCTAssertEqual(Launch.shellQuote("it's"), "'it'\\''s'")
    }

    func testTerminalChoice() {
        XCTAssertEqual(Launch.terminal(setting: "iTerm2"), .iterm)
        XCTAssertEqual(Launch.terminal(setting: "Terminal"), .terminal)
        XCTAssertEqual(Launch.terminal(setting: "WezTerm"), .other("WezTerm"))
    }

    func testDefaultAgentSelect() throws {
        try installFakes(["opencode", "claude", "codex"])
        XCTAssertNil(DefaultAgent.current)
        XCTAssertEqual(try DefaultAgent.select("openrouter"), "opencode", "a pay-as-you-go provider chooses OpenCode")
        XCTAssertEqual(DefaultAgent.current, "opencode")
        XCTAssertEqual(readJSON(root.appendingPathComponent("config/default-agent.json"))["agent"] as? String, "opencode")
        DefaultAgent.setIfUnset("claude")
        XCTAssertEqual(DefaultAgent.current, "opencode")
        XCTAssertThrowsError(try DefaultAgent.select("grok"), "not installed")
        XCTAssertThrowsError(try DefaultAgent.select("ollama"))

        // Starring an account also switches to it.
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        let pending = try AccountState.begin(.codex)
        try signInCodex(pending, account: "a-side", email: "side@example.com")
        try AccountState.register(.codex, label: "Side", pending: pending)
        XCTAssertEqual(try DefaultAgent.select("codex:side"), "codex")
        XCTAssertEqual(AccountState.load(.codex).active, "side")
    }

    func testMakeFolderAndKinds() throws {
        XCTAssertEqual(Make.Kind(argument: "theme"), .web)
        XCTAssertEqual(Make.Kind(argument: "plugin"), .plugin)
        XCTAssertNil(Make.Kind(argument: "poem"))
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try Make.folder(.game, date: day)
        let second = try Make.folder(.game, date: day)
        XCTAssertEqual(first.deletingLastPathComponent().path, root.appendingPathComponent("Developer/agentbar-make").path)
        XCTAssertEqual(second.lastPathComponent, first.lastPathComponent + "-2")
        XCTAssertThrowsError(try Make.run(.app, open: false), "no default agent")

        try installFakes(["claude"])
        try DefaultAgent.set("claude")
        let plan = try Make.run(.plugin, open: false)
        XCTAssertTrue(plan.cwd.lastPathComponent.hasPrefix("plugin-"))
        XCTAssertEqual(plan.argv.last, Make.Kind.plugin.prompt)
    }

    func testCheckLinesAndKeyVerdict() throws {
        XCTAssertEqual(AccountAdd.checkLines().prefix(3), ["claude first", "codex first", "grok first"])
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        XCTAssertTrue(AccountAdd.checkLines().contains("codex additional"))
        XCTAssertEqual(AccountAdd.keyVerdict(provider: "zai", status: ""), .accepted)
        XCTAssertEqual(AccountAdd.keyVerdict(provider: "zai", status: "Sign-in expired"), .refused)
        XCTAssertEqual(AccountAdd.keyVerdict(provider: "openrouter", status: "Balance unavailable"), .accepted)
        XCTAssertEqual(AccountAdd.keyVerdict(provider: "zai", status: "Balance unavailable"), .unchecked)
        XCTAssertEqual(AccountAdd.keyVerdict(provider: "zai", status: nil), .unchecked)
        XCTAssertEqual(AccountAdd.provider("gemini")?.id, "agy")
        XCTAssertEqual(AccountAdd.provider("openrouter")?.keyProvider, "openrouter")
        XCTAssertNil(AccountAdd.provider("ollama"))
    }

    func testKeyLoginSavesInOpenCodeThroughStdin() throws {
        try installFakes(["opencode"])
        var calls: [(String, [String], Data?)] = []
        AgentRuntime.run = { program, args, input, _ in
            calls.append((program, args, input))
            return Shell.Result(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
        }
        defer { AgentRuntime.run = { p, a, i, e in Shell.run(p, a, input: i, timeout: 120, env: e) } }
        AccountAdd.keyCheck = { provider, key in provider == "zai" && key == "sk-good" ? "" : "Sign-in expired" }
        defer { AccountAdd.keyCheck = { _, _ in nil } }
        var lines: [String] = []
        let refused = AccountAddRun(provider: AccountAdd.provider("zai")!, events: true, output: { lines.append($0) })
        XCTAssertThrowsError(try refused.keyLogin("zai", key: "sk-bad"))
        XCTAssertEqual(lines.last, "@@agentbar error Z.ai didn't accept that key.")
        XCTAssertTrue(calls.isEmpty)

        try AccountAddRun(provider: AccountAdd.provider("zai")!, events: true, output: { lines.append($0) }).keyLogin("zai", key: "sk-good")
        XCTAssertEqual(calls.map { Array($0.1.prefix(2)) }, [["auth", "import"], ["auth", "switch"]])
        XCTAssertFalse(calls.flatMap(\.1).contains("sk-good"), "the key never goes on a command line")
        XCTAssertTrue(String(decoding: calls[0].2 ?? Data(), as: UTF8.self).contains("sk-good"))
    }

    func testRemoveGeminiAndKeyProvider() throws {
        try keychain.write(service: "gemini", account: "antigravity", value: "secret")
        let token = root.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
        try writeJSONFile(token, ["x": 1])
        XCTAssertEqual(try AccountRemove.run("gemini", account: nil, interactive: false, selfPath: "agentbar"), "Forgot Gemini.")
        XCTAssertFalse(keychain.exists(service: "gemini", account: "antigravity"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: token.path))
        XCTAssertTrue(Settings.load().hidden.contains("agy"))

        var logouts: [[String]] = []
        AgentRuntime.run = { _, args, _, _ in
            if args == ["auth", "export"] {
                let export = #"[{"id":"k1","integrationID":"zai","value":{"key":"s"}},{"id":"k2","integrationID":"openrouter"},{"id":"k3","integrationID":"zhipuai"}]"#
                return Shell.Result(status: 0, stdout: Data(export.utf8), stderr: Data(), timedOut: false)
            }
            logouts.append(args)
            return Shell.Result(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
        }
        defer { AgentRuntime.run = { p, a, i, e in Shell.run(p, a, input: i, timeout: 120, env: e) } }
        try AccountRemove.run("zai", account: nil, interactive: false, selfPath: "agentbar")
        XCTAssertEqual(logouts, [["auth", "logout", "zai", "k1"], ["auth", "logout", "zhipuai", "k3"]])
        XCTAssertTrue(Settings.load().hidden.contains("zai"))
    }

    func testRemoveOneOfSeveralAccountsKeepsAgentShown() throws {
        try signInCodex(AccountState.primaryHome(.codex), account: "a-main", email: "me@example.com")
        let pending = try AccountState.begin(.codex)
        try signInCodex(pending, account: "a-side", email: "side@example.com")
        try AccountState.register(.codex, label: "Side", pending: pending)
        XCTAssertEqual(try AccountRemove.run("codex", account: "side", interactive: false, selfPath: "agentbar"), "Forgot Side.")
        XCTAssertFalse(Settings.load().hidden.contains("codex"))
    }
}
