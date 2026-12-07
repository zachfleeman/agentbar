import Foundation
import AgentBarCore

// Collect Codex usage into one display-ready record.
//
// Local stats come from native Codex CLI session files, pi/omp sessions that
// ran through openai-codex, and opencode sessions that ran on an OpenAI
// provider; rate limits and the plan come from the Codex app-server RPC.

public struct CodexCollector: Collector {
    public let id = "codex"
    public let name = "Codex"
    public init() {}

    static let authHelp = "Run `codex login` to authenticate."
    static let apiKeyHelp = "Signed in with an API key, which has no plan limits."

    /// What a dead app-server's stderr says when it never reached OpenAI at
    /// all, rather than being turned away by it.
    static let transportErrors = [
        "error sending request", "dns error", "failed to lookup address", "connection refused",
        "connection reset", "network is unreachable", "timed out",
    ]

    static func modelName(_ raw: String?) -> String {
        let value = raw ?? ""
        return value.isEmpty ? "codex" : value
    }

    // MARK: - Finding codex

    static var miseShimsDir: String {
        let env = ProcessInfo.processInfo.environment
        let data = env["MISE_DATA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? Paths.xdgDataHome.appendingPathComponent("mise").path
        return (data as NSString).appendingPathComponent("shims")
    }

    /// A launcher that installs the tool it wraps when run: mise's shims exec
    /// `mise x`, and some installers write a regular file whose first
    /// step is `mise use -g`. A shim is a symlink to the mise binary itself, so
    /// the symlink check comes after the shim checks: a symlink elsewhere is
    /// the user's own binary.
    static func isLazyLauncher(_ path: String) -> Bool {
        let dir = ((path as NSString).standardizingPath as NSString).deletingLastPathComponent
        if dir == (miseShimsDir as NSString).standardizingPath { return true }
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil {
            guard let mise = Shell.which("mise") else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == URL(fileURLWithPath: mise).resolvingSymlinksInPath().path
        }
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        return head.range(of: Data("mise use".utf8)) != nil || head.range(of: Data("mise x ".utf8)) != nil
    }

    static func findBinary() -> String? {
        for dir in Shell.searchPath {
            let candidate = (dir as NSString).appendingPathComponent("codex")
            if Paths.isFile(URL(fileURLWithPath: candidate)), FileManager.default.isExecutableFile(atPath: candidate),
               !isLazyLauncher(candidate) {
                return candidate
            }
        }
        // `mise which` only prints a binary that is already installed, so it is
        // the safe way to resolve a codex managed by mise without running the
        // launcher. It can resolve `latest` over the network; the probe stays
        // offline.
        if Shell.which("mise") != nil {
            var env = Shell.environment
            env["MISE_OFFLINE"] = "1"
            if let out = Shell.run("mise", ["which", "codex"], timeout: 10, env: env), out.status == 0 {
                let resolved = out.out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !resolved.isEmpty, Paths.isFile(URL(fileURLWithPath: resolved)), !isLazyLauncher(resolved) { return resolved }
            }
        }
        return nil
    }

    // MARK: - Local stats

    /// pi and omp sessions that ran through openai-codex, by provider or by the
    /// Responses API pi drives for it.
    static let piPattern = #""provider"\s*:\s*"openai-codex"|"api"\s*:\s*"openai-codex"#

    static func scanSources() -> [String] {
        [Paths.home.path, Codex.home.path, OpenCode.db.path] + Pi.sessionRoots().map(\.path)
    }

    /// Every source folds into one run's totals. A forced scan (no reuse at
    /// all) reads every session file again.
    static func runLocalScans(_ maxAge: Double) -> (JSONObject, Bool) {
        let stats = Stats()
        let (piRows, piComplete) = Pi.scan(pattern: piPattern) { provider, _, entry in
            provider == "openai-codex" || str(entry["api"]).hasPrefix("openai-codex")
        }
        for row in piRows { stats.addRow(row, model: modelName(row.model)) }
        // Codex CLI fronts any OpenAI-compatible backend, but only rollouts on
        // the built-in provider (and ones from before Codex recorded one) are
        // this subscription's, less the models openai_base_url sends to
        // another collector (Codex.routed's "codex" read).
        let (codexRows, codexComplete) = Codex.routed(owner: "codex", reuse: maxAge > 0)
        for row in codexRows { stats.addRow(row) }
        // A subscription burned entirely through opencode leaves no native
        // session files. Exact match: opencode provider ids are free-form, and
        // a custom "openai-local" gateway is not this subscription. The
        // closing quote makes the database's prefilter match the whole id.
        let (ocRows, ocComplete) = OpenCode.scan(providers: ["openai\""]) { provider, _, _ in provider == "openai" }
        for row in ocRows {
            var model = Substring(row.model)
            while model.hasSuffix("/") { model = model.dropLast() }
            stats.addRow(row, model: modelName(model.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init)))
        }
        return (stats.snapshot(), piComplete && codexComplete && ocComplete)
    }

