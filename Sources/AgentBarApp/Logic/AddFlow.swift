import Foundation

/// The add / sign-in follower's state, without the process:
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
    /// "", signin.
    var phase = ""
    var result = ""

    enum Effect: Equatable {
        /// Open a URL the CLI printed (muse, opencode print the page).
        case openURL(String)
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
        status = detail
        phase = "signin"
    }

    static func stripSGR(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    mutating func handle(line raw: String, printsPage: Bool) -> [Effect] {
        let text = AddFlow.stripSGR(raw)
        if let m = Limits.firstMatch(#"^@@agentbar (status|paste|key|done|error) (.*)$"#, text) {
            let event = m[1], detail = m[2]
            switch event {
            case "paste", "key":
                pasteHint = detail
                needsPaste = true
                keyEntry = event == "key"
                checkingCode = false
            case "status":
                beginSignIn(detail)
            default: // done, error
                checkingCode = false
                result = detail
                if event == "done" {
                    let p = provider
                    stage = ""
                    provider = ""
                    reauth = false
                    return [.done(provider: p), .finished]
                }
                stage = "error"
                return [.finished]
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

    var pasteLinkShown: Bool { stage == "running" && provider == "claude" && !needsPaste && !checkingCode }
    var reopenShown: Bool { stage == "running" && !url.isEmpty && !checkingCode }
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
