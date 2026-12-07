import Foundation

// pi's and omp's JSONL sessions (every profile), read for the replies a
// collector's accept() takes. Port of collectors.py pi_session_roots,
// canonical_roots, pi_parent_session, _pi_line, _pi_unsent, _pi_key, _pi_row,
// _pi_rows and scan_pi_sessions.
//
// Upstream finds the files with `rg --no-ignore --hidden`; rg isn't
// guaranteed on macOS, so the roots are walked with FileManager (regular
// *.jsonl files, hidden ones included, symlinks not followed, as rg walks
// them) and each line is matched with the same regexes rg was given.

public enum Pi {
    /// pi's and omp's session trees, each profile's too.
    ///
    /// `--profile=<name>` moves the whole agent tree under
    /// <base>/profiles/<name>/. pi moves its agent tree with PI_CODING_AGENT_DIR
    /// and its sessions alone with PI_CODING_AGENT_SESSION_DIR, both expanding a
    /// leading ~; either is read as well as the default trees, which keep
    /// whatever was written before the move. A `sessionDir` in an agent tree's
    /// settings.json moves its sessions too and is read the same way; a relative
    /// one resolves against the cwd pi started in, which can't be known here.
    public static func sessionRoots() -> [URL] {
        var agentDirs: [String] = []
        for base in [".pi", ".omp"].map({ Paths.home.appendingPathComponent($0).path }) {
            agentDirs.append(base + "/agent")
            // No profiles directory, or it is unreadable: the default root stands.
            if let children = try? FileManager.default.contentsOfDirectory(atPath: base + "/profiles") {
                // Sorted so the scan order does not depend on directory order.
                agentDirs.append(contentsOf: children
                    .map { base + "/profiles/" + $0 }
                    .filter { Paths.isDir(URL(fileURLWithPath: $0)) }
                    .map { $0 + "/agent" }
                    .sorted(by: pyLess))
            }
        }
        if let dir = Env.get("PI_CODING_AGENT_DIR") {
            agentDirs.append(expandUser(dir))
        }
        var roots = agentDirs.map { $0 + "/sessions" }
        for agentDir in agentDirs {
            if let configured = readJSON(URL(fileURLWithPath: agentDir + "/settings.json"))["sessionDir"] as? String {
                let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let root = expandUser(trimmed)
                    if root.hasPrefix("/") { roots.append(root) }
                }
            }
        }
        if let dir = Env.get("PI_CODING_AGENT_SESSION_DIR") {
            roots.append(expandUser(dir))
        }
        return canonicalRoots(roots).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Kimchi's harness keeps pi-format sessions under KIMCHI_CODING_AGENT_DIR
    /// when set, as the CLI itself reads it, else ~/.config/kimchi/harness.
    public static var kimchiSessionsRoot: URL {
        let base = ProcessInfo.processInfo.environment["KIMCHI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: $0) } ?? Paths.home.appendingPathComponent(".config/kimchi/harness")
        return base.appendingPathComponent("sessions", isDirectory: true)
    }

    /// pi's and omp's auth.json (PI_CODING_AGENT_DIR honored), for keys.
    public static var authFiles: [URL] {
        let pi = Env.get("PI_CODING_AGENT_DIR").map(Paths.expand) ?? Paths.home.appendingPathComponent(".pi/agent")
        return [pi.appendingPathComponent("auth.json"), Paths.home.appendingPathComponent(".omp/agent/auth.json")]
    }

    /// Session roots by realpath, so an override that aliases another root
    /// through a symlink is scanned under one spelling. A root inside another is
    /// already read with it, so it is dropped rather than counted twice.
    static func canonicalRoots(_ roots: [String]) -> [String] {
        var canonical: [String] = []
        for root in roots.map(realPath) where !canonical.contains(root) {
            canonical.append(root)
        }
        return canonical.filter { root in !canonical.contains { other in other != root && isWithin(root, other) } }
    }

    /// Deduplicated rows for replies `accept` takes, from files whose text
    /// matches the regex `pattern`. `roots` replaces sessionRoots().
    ///
    /// Every pi/omp reply `accept` takes, each counted once, and whether every
    /// root was read in full. `pattern` is a regex every such line matches (the
    /// provider field, say); it only keeps other lines and files out of the
    /// parse, and `accept` stays the authority for the ones that reach it. A
    /// message a fork repeats is one row, counted toward the oldest session
    /// holding it, so a fork is a session of its own only for what it added,
    /// whichever file was read first.
    ///
    /// `roots` are read as canonicalRoots() gives them, so a message copied
    /// between any of them still counts once. A collector that passes roots
    /// keys its scan cache by those same roots.
    public static func scan(pattern: String, roots: [URL]? = nil, accept: Accept) -> (rows: [UsageRow], complete: Bool) {
        let roots = canonicalRoots((roots ?? sessionRoots()).map(\.path)).filter { Paths.isDir(URL(fileURLWithPath: $0)) }
        return withoutActuallyEscaping(accept) { PiScan(accept: $0).run(pattern: pattern, roots: roots) }
    }

    // MARK: - Paths, as Python's os.path reads them

    /// `~` and `~/…` expanded against $HOME, as Path.expanduser() does.
    static func expandUser(_ path: String) -> String {
        if path == "~" { return Paths.home.path }
        if path.hasPrefix("~/") { return Paths.home.path + path.dropFirst() }
        return path
    }

    /// os.path.realpath: symlinks resolved, and a path that doesn't exist
    /// resolved as far as it does, the rest kept. Never NSString's
    /// standardizingPath, which strips /private and would give one file two
    /// names.
    static func realPath(_ path: String) -> String {
        var p = path.isEmpty ? "." : path
        if !p.hasPrefix("/") { p = FileManager.default.currentDirectoryPath + "/" + p }
        if let resolved = realpath(p, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        let ns = p as NSString
        let parent = ns.deletingLastPathComponent
        let last = ns.lastPathComponent
        if parent.isEmpty || parent == p { return p }
        let base = realPath(parent)
        switch last {
        case "", ".": return base
        case "..": return (base as NSString).deletingLastPathComponent
        default: return base == "/" ? "/" + last : base + "/" + last
        }
    }

    /// Path.is_relative_to, component-wise: /a/sessions2 is not in /a/sessions.
    static func isWithin(_ path: String, _ root: String) -> Bool {
        if path == root || root == "/" { return true }
        return path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// The session file a fork was cut from, as its header line names it.
    static func parentSession(_ path: String) -> String? {
        // A header can name any path; opening a FIFO or a device there would
        // hang the scan, so only a regular file is read.
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var header = Data()
        while true {
            guard let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty else { break }
            if let newline = chunk.firstIndex(of: 0x0A) {
                header.append(chunk[chunk.startIndex..<newline])
                break
            }
            header.append(chunk)
        }
        guard let parent = (parseLine(header) as? JSONObject)?["parentSession"] as? String, !parent.isEmpty else { return nil }
        // pi deletes a session from /resume, leaving its forks naming it. A parent
        // that is gone still ties its forks together, so a prompt they both copied
        // counts once; only reading it is skipped.
        return realPath(expandUser(parent))
    }

    /// One line's JSON, read leniently: bytes that aren't UTF-8 become U+FFFD
    /// (rg hands them back as bytes, which the parse would decode the same way).
    static func parseLine<D: DataProtocol>(_ bytes: D) -> Any? {
        let text = String(decoding: bytes, as: UTF8.self)
        return lenientJSON(Data(text.utf8))
    }
}

// MARK: - Python semantics

/// json.loads, which takes a lone UTF-16 surrogate escape (JS harnesses write
/// one when truncated text splits an emoji) where Foundation refuses the whole
/// value: on a refusal each unpaired one is read as U+FFFD instead.
func lenientJSON(_ data: Data) -> Any? {
    if let parsed = parseJSON(data) { return parsed }
    let text = String(decoding: data, as: UTF8.self)
    guard text.contains("\\u") else { return nil }
    let fixed = loneSurrogate.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\\\\ufffd")
    return fixed == text ? nil : parseJSON(Data(fixed.utf8))
}

private let loneSurrogate = try! NSRegularExpression(
    pattern: #"\\u[dD][89abAB][0-9a-fA-F]{2}(?!\\u[dD][c-fC-F][0-9a-fA-F]{2})|(?<!\\u[dD][89abAB][0-9a-fA-F]{2})\\u[dD][c-fC-F][0-9a-fA-F]{2}"#)

/// Python's str() of a JSON value.
func pyStr(_ value: Any?) -> String {
    switch value {
    case nil, is NSNull: return "None"
    case let s as String: return s
    case let n as NSNumber:
        if isJSONBool(n) { return n.boolValue ? "True" : "False" }
        if CFNumberIsFloatType(n) {
            let d = n.doubleValue
            if d.isFinite && d == d.rounded() && abs(d) < 1e16 { return String(format: "%.1f", d) }
            return "\(d)"
        }
        return n.stringValue
    default: return "\(value!)"
    }
}

/// Python truthiness of a JSON value.
func pyTruthy(_ value: Any?) -> Bool {
    switch value {
    case nil, is NSNull: return false
    case let s as String: return !s.isEmpty
    case let n as NSNumber: return isJSONBool(n) ? n.boolValue : n.doubleValue != 0
    case let d as [String: Any]: return !d.isEmpty
    case let a as [Any]: return !a.isEmpty
    default: return true
    }
}

/// str(a or b or ""): the first truthy value, as text.
func pyOrStr(_ values: Any?...) -> String {
    for value in values where pyTruthy(value) { return pyStr(value) }
    return ""
}

/// JSON null reads as Python's None.
@inline(__always) func pyNone(_ value: Any?) -> Any? {
    value is NSNull ? nil : value
}

/// Python's string order: by code point.
func pyLess(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars)
}

// MARK: - Session lines

/// The dedup key of one session line (collectors.py _pi_key), and the keys
/// the reader derives from it.
indirect enum PiKey: Hashable {
    /// A reply with a response id: (provider, responseId, timestamp).
    case response(String, String, String)
    /// (id, timestamp): a message across files.
    case entry(String, String)
    /// An id without a time: a message within its file.
    case path(String, String)
    /// A line with no id is its own.
    case line(String, Int)
    /// A typed prompt no reply answered.
    case asked(PiKey)
    /// The prompts a reply answered that were typed on another day.
    case prompt(String, PiKey)

    var isAsked: Bool { if case .asked = self { return true } else { return false } }
}

/// The model the session is on, and what accept() reads of it.
struct PiContext {
    var provider: String
    var model: String
    var reference: JSONObject
}

/// What one session line says (collectors.py _pi_line).
enum PiLine {
    /// A model switch.
    case model(PiContext)
    /// An assistant message, which also names the model the session is on.
    case reply(PiContext, usage: JSONObject)
    /// Usage with its own provider.
    case spent(PiContext, usage: JSONObject)
    /// Usage spent on the session's model.
    case summary(Any?)
    /// A typed prompt.
    case prompt

    // Spent tokens with no provider of their own: pi writes a compaction's and a
    // branch summary's on the entry, and a tool's nested model work on its
    // result, all as the session's model ran them, and counts them in the
    // session's totals.
    static let summaries: Set<String> = ["compaction", "branch_summary"]

    init?(_ value: Any?) {
        guard let entry = value as? JSONObject else { return nil }
        let kind = entry["type"] as? String
        switch kind {
        case "message":
            let message = obj(entry["message"])
            let role = message["role"] as? String
            if role == "assistant" {
                // Only what a collector's filter reads is kept, not the reply's text.
                var reference = message
                reference.removeValue(forKey: "content")
                self = .reply(PiContext(provider: pyOrStr(message["provider"]), model: pyOrStr(message["model"]), reference: reference),
                              usage: obj(message["usage"]))
                return
            }
            if role == "toolResult", message["usage"] is JSONObject {
                self = .summary(message["usage"])
                return
            }
            // omp marks the user messages it writes itself (a handoff, a compaction
            // summary) as the agent's.
            let synthetic = message["synthetic"]
            if role == "user" && (message["attribution"] as? String) != "agent" && !(isJSONBool(synthetic) && (synthetic as! NSNumber).boolValue) {
                self = .prompt
                return
            }
            return nil
        case "model_change":
            // pi names the provider and model apart; omp joins them as provider/model.
            var provider = pyOrStr(entry["provider"])
            var model = pyOrStr(entry["modelId"])
            if provider.isEmpty, let joined = entry["model"] as? String {
                if let slash = joined.firstIndex(of: "/") {
                    provider = String(joined[..<slash])
                    model = String(joined[joined.index(after: slash)...])
                } else {
                    provider = joined
                    model = ""
                }
            }
            guard !provider.isEmpty else { return nil }
            self = .model(PiContext(provider: provider, model: model, reference: ["provider": provider, "model": model]))
        case "usage":
            self = .spent(PiContext(provider: pyOrStr(entry["provider"]), model: pyOrStr(entry["model"]), reference: entry),
                          usage: obj(entry["usage"]))
        case let kind? where PiLine.summaries.contains(kind) && entry["usage"] is JSONObject:
            self = .summary(entry["usage"])
        default:
            return nil
        }
    }

    var isPrompt: Bool { if case .prompt = self { return true } else { return false } }
}

/// One row a session file yields (collectors.py _pi_rows' tuples).
struct PiOut {
    var line: Int
    var key: PiKey
    var row: UsageRow
    var asks: [PiKey]
    var taken: Bool
}

/// A row's identity, for which booking of a prompt owns it.
struct PiBooking: Hashable {
    var key: PiKey
    var provider: String
    var model: String
}

enum PiLines {
    /// Whether a failed omp reply never reached its provider.
    ///
    /// omp times every request it makes, a failed one included (`duration`, and
    /// `errorStatus` for an HTTP answer), so an error it writes with its
    /// `errorId` and neither, like a refused local credential, was raised before
    /// sending. pi writes no `errorId`, and an aborted request may have gone out.
    static func unsent(_ message: JSONObject) -> Bool {
        (message["stopReason"] as? String) == "error" && message.keys.contains("errorId")
            && !["duration", "errorStatus", "responseId"].contains { message.keys.contains($0) }
    }

    nonisolated(unsafe) private static var lineCounter = 0
    private static let counterLock = NSLock()

    /// The dedup key of one session line.
    ///
    /// A reply with a response id is that response, at the time it came. A
    /// fork copies its parent's entries with their id and timestamp, so the
    /// pair names a message across files; an id alone only within its file. A
    /// line without an id has nothing tying it to a copy elsewhere, so it is its
    /// own and always counts.
    static func key(_ entry: JSONObject, _ timestamp: Any?, _ path: String) -> PiKey {
        let message = obj(entry["message"])
        if (message["role"] as? String) == "assistant", let response = message["responseId"] as? String, !response.isEmpty,
           let stamp = pyNone(message["timestamp"]) {
            // omp writes a reply that overflowed the model's context window twice,
            // as siblings with new ids; the response they repeat, and a fork's copy
            // of it, is the one request the provider served.
            return .response(pyOrStr(message["provider"]), response, pyStr(stamp))
        }
        let id = pyOrStr(entry["id"])
        if !id.isEmpty && pyTruthy(timestamp) { return .entry(id, pyStr(timestamp)) }
        if !id.isEmpty { return .path(path, id) }
        counterLock.lock()
        defer { counterLock.unlock() }
        lineCounter += 1
        return .line(path, lineCounter)
    }

    /// (dedup key, row) for usage one session line spent, or nil.
    static func row(_ entry: JSONObject, _ timestamp: Any?, _ path: String, _ provider: String, _ model: String,
                    _ usage: JSONObject, _ prompts: Int) -> (PiKey, UsageRow)? {
        var input = usageTokens(usage, "input", "inputTokens", "input_tokens")
        // pi's `reasoning` and omp's `reasoningTokens` are the part of output that
        // was thinking, already in it, so they are never added again.
        let output = usageTokens(usage, "output", "outputTokens", "output_tokens")
        let cacheRead = usageTokens(usage, "cacheRead", "cacheReadTokens", "cache_read", "cache_read_input_tokens")
        let cacheWrite = usageTokens(usage, "cacheWrite", "cacheWriteTokens", "cache_write", "cache_creation_input_tokens")
        if input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 {
            // Some writers keep only the total; it was still spent.
            input = usageTokens(usage, "totalTokens", "total_tokens")
            if input == 0 { return nil }
        }
        // The first time present decides: none at all is today's, and an untrusted
        // one, zero included, skips only this line.
        guard let day = localDay(timestamp) else { return nil }
        let cost = dollars(obj(usage["cost"])["total"])
        return (key(entry, timestamp, path), UsageRow(day: day, session: path, provider: provider, model: model, input: input, output: output,
                                                      cacheRead: cacheRead, cacheWrite: cacheWrite, prompts: prompts, cost: cost))
    }

    /// (line number, dedup key, row, prompt keys, whether `accept` takes it)
    /// for each (line number, entry) of one session file, in order, whoever's,
    /// the prompt keys naming the typed prompts the row's `prompts` count.
    ///
    /// `lines` hold every model switch, user and assistant message in the file.
    /// Usage with no provider of its own bills the model the session was on: the
    /// last model switch or reply before it. With neither, nothing says who
    /// billed it, and it is skipped. A typed prompt is booked on the first reply
    /// that spent tokens answering it, so tool steps and summaries answer none,
    /// and a prompt another provider answered stays with that one. One that no
    /// reply answered before the next prompt or the file's end (its request
    /// failed, or none came) is a row of its own without tokens, on the model
    /// the session was set to use for it: the failed reply, which pi and omp
    /// write with its provider and no usage, else the last model switch or reply
    /// before it; with neither, or when omp refused the request before sending
    /// it, it counts nowhere. A prompt counts on its own day, not the reply's,
    /// and one whose time can't be trusted doesn't count. A file with no user
    /// messages at all, as only a writer copying pi's format leaves, keeps a
    /// prompt per reply.
    static func rows(_ path: String, _ lines: [(Int, Any?)], _ accept: Accept) -> [PiOut] {
        let parsed = lines.map { ($0.0, $0.1, PiLine($0.1)) }
        let typed = parsed.contains { $0.2?.isPrompt == true }
        // The model the session is on, from the last switch or reply.
        var context: PiContext?
        // Each typed prompt no reply has answered yet: (line number, dedup key,
        // day or nil for an untrusted time, the model the session was on).
        var asked: [(line: Int, key: PiKey, day: String?, before: PiContext?)] = []
        // The first reply since those prompts that spent nothing: a failed request,
        // or nil-target for one omp refused before sending it.
        enum Failed { case unsent, target(PiContext) }
        var failed: Failed?
        var out: [PiOut] = []

        func takes(_ c: PiContext) -> Bool { accept(c.provider, c.model, c.reference) }

        func unanswered() {
            for prompt in asked {
                let target: PiContext?
                switch failed {
                case nil: target = prompt.before
                case .unsent?: target = nil
                case .target(let c)?: target = c
                }
                guard let day = prompt.day, let target else { continue }
                out.append(PiOut(line: prompt.line, key: .asked(prompt.key),
                                 row: UsageRow(day: day, session: path, provider: target.provider, model: target.model,
                                               input: 0, output: 0, cacheRead: 0, cacheWrite: 0, prompts: 1),
                                 asks: [prompt.key], taken: takes(target)))
            }
        }

        for (lineNumber, value, line) in parsed {
            guard let line, let entry = value as? JSONObject else { continue }
            if case .model(let c) = line {
                context = c
                continue
            }
            // The entry's own time, else the message's.
            var timestamp = pyNone(entry["timestamp"])
            if timestamp == nil { timestamp = pyNone(obj(entry["message"])["timestamp"]) }
            if line.isPrompt {
                // Only a prompt no reply answered is still asked: it is its own row,
                // so a fork that copies it books it under the same key. One with no
                // model known yet rides on the next reply, as before.
                if !asked.isEmpty {
                    unanswered()
                    let keep = failed == nil
                    asked = asked.filter { keep && $0.before == nil }
                    failed = nil
                }
                asked.append((lineNumber, key(entry, timestamp, path), localDay(timestamp), context))
                continue
            }
            let target: PiContext
            let usage: JSONObject
            var isReply = false
            switch line {
            case .summary(let u):
                guard let c = context else { continue }
                target = c
                usage = obj(u)
            case .reply(let c, let u):
                target = c
                usage = u
                context = c
                isReply = true
            case .spent(let c, let u):
                target = c
                usage = u
            default:
                continue
            }
            let counted = row(entry, timestamp, path, target.provider, target.model, usage, isReply && !typed ? 1 : 0)
            var answered: [(line: Int, key: PiKey, day: String?, before: PiContext?)] = []
            if isReply {
                if counted != nil {
                    answered = asked
                    asked = []
                    failed = nil
                } else if !asked.isEmpty && failed == nil {
                    failed = unsent(target.reference) ? .unsent : .target(target)
                }
            }
            guard let (rowKey, row) = counted else { continue }
            let taken = takes(target)
            // Prompts typed on the reply's day ride on its row; one typed on another
            // day is a row of its own there, keyed by the reply that answered it.
            var days: [String: [PiKey]] = [:]
            for prompt in answered {
                if let day = prompt.day { days[day, default: []].append(prompt.key) }
            }
            let asks = row.day.flatMap { days.removeValue(forKey: $0) } ?? []
            var main = row
            main.prompts += asks.count
            out.append(PiOut(line: lineNumber, key: rowKey, row: main, asks: asks, taken: taken))
            for day in days.keys.sorted(by: pyLess) {
                let dayAsks = days[day]!
                out.append(PiOut(line: lineNumber, key: .prompt(day, rowKey),
                                 row: UsageRow(day: day, session: path, provider: target.provider, model: target.model,
                                               input: 0, output: 0, cacheRead: 0, cacheWrite: 0, prompts: dayAsks.count),
                                 asks: dayAsks, taken: taken))
            }
        }
        unanswered()
        return out
    }
}

// MARK: - The scan

/// One scan_pi_sessions run: its state lives here instead of in closures.
final class PiScan {
    let accept: Accept
    var complete = true
    /// Every booking of each typed prompt, whichever provider took it, so one a
    /// fork answered on another provider books under one collector alone.
    var bookings: [PiKey: [(asked: Bool, depth: Int, path: String, line: Int, booking: PiBooking)]] = [:]
    var read = Set<String>()
    var parents: [String: String?] = [:]
    /// (root, path, line, order) of every counted line, so the rows come back in
    /// one order however the files were walked.
    var found: [(index: Int, path: String, line: Int, seq: Int, key: PiKey, row: UsageRow, asks: [PiKey])] = []

    // Usage that names no provider of its own, spent on the session's model,
    // the prompts the replies answer, every reply, since one another provider
    // gave still answers the prompt before it, and every model switch, which
    // says whose a summary or a prompt no reply answered is.
    static let switchPattern = #""type"\s*:\s*"model_change""#
    static let contextPattern = #""type"\s*:\s*"(compaction|branch_summary)"|"role"\s*:\s*"toolResult".*"usage"\s*:\s*\{|"role"\s*:\s*"(user|assistant)"|"# + switchPattern
    static let switchRegex = try! NSRegularExpression(pattern: switchPattern, options: .useUnixLineSeparators)
    static let contextRegex = try! NSRegularExpression(pattern: contextPattern, options: .useUnixLineSeparators)

    init(accept: @escaping Accept) {
        self.accept = accept
    }

    func parent(of path: String) -> String? {
        if let cached = parents[path] { return cached }
        let found = Pi.parentSession(path)
        parents[path] = .some(found)
        return found
    }

    func ancestors(_ path: String) -> Set<String> {
        var found = Set<String>()
        var parent = parent(of: path)
        while let p = parent, !found.contains(p), p != path {
            found.insert(p)
            parent = self.parent(of: p)
        }
        return found
    }

    /// Fold one file's matched lines. `index` nil reads a file for its
    /// bookings alone.
    func fold(_ index: Int?, _ path: String, _ lines: [(Int, Any?)]) {
        read.insert(path)
        let depth = ancestors(path).count
        for out in PiLines.rows(path, lines.sorted { $0.0 < $1.0 }, accept) {
            for ask in out.asks {
                // An answer before a prompt no reply answered, the oldest session's
                // first, as a fork copies its parent's.
                bookings[ask, default: []].append((out.key.isAsked, depth, path, out.line,
                                                   PiBooking(key: out.key, provider: out.row.provider, model: out.row.model)))
            }
            if out.taken, let index {
                found.append((index, path, out.line, found.count, out.key, out.row, out.asks))
            }
        }
    }

    /// The regular *.jsonl files under `root`, hidden ones included, symlinks
    /// not followed, as rg walks a tree with --no-ignore --hidden.
    func jsonlFiles(_ root: String) -> [String] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: keys,
                                                          options: [], errorHandler: { [weak self] _, _ in
                                                              // rg exits 2 when it couldn't read something.
                                                              self?.complete = false
                                                              return true
                                                          }) else {
            complete = false
            return []
        }
        var files: [String] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            files.append(url.path)
        }
        return files
    }