    static func localStats(_ maxAge: Double) -> JSONObject {
        // The route config can change who bills a rollout without it changing.
        cachedScan("codex", sources: scanSources(), maxAge: maxAge, match: Codex.scanMatch()) { runLocalScans(maxAge) }.stats
    }

    // MARK: - Limits: parsing the app-server's answer

    /// One rate window, or nil for one that says nothing.
    static func limitWindow(_ window: Any?) -> (entry: JSONObject, minutes: Int)? {
        guard let w = window as? JSONObject else { return nil }
        let raw = w["usedPercent"]
        // A percentage that isn't one (NaN, infinite, a boolean) says nothing.
        if isJSONBool(raw) { return nil }
        let used: Double
        if let n = jsonNumber(raw) { used = n }
        else if let s = raw as? String, let n = Double(s.trimmingCharacters(in: .whitespaces)) { used = n }
        else { return nil }
        guard used.isFinite else { return nil }
        let mins = number(w["windowDurationMins"])
        let label: String
        if mins == 10080 { label = "Weekly (7-day)" }
        else if mins > 0 && mins % 60 == 0 { label = "\(mins / 60)h window" }
        else if mins > 0 { label = "\(mins)m window" }
        else { label = "Limit" }
        return (["label": label, "percent": max(0.0, min(1.0, used / 100.0)), "resetsAt": resetISO(w["resetsAt"])], mins)
    }

    static func resetISO(_ value: Any?) -> String {
        let reset = number(value)
        guard reset > 0, reset < 253_402_300_800 else { return "" }
        return ISOTime.string(Date(timeIntervalSince1970: Double(reset)))
    }

    /// The panel reads a window from its title, and a model's own allowance
    /// titled "<model> Session" or "<model> Weekly" sits beside the general
    /// window of the same span rather than as a row of its own.
    static func windowTitle(_ minutes: Int) -> String {
        if minutes >= 28 * 24 * 60 { return "Monthly" }
        if minutes >= 24 * 60 { return "Weekly" }
        if minutes > 0 { return "Session" }
        return ""
    }

    /// New app-servers return every metered bucket; rateLimits is only the
    /// backward-compatible single-bucket view. Never count both views.
    static func rateLimitBuckets(_ result: JSONObject) -> [(String, JSONObject)] {
        if let buckets = result["rateLimitsByLimitId"] as? JSONObject {
            let entries = buckets.compactMap { key, value in (value as? JSONObject).map { (key, $0) } }
            if !entries.isEmpty {
                // Keep the subscription's general limits and plan ahead of model
                // limits (a stable sort, as upstream's, by the server's order;
                // JSON objects carry none here, so ties go by id).
                return entries.sorted { a, b in
                    let ka = a.0 != "codex", kb = b.0 != "codex"
                    return ka != kb ? !ka : a.0 < b.0
                }
            }
        }
        if let legacy = result["rateLimits"] as? JSONObject { return [("codex", legacy)] }
        return []
    }

    static func bucketLimits(_ buckets: [(String, JSONObject)]) -> [JSONObject] {
        var limits: [JSONObject] = []
        for (limitID, bucket) in buckets {
            // The general bucket's windows are the plain ones. Any other bucket
            // is a model's own allowance, named the way the app-server names it.
            let general = limitID == "codex" || (buckets.count == 1 && !truthyValue(bucket["limitName"]))
            let name = (truthyValue(bucket["limitName"]) ? str(bucket["limitName"]) : limitID).trimmingCharacters(in: .whitespacesAndNewlines)
            for window in [bucket["primary"], bucket["secondary"]] {
                guard var (entry, minutes) = limitWindow(window) else { continue }
                if !general {
                    let span = windowTitle(minutes)
                    entry["title"] = span.isEmpty ? name : "\(name) \(span)"
                }
                limits.append(entry)
            }
        }
        return limits
    }

