import Foundation

/// The add / sign-in follower's state (§4.6, §7.3), without the process:
/// the store feeds it stdout lines and carries out the effects it returns.
struct AddFlow: Equatable {
    /// "", pick, more, name, running, error.
    var stage = ""
    var more = ""
    var provider = ""
    var reauth = false
    var isPrivate = false
    var status = ""
    var code = ""
    var url = ""
    var pasteHint = ""
    var needsPaste = false
    var keyEntry = false
    var checkingCode = false
    var downloading = false
    var fetched = false
    var rateBytes = 0.0
    var installFill = 0.0
    var installStartedMs = 0.0
    var installStage = ""
    /// "", get, signin.
    var phase = ""
    var result = ""
    var heldStatus = ""

    enum Effect: Equatable {
        /// Open a URL the CLI printed (muse, opencode print the page).
        case openURL(String)
        /// (Re)start the 450 ms timer that calls `beginSignIn(heldStatus)`.
        case startHoldTimer
        case stopHoldTimer
        /// A `done` line: show the agent again and refresh limits.
        case done(provider: String)
        case finished
    }

    mutating func begin(provider: String, isPrivate: Bool, isReauth: Bool) {
        let p = provider
        self = AddFlow()
        self.provider = p
        status = "Starting…"
        reauth = isReauth
        self.isPrivate = isPrivate
        stage = "running"
    }

    mutating func beginSignIn(_ detail: String) {
        fetched = false
        status = detail
        downloading = false
        rateBytes = 0
        installStage = ""
        phase = "signin"
    }

    static func stripSGR(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    mutating func handle(line raw: String, nowMs: Double, printsPage: Bool) -> [Effect] {
        let text = AddFlow.stripSGR(raw)
        if let m = Limits.firstMatch(#"^@@agentbar (status|progress|paste|key|done|error) (.*)$"#, text) {
            let event = m[1], detail = m[2]
            switch event {
            case "paste", "key":
                pasteHint = detail
                needsPaste = true
                keyEntry = event == "key"
                checkingCode = false
            case "progress":
                let parts = detail.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                func n(_ i: Int) -> Double { i < parts.count ? (Double(parts[i]).flatMap { $0.isFinite ? $0 : nil } ?? 0) : 0 }
                let stageText = parts.count > 3 ? parts[3] : ""
                if phase != "get" { installStartedMs = nowMs; installFill = 0 }
                installStage = stageText
                rateBytes = n(2)
                downloading = true
                phase = "get"
                installFill = max(installFill, AddFlow.cliInstallProgress(stage: stageText, done: n(0), total: n(1),
                                                                          startedMs: installStartedMs, nowMs: nowMs))
            case "status":
                if phase == "get" && !fetched {
                    fetched = true
                    heldStatus = detail
                    return [.startHoldTimer]
                } else if fetched {
                    heldStatus = detail
                } else {
                    beginSignIn(detail)
                    return [.stopHoldTimer]
                }
            default: // done, error
                fetched = false
                downloading = false
                checkingCode = false
                result = detail
                if event == "done" {
                    let p = provider
                    stage = ""
                    provider = ""
                    reauth = false
                    return [.stopHoldTimer, .done(provider: p), .finished]
                }
                stage = "error"
                return [.stopHoldTimer, .finished]
            }
            return []
        }
        var effects: [Effect] = []
        if let m = Limits.firstMatch(#"(?:^|code:)\s*([A-Z0-9]{4}-[A-Z0-9]{4})\s*$"#, text) { code = m[1] }
        if text.range(of: "paste code", options: .caseInsensitive) != nil {
            checkingCode = false
            needsPaste = true
        }
        if let u = Limits.firstMatch(#"(https://\S+)"#, text), url.isEmpty {
            url = u[1]
            if printsPage { effects.append(.openURL(u[1])) }
        }
        return effects
    }

    /// A paste was sent to the CLI's stdin.
    mutating func pasted() {
        needsPaste = false
        checkingCode = !keyEntry
    }

    /// The process exited while still running (no done or error line).
    mutating func exited() {
        guard stage == "running" else { return }
        checkingCode = false
        result = "The sign-in didn't finish."
        stage = "error"
    }

    var pasteLinkShown: Bool { stage == "running" && provider == "claude" && !needsPaste && !downloading && !checkingCode }
    var reopenShown: Bool { stage == "running" && !url.isEmpty && !checkingCode }
    /// The 250 ms clock runs while the install creeps.
    var creeping: Bool { stage == "running" && phase == "get" && !fetched && installStage.isEmpty }

    mutating func creep(nowMs: Double) {
        installFill = max(installFill, AddFlow.cliInstallProgress(stage: installStage, done: 0, total: 0,
                                                                  startedMs: installStartedMs, nowMs: nowMs))
    }

    static func phaseProgress(_ elapsed: Double, _ expected: Double) -> Double {
        if expected <= 0 { return 0 }
        if elapsed <= expected { return 0.9 * elapsed / expected }
        return 0.9 + 0.08 * (1 - exp(-(elapsed - expected) / expected))
    }

    static func cliInstallProgress(stage: String, done: Double, total: Double, startedMs: Double, nowMs: Double) -> Double {
        let f = total > 0 ? min(max(done / total, 0), 1) : 0
        switch stage {
        case "downloading": return 0.05 + 0.70 * f
        case "verifying": return 0.75 + 0.07 * f
        case "installing": return 0.82 + 0.16 * f
        default:
            if total > 0 { return min(max(f, 0), 0.98) }
            return 0.03 + 0.09 * phaseProgress((nowMs - startedMs) / 1000, 10) / 0.98
        }
    }

    /// `--check` output: `<id> <first|additional>` lines.
    static func parseCheck(_ out: String) -> [String: String] {
        var checks: [String: String] = [:]
        for line in out.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            checks[String(parts[0])] = String(parts[1])
        }
        return checks
    }
}