    /// A file's lines (1-based number, text) that one of `regexes` matches.
    /// The whole text is tried first, so a file with no match costs one search.
    static func matchingLines(_ data: Data, _ regexes: [NSRegularExpression]) -> [(Int, Data.SubSequence)] {
        let text = String(decoding: data, as: UTF8.self) as NSString
        let whole = NSRange(location: 0, length: text.length)
        guard regexes.contains(where: { $0.firstMatch(in: text as String, options: [], range: whole) != nil }) else { return [] }
        var out: [(Int, Data.SubSequence)] = []
        var number = 0
        var start = data.startIndex
        while start < data.endIndex {
            number += 1
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<end]
            let lineText = String(decoding: line, as: UTF8.self)
            let range = NSRange(lineText.startIndex..., in: lineText)
            if regexes.contains(where: { $0.firstMatch(in: lineText, options: [], range: range) != nil }) {
                out.append((number, line))
            }
            start = end == data.endIndex ? end : data.index(after: end)
        }
        return out
    }

    /// Each matched line's JSON; one odd line costs that line, never the scan.
    static func entries(_ lines: [(Int, Data.SubSequence)]) -> [(Int, Any?)] {
        lines.compactMap { number, line in Pi.parseLine(line).map { (number, $0) } }
    }

    func readFile(_ path: String) -> Data? {
        guard let data = FileManager.default.contents(atPath: path) else {
            complete = false
            return nil
        }
        return data
    }

    func run(pattern: String, roots: [String]) -> (rows: [UsageRow], complete: Bool) {
        if roots.isEmpty { return ([], true) }
        // rg's `.` stops only at \n; ICU's also at U+2028, U+2029 and U+0085,
        // which JSON leaves raw inside strings.
        guard let patternRegex = try? NSRegularExpression(pattern: pattern, options: .useUnixLineSeparators) else {
            warn("pi/omp scan pattern is not a valid regex; sessions were not scanned")
            return ([], false)
        }
        let wanted = [patternRegex, PiScan.contextRegex]
        // Every *.jsonl file holding a "parentSession", for the fork trees below.
        var forks: [String] = []

        for (index, root) in roots.enumerated() {
            // Only a file holding this collector's lines can hold its rows, so the
            // files are picked first: those with a line `pattern` matches, and those
            // with a model switch `accept` takes, which says whose a summary or an
            // unanswered prompt there is (omp names the switch's provider/model,
            // which `pattern` doesn't see). Every other file's prompts and summaries
            // belong to another collector, and are never parsed here.
            for file in jsonlFiles(root) {
                guard let data = readFile(file) else { continue }
                let path = Pi.realPath(file)
                if data.range(of: Data(#""parentSession""#.utf8)) != nil { forks.append(path) }
                var owned = !PiScan.matchingLines(data, [patternRegex]).isEmpty
                if !owned {
                    for (_, line) in PiScan.matchingLines(data, [PiScan.switchRegex]) {
                        if case .model(let c)? = PiLine(Pi.parseLine(line)), accept(c.provider, c.model, c.reference) {
                            owned = true
                            break
                        }
                    }
                }
                guard owned, !read.contains(path) else { continue }
                fold(index, path, PiScan.entries(PiScan.matchingLines(data, wanted)))
            }
        }

        // A prompt's copies live in the forks of the session it was typed in, so
        // the other files of those fork trees holding a prompt this collector
        // booked are read for their bookings alone: each collector then picks the
        // same one among them. Only a prompt with an entry id has copies elsewhere.
        var ids = Set<String>()
        for item in found {
            for ask in item.asks { if case .entry(let id, _) = ask { ids.insert(id) } }
        }
        if !ids.isEmpty {
            var children: [String: [String]] = [:]
            for path in forks {
                if let parent = parent(of: path) { children[parent, default: []].append(path) }
            }
            var family = Set<String>()
            var queue = Array(read)
            while let path = queue.popLast() {
                if family.contains(path) { continue }
                family.insert(path)
                queue.append(contentsOf: ancestors(path).union(children[path] ?? []))
            }
            let idPattern = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_.:-]+$"#)
            let plain = ids.allSatisfy { idPattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            // Such an id is written as itself, quoted, so a file holding none of
            // them quoted holds no copy, and is never parsed.
            let quoted = ids.sorted(by: pyLess).map { Data("\"\($0)\"".utf8) }
            let others = family.subtracting(read).filter { path in
                Paths.isFile(URL(fileURLWithPath: path)) && roots.contains { Pi.isWithin(path, $0) }
            }.sorted(by: pyLess)
            for path in others {
                guard let data = readFile(path) else { continue }
                if plain && !quoted.contains(where: { data.range(of: $0) != nil }) { continue }
                fold(nil, path, PiScan.entries(PiScan.matchingLines(data, [PiScan.contextRegex])))
            }
        }
        var owner: [PiKey: PiBooking] = [:]
        for (ask, candidates) in bookings {
            let best = candidates.min { a, b in
                if a.asked != b.asked { return !a.asked }
                if a.depth != b.depth { return a.depth < b.depth }
                if a.path != b.path { return pyLess(a.path, b.path) }
                return a.line < b.line
            }!
            owner[ask] = best.booking
        }

        var first: [PiKey: UsageRow] = [:]
        var order: [PiKey] = []
        var holders: [PiKey: [String]] = [:]
        let sortedFound = found.sorted { a, b in
            if a.index != b.index { return a.index < b.index }
            if a.path != b.path { return pyLess(a.path, b.path) }
            if a.line != b.line { return a.line < b.line }
            return a.seq < b.seq
        }
        for item in sortedFound {
            if first[item.key] == nil {
                // A typed prompt is its own message, so it counts once by its own key
                // however it was booked: a fork can copy one its parent left
                // unanswered and answer it, on a reply the parent never had and on
                // another provider too. The oldest session's answer books it, else
                // its booking unanswered, whichever collector that is.
                let mine = PiBooking(key: item.key, provider: item.row.provider, model: item.row.model)
                var row = item.row
                row.prompts -= item.asks.filter { owner[$0] != mine }.count
                first[item.key] = row
                order.append(item.key)
            }
            if !(holders[item.key] ?? []).contains(item.path) { holders[item.key, default: []].append(item.path) }
        }

        // Resolved after the scan, so the walk's file order cannot decide which
        // copy of a forked message counts toward which session.
        var rows: [UsageRow] = []
        for key in order {
            var row = first[key]!
            if row.prompts == 0 && row.inputTokens == 0 && row.outputTokens == 0 && row.cacheRead == 0 && row.cacheWrite == 0 { continue }
            let paths = holders[key]!
            if paths.count > 1 {
                let all = Set(paths)
                let rootsOfCopy = paths.filter { ancestors($0).isDisjoint(with: all) }
                row.session = (rootsOfCopy.isEmpty ? paths : rootsOfCopy).min(by: pyLess)
            }
            rows.append(row)
        }
        return (rows, complete)
    }
}