    static func truthyValue(_ v: Any?) -> Bool {
        switch v {
        case nil, is NSNull: return false
        case let s as String: return !s.isEmpty
        case let n as NSNumber: return n.doubleValue != 0
        case let a as [Any]: return !a.isEmpty
        case let d as JSONObject: return !d.isEmpty
        default: return true
        }
    }

    /// A boolean, NaN or infinity is no amount.
    static func finiteNumber(_ value: Any?) -> Double? {
        if value == nil || value is NSNull || isJSONBool(value) { return nil }
        if let n = jsonNumber(value) { return n.isFinite ? n : nil }
        if let s = value as? String, let n = Double(s.trimmingCharacters(in: .whitespaces)) { return n.isFinite ? n : nil }
        return nil
    }

    /// A spend cap can be returned without any rate windows, as observed on a
    /// Business seat. Its snapshot gives a reset time but no period, so no
    /// frequency is inferred from the plan or date, and the meter is titled
    /// for what it is. The amounts give the share; remainingPercent only has
    /// whole-percent precision, so it stands in only for a cap of zero.
    static func spendLimit(_ snapshot: Any?) -> JSONObject? {
        guard let s = snapshot as? JSONObject else { return nil }
        let share: Double
        if let cap = finiteNumber(s["limit"]), cap > 0, let used = finiteNumber(s["used"]) {
            share = used / cap
        } else {
            guard let remaining = finiteNumber(s["remainingPercent"]) else { return nil }
            share = 1 - remaining / 100
        }
        return ["label": "Spend limit", "percent": max(0.0, min(1.0, share)), "resetsAt": resetISO(s["resetsAt"]), "title": "Spend limit"]
    }

    /// The cap is the account's, so it is read once: from the general bucket
    /// ahead of a model's, and from the backward-compatible view when no
    /// bucket has it.
    static func individualSpendLimit(_ buckets: [(String, JSONObject)], _ result: JSONObject) -> JSONObject? {
        let legacy = result["rateLimits"] as? JSONObject ?? [:]
        for bucket in buckets.map(\.1) + [legacy] {
            if let cap = bucket["individualLimit"] as? JSONObject { return spendLimit(cap) }
        }
        return nil
    }

    /// The plans as Codex's own /status names them (SubscriptionDisplay::Status
    /// in Codex 0.163's TUI), keyed by the wire planType: "pro" is the 200
    /// plan, and a "team" workspace is what Codex sells as Business.
    static let planNames: [String: String] = [
        "free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro 200", "prolite": "Pro 100", "promax": "Pro 500",
        "team": "Business", "self_serve_business_usage_based": "Business", "self_serve_business_prolite": "Business Premium",
        "business": "Enterprise", "enterprise_cbp_automation": "Enterprise (Automation)", "enterprise_cbp_usage_based": "Enterprise",
        "ent26": "Enterprise", "enterprise": "Enterprise", "edu": "Edu", "edu_plus": "Edu Plus", "edu_pro": "Edu Pro",
    ]

    /// A plan newer than this table keeps its wire name, made readable.
    static func planName(_ plan: String) -> String { planNames[plan] ?? plan.replacingOccurrences(of: "_", with: " ") }

    /// Credits are an extra: a malformed field loses them, never the limits.
    /// OpenAI hands out free "full reset" credits that wipe the rate limits on
    /// demand and lapse after a month.
    static func resetCredits(_ result: JSONObject) -> JSONObject? {
        guard let granted = obj(result["rateLimitResetCredits"])["credits"] as? [Any] else { return nil }
        let available = granted.compactMap { $0 as? JSONObject }.filter { $0["status"] as? String == "available" }
        if available.isEmpty { return nil }
        let expiries = available.map { number($0["expiresAt"]) }.filter { $0 > 0 }
        return ["available": available.count, "nextExpiresAt": expiries.min().map { resetISO($0) } ?? ""]
    }

    /// What one probe answered: limits, plan, status, help, and whether it
    /// was a good answer (`ok`) or a network that isn't up yet (`transport`).
    struct Probe {
        var limits: [JSONObject] = []
        var tierLabel = ""
        var usageStatusText = ""
        var authHelpText = CodexCollector.authHelp
        var resetCredits: JSONObject?
        var ok = false
        var transport = false
    }

    /// The account/rateLimits/read reply, read into a probe. `accountPlan`
    /// asks account/read for the plan when the limits name none.
    static func parseRateLimits(_ message: JSONObject, accountPlan: () -> String = { "" }) -> Probe {
        var probe = Probe()
        // A home nobody is signed in to answers with an error rather than
        // limits. Say so the same way the Claude collector does, so the panel
        // offers to sign that account in again.
        if let error = message["error"] as? JSONObject {
            let text = truthyValue(error["message"]) ? str(error["message"]) : ""
            if text.lowercased().contains("auth") {
                probe.usageStatusText = Status.waitingForAuth
                probe.authHelpText = authHelp
            } else {
                probe.usageStatusText = Status.limitsUnavailable("Codex")
                probe.authHelpText = text
            }
            return probe
        }
        let result = message["result"] as? JSONObject ?? [:]
        let buckets = rateLimitBuckets(result)
        // An answer with neither view of the limits isn't a plan without any;
        // it fails like any other probe, so the last good windows stand, stale.
        if buckets.isEmpty {
            probe.usageStatusText = Status.limitsUnavailable("Codex")
            probe.authHelpText = "Codex's app-server answered without its rate limits."
            return probe
        }
        probe.authHelpText = ""
        var plan = buckets.lazy.map { $0.1["planType"] }.first(where: truthyValue).map(str) ?? ""
        if plan.isEmpty, let legacy = result["rateLimits"] as? JSONObject, truthyValue(legacy["planType"]) { plan = str(legacy["planType"]) }
        // The limits name the plan themselves. account/read is only a fallback
        // for when they don't, and never a reason to lose them.
        if plan.isEmpty { plan = accountPlan() }
        probe.tierLabel = planName(plan)
        probe.limits = bucketLimits(buckets)
        if let spend = individualSpendLimit(buckets, result) { probe.limits.append(spend) }
        probe.resetCredits = resetCredits(result)
        probe.ok = true
        return probe
    }

    /// The plan account/read names.
    static func accountPlan(_ message: JSONObject?) -> String {
        let account = obj(obj(message?["result"])["account"])
        if truthyValue(account["planType"]) { return str(account["planType"]) }
        return truthyValue(account["type"]) ? str(account["type"]) : ""
    }

    // MARK: - Sign-in

    /// The credentials store config.toml names, or nil when the config can't
    /// be read (`fileStore` then says what upstream's except branch returns).
    static func fileStore(_ home: URL) -> Bool? {
        guard let config = Codex.loadConfig(home.appendingPathComponent("config.toml")) else { return nil }
        let store = config["cli_auth_credentials_store"]
        return (truthyValue(store) ? str(store) : "file") == "file"
    }

    static func accessToken(_ env: [String: String]) -> String? {
        guard let t = env["CODEX_ACCESS_TOKEN"], !t.isEmpty else { return nil }
        return t
    }

    /// Keyring and auto stores keep credentials outside auth.json, so only the
    /// file store can be known to be empty without asking Codex.
    static func hasCredentials(_ home: URL, _ env: [String: String]) -> Bool {
        if accessToken(env) != nil { return true }
        // A config this can't read may still name another store; let Codex say.
        guard let file = fileStore(home), file else { return true }
        return Paths.isFile(home.appendingPathComponent("auth.json"))
    }

    /// An API key in auth.json signs Codex in to the API, which bills by the
    /// token and has no plan limits: account/rateLimits/read only says it
    /// wants ChatGPT. Codex reads auth_mode first, else any API key, ChatGPT
    /// tokens beside it or not, as an older login wrote them both.
    static func apiKeyLogin(_ home: URL, _ env: [String: String]) -> Bool {
        if accessToken(env) != nil { return false }
        guard fileStore(home) == true else { return false }
        guard let data = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let auth = parseJSON(data) as? JSONObject else { return false }
        if let mode = auth["auth_mode"], !(mode is NSNull) { return mode as? String == "apikey" }
        return truthyValue(auth["OPENAI_API_KEY"])
    }

    static func authTokens(_ home: URL) -> JSONObject? {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let auth = parseJSON(data) as? JSONObject else { return nil }
        return auth["tokens"] as? JSONObject
    }

    /// Who a home's probe answers for, or "" when only Codex could say:
    /// keyring and auto stores keep the login out of auth.json. account_id
    /// names the workspace, whose members each have their own limits, so the
    /// user comes from the ID token's claims, read as Codex reads them.
    static func signedInIdentity(_ home: URL, primary: Bool = true) -> String {
        if primary, let token = accessToken(ProcessInfo.processInfo.environment) {
            return "token:" + sha1Hex(token, prefix: 40)
        }
        guard fileStore(home) == true, let tokens = authTokens(home) else { return "" }
        let claims = obj(JWT.claims(tokens["id_token"] as? String)["https://api.openai.com/auth"])
        let workspace = truthyValue(tokens["account_id"]) ? str(tokens["account_id"]) : ""
        let userValue = truthyValue(claims["chatgpt_user_id"]) ? claims["chatgpt_user_id"] : claims["user_id"]
        let user = truthyValue(userValue) ? str(userValue) : ""
        return !workspace.isEmpty && !user.isEmpty ? "\(workspace)\n\(user)" : ""
    }

    static func signedInEmail(_ home: URL, primary: Bool = true) -> String {
        if primary && accessToken(ProcessInfo.processInfo.environment) != nil { return "" }
        guard fileStore(home) == true, let tokens = authTokens(home) else { return "" }
        let email = JWT.claims(tokens["id_token"] as? String)["email"]
        return truthyValue(email) ? str(email) : ""
    }

    /// The environment a home's app-server runs in. CODEX_ACCESS_TOKEN signs
    /// in the primary home alone: handed to every registered home, it would
    /// make each of them answer for the same account.
    static func homeEnv(_ home: URL?, primary: Bool) -> [String: String] {
        var env = Shell.environment
        if let home { env["CODEX_HOME"] = home.path }
        if !primary { env["CODEX_ACCESS_TOKEN"] = nil }
        return env
    }

    // MARK: - The app-server

    static func fetchRPC(home: URL?, primary: Bool) -> Probe {
        var probe = Probe()
        let env = homeEnv(home, primary: primary)
        guard let codex = findBinary() else {
            probe.usageStatusText = Status.limitsUnavailable("Codex")
            probe.authHelpText = "codex not found in PATH"
            return probe
        }
        let probedHome = env["CODEX_HOME"].map(Paths.expand) ?? Paths.home.appendingPathComponent(".codex")
        // No auth.json under the file store and no CODEX_ACCESS_TOKEN means
        // account/read can only fail, and starting the app-server is not free:
        // it syncs the plugin list, a git fetch per refresh. The home is the
        // one being probed, so a signed-out secondary account reads as signed
        // out even while ~/.codex holds a login.
        if !hasCredentials(probedHome, env) {
            probe.usageStatusText = Status.waitingForAuth
            probe.authHelpText = authHelp
            return probe
        }
        // Signed in, with no limits to read: no app-server, and nothing to sign in to.
        if apiKeyLogin(probedHome, env) {
            probe.authHelpText = apiKeyHelp
            probe.ok = true
            return probe
        }
        let server: AppServer
        do {
            server = try AppServer(codex: codex, env: env)
        } catch {
            probe.usageStatusText = Status.limitsUnavailable("Codex")
            probe.authHelpText = String(String(describing: error).prefix(300))
            return probe
        }
        defer { server.stop() }
        do {
            _ = try server.request(1, "initialize", ["clientInfo": ["name": "agentbar-agent-usage", "version": "1"]], timeout: 8)
            try server.send(["method": "initialized", "params": [String: Any]()], "initialized")
            let limits = try server.request(2, "account/rateLimits/read", timeout: 8)
            return parseRateLimits(limits) {
                accountPlan(try? server.request(3, "account/read", timeout: 2))
            }
        } catch {
            probe.usageStatusText = Status.limitsUnavailable("Codex")
            probe.authHelpText = server.help(for: error)
            // A live app-server that never answered, or one that died saying it
            // couldn't reach OpenAI, is a network that isn't up yet (the first
            // probe after login often beats DHCP), so the panel asks again soon.
            // One that was turned away, or died for its own reasons, would only
            // fail again.
            let help = probe.authHelpText.lowercased()
            if case RPCError.timeout = error { probe.transport = true }
            else if help.hasPrefix("codex app-server exited:") && transportErrors.contains(where: help.contains) { probe.transport = true }
            return probe
        }
    }

    enum RPCError: Error, CustomStringConvertible {
        case exited(String)
        case timeout(String)
        var description: String {
            switch self {
            case .exited(let op): return "Codex app-server exited before \(op)"
            case .timeout(let op): return "Codex app-server did not answer \(op)"
            }
        }
    }

    /// One `codex app-server` speaking JSON-RPC, one message a line, on
    /// stdio. stderr goes to a temporary file, not a pipe: an unread pipe can
    /// fill and deadlock a chatty app-server. It is only read once the
    /// process has exited.
    final class AppServer: @unchecked Sendable {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let stderrURL: URL?
        let stderrHandle: FileHandle?
        let lock = NSCondition()
        var buffer = Data()
        var closed = false

        init(codex: String, env: [String: String]) throws {
            process.executableURL = URL(fileURLWithPath: codex)
            process.arguments = ["-s", "read-only", "-a", "on-request", "app-server"]
            process.environment = env
            process.standardInput = stdin
            process.standardOutput = stdout
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agentbar-codex-\(UUID().uuidString).err")
            if FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]),
               let handle = try? FileHandle(forUpdating: tmp) {
                stderrURL = tmp
                stderrHandle = handle
                process.standardError = handle
            } else {
                // Without temporary space the probe still runs, just without
                // its error text.
                stderrURL = nil
                stderrHandle = nil
                process.standardError = FileHandle.nullDevice
            }
            stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard let self else { return }
                self.lock.lock()
                if chunk.isEmpty { self.closed = true; handle.readabilityHandler = nil } else { self.buffer.append(chunk) }
                self.lock.broadcast()
                self.lock.unlock()
            }
            // A write to a server that died must fail, not kill us.
            signal(SIGPIPE, SIG_IGN)
            do { try process.run() } catch {
                cleanup()
                throw error
            }
        }

        /// Write one JSON-RPC frame. Throws at once if the app-server is gone.
        func send(_ payload: JSONObject, _ operation: String) throws {
            guard process.isRunning, let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) else {
                throw RPCError.exited(operation)
            }
            do {
                try stdin.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8))
            } catch {
                try? stdin.fileHandleForWriting.close()
                throw RPCError.exited(operation)
            }
        }

        /// Send a request and wait for the reply with its id, skipping the
        /// notifications the app-server sends meanwhile.
        func request(_ id: Int, _ method: String, _ params: JSONObject = [:], timeout: TimeInterval = 8) throws -> JSONObject {
            try send(["id": id, "method": method, "params": params], method)
            let deadline = Date().addingTimeInterval(timeout)
            lock.lock()
            defer { lock.unlock() }
            while true {
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let message = parseJSON(Data(line)) as? JSONObject, let mid = jsonNumber(message["id"]), Int(mid) == id {
                        return message
                    }
                }
                if closed { throw RPCError.exited(method) }
                if Date() >= deadline { break }
                _ = lock.wait(until: min(deadline, Date().addingTimeInterval(0.25)))
                if !process.isRunning && buffer.firstIndex(of: 0x0A) == nil && !closed {
                    // Let the reader drain what the process wrote before exiting.
                    _ = lock.wait(until: Date().addingTimeInterval(0.2))
                    if buffer.firstIndex(of: 0x0A) == nil { throw RPCError.exited(method) }
                }
            }
            // Process still up but silent: keep the method name searchable,
            // but name the stall.
            throw RPCError.timeout(method)
        }

        /// Explain an RPC failure: a live server's stall, a dead one's own
        /// stderr, or the login hint when it died saying nothing.
        func help(for error: Error) -> String {
            let deadline = Date().addingTimeInterval(1)
            while process.isRunning && Date() < deadline { usleep(20_000) }
            let text = String(describing: error).trimmingCharacters(in: .whitespacesAndNewlines)
            if process.isRunning {
                // Still up: stall or unparseable payload. Not an auth problem,
                // and any stderr so far is its logging, not why it stopped.
                return text.isEmpty ? CodexCollector.authHelp : String(text.prefix(300))
            }
            let detail = stderrURL.flatMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let lines = detail.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !lines.isEmpty {
                // The fatal error comes last, after whatever the CLI logged on
                // the way up.
                return "codex app-server exited: \(String(lines.joined(separator: " ").suffix(275)))"
            }
            // Exited cleanly with empty stderr: the typical "not logged in" shape.
            return CodexCollector.authHelp
        }

        func stop() {
            try? stdin.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(1)
                while process.isRunning && Date() < deadline { usleep(10_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            cleanup()
        }

        func cleanup() {
            stdout.fileHandleForReading.readabilityHandler = nil
            try? stderrHandle?.close()
            if let stderrURL { try? FileManager.default.removeItem(at: stderrURL) }
        }
    }

    // MARK: - Limits with the cache

    /// Keyed by the home and the account it is signed in to, so a home signed
    /// in to someone else never falls back on the last one's numbers. nil
    /// when the account can't be told, since then no numbers can be vouched for.
    static func limitsCache(_ home: URL?, primary: Bool) -> LimitsCache? {
        let h = home ?? Codex.home
        let identity = signedInIdentity(h, primary: primary)
        if identity.isEmpty { return nil }
        return LimitsCache("codex", h.path, identity)
    }

    /// The app-server's answer, with the last limits it gave kept as the
    /// answer of record when a later probe fails: one slow or dropped call is
    /// no reason to blank limits that were right a refresh ago. `live` says
    /// the limits came from this probe, or one recent enough to stand in for
    /// it. Elapsed windows come back at zero.
    static func collectLimits(home: URL? = nil, force: Bool, primary: Bool = true) -> (LimitsResult, tier: String, credits: JSONObject?) {
        let cache = limitsCache(home, primary: primary)
        let (fallback, fetchedAtMs) = cache?.kept() ?? ([], 0)
        var result = LimitsResult()

        // Each probe starts an app-server, which syncs the plugin list on the
        // way up, so a panel opened and shut repeatedly reuses a recent answer
        // instead. --force is a person asking for fresh numbers. A plan
        // without windows is an answer like any other, so it stands in too.
        if let cache, cache.fresh(force, allowEmpty: true) {
            result.limits = fallback
            result.live = true
            result.fetchedAtMs = cache.fetchedAt
            return (result, str(cache.data["tierLabel"]), cache.data["resetCredits"] as? JSONObject)
        }

        let rpc = fetchRPC(home: home, primary: primary)
        // A login that changed while the probe ran leaves no telling whose these are.
        let after = cache == nil ? nil : limitsCache(home, primary: primary)
        let sameLogin = cache != nil && after != nil && after!.url == cache!.url
        result.limits = rpc.limits
        result.usageStatusText = rpc.usageStatusText
        result.authHelpText = rpc.authHelpText
        var tier = rpc.tierLabel

        if rpc.ok {
            result.live = true
            if sameLogin, let cache {
                var extra: JSONObject = ["tierLabel": rpc.tierLabel]
                extra["resetCredits"] = rpc.resetCredits ?? NSNull()
                result.fetchedAtMs = cache.save(rpc.limits, extra: extra)
            } else {
                result.fetchedAtMs = nowMs()
            }
            return (result, tier, rpc.resetCredits)
        }

        result.live = false
        result.fetchedAtMs = 0
        if rpc.transport { result.retryAdvised = true }
        if !fallback.isEmpty && sameLogin, let cache {
            // A sign-in to restore still says so; any other failure leaves the
            // kept numbers to speak for themselves, with their age, and the
            // detail of what went wrong in the help text.
            result.limits = fallback
            result.fetchedAtMs = fetchedAtMs
            if tier.isEmpty { tier = str(cache.data["tierLabel"]) }
            if result.usageStatusText == Status.limitsUnavailable("Codex") { result.usageStatusText = "" }
        } else if sameLogin, let cache, cache.fetchedAt > 0 {
            // The last answer was a plan without windows, which has no limits
            // to lose: a failed recheck is no news, though a sign-in to restore
            // still is.
            if tier.isEmpty { tier = str(cache.data["tierLabel"]) }
            if result.usageStatusText == Status.limitsUnavailable("Codex") {
                result.usageStatusText = ""
                result.authHelpText = ""
            }
        }
        return (result, tier, nil)
    }

    /// Each account's app-server runs in that account's home, so it answers
    /// for that login and refreshes that login's tokens there. The primary is
    /// ~/.codex by definition, not whatever CODEX_HOME this run inherited.
    static func accountLimits(_ account: JSONObject, force: Bool) -> JSONObject {
        let raw = str(account["home"])
        let home = raw.isEmpty ? Paths.home.appendingPathComponent(".codex") : Paths.expand(raw)
        let primary = account["primary"] as? Bool ?? false
        let (limits, tier, credits) = collectLimits(home: home, force: force, primary: primary)
        var extra: JSONObject = ["resetCredits": credits ?? NSNull()]
        let email = signedInEmail(home, primary: primary)
        if !email.isEmpty { extra["email"] = email }
        return Accounts.entry(account, limits: limits, plan: tier, extra: extra)
    }

    /// Codex is in use here once its CLI or a launcher for it is on PATH, its
    /// home exists, a token is handed to it, or something has local usage to
    /// show. Only then is a missing sign-in or binary worth saying.
    static func inUse(_ stats: JSONObject) -> Bool {
        Shell.which("codex") != nil || findBinary() != nil || Paths.exists(Codex.home)
            || accessToken(ProcessInfo.processInfo.environment) != nil || number(stats["totalSessions"]) > 0
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        let stats = Self.localStats(options.scanMaxAge)
        let registered = Accounts.registered(id)
        let accounts = registered.map { Self.accountLimits($0, force: options.force) }
        var limits: [JSONObject] = []
        var tier = "", status = "", help = ""
        var credits: JSONObject?
        var accountName = ""
        var stale = false, fetchedAt: Int64 = 0, retry = false
        if let current = accounts.first(where: { $0["active"] as? Bool == true }) {
            // The top-level fields keep describing the account new sessions use.
            limits = current["limits"] as? [JSONObject] ?? []
            tier = str(current["plan"])
            status = str(current["usageStatusText"])
            help = str(current["authHelpText"])
            credits = current["resetCredits"] as? JSONObject
            accountName = str(current["email"])
            stale = current["stale"] as? Bool ?? false
            fetchedAt = stamp(current["fetchedAt"])
            retry = current["retryAdvised"] as? Bool ?? false
        } else if Self.inUse(stats) {
            let (result, t, c) = Self.collectLimits(force: options.force)
            limits = result.limits
            tier = t
            status = result.usageStatusText
            help = result.authHelpText
            credits = c
            accountName = Self.signedInEmail(Codex.home, primary: true)
            stale = !result.live
            fetchedAt = result.fetchedAtMs
            retry = result.retryAdvised
        }
        // Otherwise nothing here has ever run Codex, so there is no sign-in to
        // ask for and no binary to miss: the unused record, which the panel skips.

        var record = baseRecord(id, name, [
            // In use here once it has local usage or limits to show. Requests a
            // typed prompt can't be found for still count as use.
            "ready": number(stats["totalSessions"]) > 0 || !limits.isEmpty || !accounts.isEmpty,
            "hasLocalStats": true,
        ])
        record.merge(stats) { _, new in new }
        record["limits"] = limits
        record["tierLabel"] = tier
        record["usageStatusText"] = status
        record["authHelpText"] = help
        if let credits { record["resetCredits"] = credits }
        if !accountName.isEmpty { record["accountName"] = accountName }
        // Numbers kept past a failed probe, and when they were measured, so the
        // panel can tell them apart from ones checked just now.
        record["limitsStale"] = stale
        record["limitsFetchedAt"] = fetchedAt
        if retry { record["retryAdvised"] = true }
        if !accounts.isEmpty {
            record["accountSwitch"] = registered[0]["switch"]
            record["accounts"] = accounts
        }
        return record
    }
}
