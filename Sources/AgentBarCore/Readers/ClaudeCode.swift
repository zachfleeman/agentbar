import CryptoKit
import Darwin
import Foundation

// Claude Code's transcripts under ~/.claude/projects (CLAUDE_CONFIG_DIR),
// read through a per-file index every reader shares.
// Port of collectors.py: claude_code_* (lines ~1595-2340).

public enum ClaudeCode {
    public static var dir: URL {
        Paths.expand(Env.get("CLAUDE_CONFIG_DIR") ?? "~/.claude").resolvingSymlinksInPath()
    }

    /// Where ANTHROPIC_BASE_URL sends Claude Code now: settings.json `env`
    /// wins over the environment, as it does in Claude Code.
    public static func baseURL(_ claudeDir: URL? = nil) -> String {
        let env = obj(readJSON((claudeDir ?? dir).appendingPathComponent("settings.json"))["env"])
        let configured = ccTruthy(env["ANTHROPIC_BASE_URL"]) ? ccStr(env["ANTHROPIC_BASE_URL"]) : ""
        return (configured.isEmpty ? (ProcessInfo.processInfo.environment["ANTHROPIC_BASE_URL"] ?? "") : configured)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What a scan of Claude Code's transcripts was made under, for a
    /// collector's cachedScan(match:): where Claude Code is sent decides whose
    /// its replies are, so a scan only answers for the endpoint it saw.
    public static func scanMatch(_ claudeDir: URL? = nil) -> JSONObject {
        ["claudeCodeEndpoint": Routing.claudeCodeEndpoint(baseURL(claudeDir))]
    }

    // MARK: - The index

    // Transcripts are append-only, and most of the corpus never changes between
    // ticks, so the scan keeps a per-file index: the unique usage records already
    // parsed out of each file plus the byte offset they end at. A file whose size
    // and mtime match the index is not opened; a file that grew is read from the
    // stored offset; anything else (truncated, rewritten, replaced, unknown) is
    // read from the start. Every collector reading Claude Code shares the index,
    // which holds every reply whoever owns it.
    //
    // Version 5 reads token counts and times the way every collector reads them
    // (a count written as a string is no count, an untrusted time skips its line),
    // so an index parsed the older way is read again. Version 6 stops reading a
    // falsy time (0, false, "") as no time at all, which counted it as today.
    // Version 7 keeps the typed prompts too, which are the record's prompts; a
    // reply was counted as one before. Version 8 keys a reply by its request too,
    // and keeps its bare message id and whether a sidechain wrote it. Version 9
    // reads the advisor iterations a reply carries. Version 10 keeps the model
    // that answered each prompt. Version 11 stops counting a built-in local
    // command (/model, /clear, /compact) as a prompt. Version 12 keeps each
    // reply's time and the cost-state totals, which count the requests no reply
    // records.
    public static let indexVersion = 12

    // How much of each end of what was read the index remembers a hash of, so a
    // file replaced or rewritten with more than it had is not mistaken for an
    // append.
    static let indexHeadBytes = 4096

    // What Claude Code puts in a user line that nobody typed: a background task
    // reporting back, a local command's output and its caveat, and the marker an
    // interruption leaves.
    static let machinePrompts = ["<task-notification>", "<local-command-stdout>", "<local-command-stderr>", "<local-command-caveat>", "[Request interrupted"]
    // What a local command's output starts with, which says the command it
    // answers was no prompt.
    static let localOutput = ["<local-command-stdout>", "<local-command-stderr>"]
    // Who sent a prompt, where Claude Code records it (a user line's
    // promptSource, a queued one's origin.kind): the system (a task notification)
    // and another agent are not a person asking.
    static let machineSources: Set<String> = ["system", "task-notification", "peer"]

    /// The index every collector reading `projects` shares.
    public static func indexPath(_ projects: URL) -> URL {
        Paths.cacheRoot.appendingPathComponent("claude-index-\(sha1Hex(projects.path)).json")
    }

    // Records hold local days, so an index is only true in the timezone that
    // wrote it; after a change every transcript is read again.
    static func indexZone() -> [String?] {
        [ProcessInfo.processInfo.environment["TZ"], TimeZone.current.identifier]
    }

    /// One reply's usage: [key, model, day, input, output, cacheRead,
    /// cacheWrite, session, messageId, sidechain, moment] in the index.
    public struct Reply: Codable, Sendable, Equatable {
        public var key: String
        public var model: String
        public var day: String?
        public var input: Int
        public var output: Int
        public var cacheRead: Int
        public var cacheWrite: Int
        public var session: String
        public var messageID: String
        public var sidechain: Bool
        public var moment: Double?

        var counts: [Int] { [input, output, cacheRead, cacheWrite] }

        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            key = try c.decode(String.self)
            model = try c.decode(String.self)
            day = try c.decodeIfPresent(String.self)
            input = try c.decode(Int.self)
            output = try c.decode(Int.self)
            cacheRead = try c.decode(Int.self)
            cacheWrite = try c.decode(Int.self)
            session = try c.decode(String.self)
            messageID = try c.decode(String.self)
            sidechain = try c.decode(Bool.self)
            moment = try c.decodeIfPresent(Double.self)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(key); try c.encode(model)
            if let day { try c.encode(day) } else { try c.encodeNil() }
            try c.encode(input); try c.encode(output); try c.encode(cacheRead); try c.encode(cacheWrite)
            try c.encode(session); try c.encode(messageID); try c.encode(sidechain)
            if let moment { try c.encode(moment) } else { try c.encodeNil() }
        }

        init(key: String, model: String, day: String?, input: Int, output: Int, cacheRead: Int, cacheWrite: Int,
             session: String, messageID: String, sidechain: Bool, moment: Double?) {
            self.key = key; self.model = model; self.day = day; self.input = input; self.output = output
            self.cacheRead = cacheRead; self.cacheWrite = cacheWrite; self.session = session
            self.messageID = messageID; self.sidechain = sidechain; self.moment = moment
        }
    }

    /// One typed prompt: [key, day, session, model], the model of the first
    /// reply after it (nil until one is read). A class: the prompts still
    /// waiting for their reply are the same objects the entry holds.
    public final class Prompt: Codable, @unchecked Sendable {
        public let key: String
        public let day: String?
        public let session: String
        public var model: String?

        init(key: String, day: String?, session: String, model: String?) {
            self.key = key; self.day = day; self.session = session; self.model = model
        }

        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            key = try c.decode(String.self)
            day = try c.decodeIfPresent(String.self)
            session = try c.decode(String.self)
            model = try c.decodeIfPresent(String.self)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(key)
            if let day { try c.encode(day) } else { try c.encodeNil() }
            try c.encode(session)
            if let model { try c.encode(model) } else { try c.encodeNil() }
        }

        func copy() -> Prompt { Prompt(key: key, day: day, session: session, model: model) }
    }

    /// One cost-state line: [lineage, session, day, moment, {model: [input,
    /// output, cacheRead, cacheWrite]}], its totals at the time of the last
    /// line before it.
    public struct Cost: Codable, Sendable, Equatable {
        public var lineage: String
        public var session: String
        public var day: String?
        public var moment: Double?
        public var models: [String: [Int]]

        init(lineage: String, session: String, day: String?, moment: Double?, models: [String: [Int]]) {
            self.lineage = lineage; self.session = session; self.day = day; self.moment = moment; self.models = models
        }

        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            lineage = try c.decode(String.self)
            session = try c.decode(String.self)
            day = try c.decodeIfPresent(String.self)
            moment = try c.decodeIfPresent(Double.self)
            models = try c.decode([String: [Int]].self)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(lineage); try c.encode(session)
            if let day { try c.encode(day) } else { try c.encodeNil() }
            if let moment { try c.encode(moment) } else { try c.encodeNil() }
            try c.encode(models)
        }
    }

    /// One transcript's index entry.
    public struct Entry: Codable, Sendable {
        public var size: Int64
        public var file: [Int64]
        public var mtime: Int64
        public var head: String
        public var offset: Int
        public var lines: Int
        public var records: [Reply]
        public var prompts: [Prompt]
        public var costs: [Cost]
        public var stamp: String?
    }

    struct IndexFile: Codable {
        var version: Int
        var zone: [String?]
        var files: [String: Entry]
    }

    static func loadIndex(_ url: URL) -> [String: Entry] {
        guard let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(IndexFile.self, from: data),
              index.version == indexVersion, index.zone == indexZone() else { return [:] }
        return index.files
    }

    /// Which index file is there now: a write replaces it whole.
    static func indexStamp(_ url: URL) -> [Int64]? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return [Int64(info.st_ino), mtimeNs(info), Int64(info.st_size)]
    }

    static func mtimeNs(_ info: stat) -> Int64 {
        Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    }

    // MARK: - Lines

    /// Whether a transcript line is a prompt a person sent: a main-thread user
    /// message that isn't a tool's result, Claude Code's own (isMeta), a
    /// compaction summary, or a subagent's (isSidechain); or a prompt typed while
    /// a turn was running, which Claude Code queues into the turn as a
    /// queued_command attachment rather than a user line.
    public static func typedPrompt(_ line: JSONObject) -> Bool {
        if ccTruthy(line["isMeta"]) || ccTruthy(line["isSidechain"]) || ccTruthy(line["isCompactSummary"]) { return false }
        if line["type"] as? String == "attachment" {
            guard let queued = line["attachment"] as? JSONObject, queued["type"] as? String == "queued_command",
                  queued["commandMode"] as? String == "prompt", !ccTruthy(queued["isMeta"]) else { return false }
            if let origin = queued["origin"] as? JSONObject, let kind = origin["kind"] as? String, machineSources.contains(kind) {
                return false
            }
            return true
        }
        if line["type"] as? String != "user" { return false }
        if let source = line["promptSource"] as? String, machineSources.contains(source) { return false }
        guard let text = userText(line) else { return false }
        let stripped = ccLstrip(text)
        return !machinePrompts.contains { stripped.hasPrefix($0) }
    }

    /// The text of a user line, nil for a tool's result or no content.
    static func userText(_ line: JSONObject) -> String? {
        let content = obj(line["message"])["content"]
        if let text = content as? String { return text }
        if let list = content as? [Any] {
            let blocks = list.compactMap { $0 as? JSONObject }
            if blocks.isEmpty || blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return nil }
            if let block = blocks.first(where: { $0["type"] as? String == "text" }) {
                return ccTruthy(block["text"]) ? ccStr(block["text"]) : ""
            }
            return ""
        }
        return nil
    }

    /// The uuid of the command a transcript line is the local output of. A
    /// built-in that runs on its own (/model, /clear, /compact, /exit) answers its
    /// `<command-name>` line with a `<local-command-stdout>` or `-stderr` child,
    /// a user line or a `local_command` system line, and asks the model nothing;
    /// a custom command or skill expands into a prompt instead, and has none.
    public static func localCommand(_ line: JSONObject) -> String? {
        let text: String?
        switch line["type"] as? String {
        case "system": text = line["content"] as? String
        case "user": text = userText(line)
        default: return nil
        }
        guard let text, let parent = line["parentUuid"] as? String else { return nil }
        let stripped = ccLstrip(text)
        return localOutput.contains { stripped.hasPrefix($0) } ? parent : nil
    }

    /// (trusted, day) of a transcript line. A line with no time is today's,
    /// kept as nil so the index stays true past midnight; one whose time can't
    /// be trusted counts nowhere. A time of 0, false or "" is present and
    /// untrusted, not missing.
    static func lineDay(_ parsed: JSONObject, _ message: JSONObject) -> (trusted: Bool, day: String?) {
        var timestamp = ccPresent(parsed["timestamp"])
        if timestamp == nil { timestamp = ccPresent(message["timestamp"]) }
        guard let timestamp else { return (true, nil) }
        let day = localDay(timestamp)
        return (day != nil, day)
    }

    /// When a trusted transcript time was, as epoch seconds, to put a reply
    /// before or after a cost-state line (nil for no time).
    static func moment(_ raw: Any?) -> Double? {
        guard var value = ccPresent(raw), !isJSONBool(value) else { return nil }
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, t.count <= 20, t.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Double(t) { value = NSNumber(value: n) }
        }
        if jsonNumber(value) != nil || value is Int || value is Double {
            let seconds = Double(number(value)).rounded(.down)
            return seconds > 10_000_000_000 ? seconds / 1000 : seconds
        }
        guard let s = value as? String else { return nil }
        return ISOTime.parse(s.trimmingCharacters(in: .whitespacesAndNewlines))?.timeIntervalSince1970
    }

    // Claude Code 2.1.308 and later write a `cost-state` line when a process
    // saves its running cost: `startTime` names the process's cost lineage,
    // which a resume or `--fork-session` carries on, and `modelUsage` holds what
    // each model has used in it so far, the requests no reply line records
    // (a compaction, the session title, a side query) included. Its model names
    // carry the context window as a suffix the replies don't.
    static func costState(_ parsed: JSONObject) -> (lineage: String, models: [String: [Int]])? {
        guard let usage = parsed["modelUsage"] as? JSONObject, let start = ccPresent(parsed["startTime"]),
              !isJSONBool(start), !(start is JSONObject), !(start is [Any]), ccStr(start) != "" else { return nil }
        var models: [String: [Int]] = [:]
        for (name, value) in usage {
            guard let counts = value as? JSONObject else { continue }
            let tokens = [
                usageTokens(counts, "inputTokens", "input_tokens"),
                usageTokens(counts, "outputTokens", "output_tokens"),
                usageTokens(counts, "cacheReadInputTokens", "cache_read_input_tokens"),
                usageTokens(counts, "cacheCreationInputTokens", "cache_creation_input_tokens"),
            ]
            // One model under both names is two counters of the same model.
            var model = name
            if model.lowercased().hasSuffix("[1m]") { model.removeLast(4) }
            var held = models[model] ?? [0, 0, 0, 0]
            for kind in 0..<4 { held[kind] += tokens[kind] }
            models[model] = held
        }
        return (ccStr(start), models)
    }

    // MARK: - Reading one transcript

    struct Unreadable: Error, CustomStringConvertible {
        let description: String
    }

    /// What was already read, by its first and last few kilobytes: a transcript
    /// rewritten in place rather than appended to changes one or the other.
    static func digest(_ bytes: UnsafeRawBufferPointer, _ length: Int) -> String {
        var hash = Insecure.SHA1()
        let count = bytes.count
        let head = min(length, indexHeadBytes)
        hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[0..<min(head, count)]))
        let start = min(max(0, length - indexHeadBytes), count)
        hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[start..<min(start + head, count)]))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static let needleTimestamp = Array(#""timestamp":"#.utf8)
    static let prefilter: [[UInt8]] = [#""usage":"#, #""user""#, #""queued_command""#, "<local-command-std", #""cost-state""#].map { Array($0.utf8) }

    static func find(_ base: UnsafeRawPointer, _ length: Int, _ needle: [UInt8]) -> Int? {
        needle.withUnsafeBytes { n in
            guard let hit = memmem(base, length, n.baseAddress!, n.count) else { return nil }
            return base.distance(to: UnsafeRawPointer(hit))
        }
    }

    /// The last `"timestamp":` in a line, as rfind finds it.
    static func lastTimestamp(_ base: UnsafeRawPointer, _ length: Int) -> Int? {
        var found: Int?
        var from = 0
        while from < length, let at = find(base + from, length - from, needleTimestamp) {
            found = from + at
            from += at + 1
        }
        return found
    }

    /// A line's own time, the last `timestamp` it holds (Claude Code writes it
    /// after the message): `"timestamp":\s*"([^"\\]{1,64})"` at `at`.
    static func stampValue(_ base: UnsafeRawPointer, _ length: Int, _ at: Int) -> String? {
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var i = at + needleTimestamp.count
        while i < length, [0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C].contains(bytes[i]) { i += 1 }
        guard i < length, bytes[i] == 0x22 else { return nil }
        i += 1
        let start = i
        while i < length, bytes[i] != 0x22, bytes[i] != 0x5C { i += 1 }
        guard i < length, bytes[i] == 0x22, (1...64).contains(i - start) else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: base + start, count: i - start), as: UTF8.self)
    }

    /// The index entry for one transcript, reusing `entry` where the file only
    /// grew. A `day` is nil, and a `moment` (epoch seconds) too, when the line
    /// carries no timestamp.
    public static func readTranscript(_ url: URL, _ entry: Entry?) throws -> Entry {
        let path = url.path
        var info = stat()
        guard stat(path, &info) == 0 else { throw Unreadable(description: "\(path): \(String(cString: strerror(errno)))") }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw Unreadable(description: "\(path): not a regular file") }
        let size = Int64(info.st_size)
        let mtime = mtimeNs(info)
        let file = [Int64(info.st_dev), Int64(info.st_ino)]

        if let entry, entry.size == size, entry.mtime == mtime { return entry }

        let data: Data
        do { data = try Data(contentsOf: url, options: .alwaysMapped) } catch {
            throw Unreadable(description: "\(path): \(error.localizedDescription)")
        }

        return data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Entry in
            var records: [Reply] = []
            var prompts: [Prompt] = []
            var costs: [Cost] = []
            var stamp: String?
            var offset = 0
            var lineNumber = 0

            // Only the same file, grown past what was read with what was read
            // still in place, is an append. A transcript replaced by a larger one
            // is a new file, and one rewritten in place has a different start or end.
            if let entry, size > entry.size, entry.file == file, entry.offset <= buffer.count,
               entry.head == digest(buffer, entry.offset) {
                records = entry.records
                prompts = entry.prompts.map { $0.copy() }
                costs = entry.costs
                stamp = entry.stamp
                offset = entry.offset
                lineNumber = entry.lines
            }

            // A streamed response is several lines sharing one message id, and the
            // first line's output_tokens is a placeholder while the last carries the
            // real count. Keep each message's line with the highest output count (the
            // last one read wins a tie), whole: a response that fell back to another
            // model mid-stream has lines that are separate snapshots, and mixing fields
            // across them over-counts cache tokens and credits the wrong model.
            var positions: [String: Int] = [:]
            for (index, record) in records.enumerated() { positions[record.key] = index }
            var prompted = Set(prompts.map(\.key))
            // Prompts still waiting for their reply, which says who answered them.
            var unanswered = prompts.filter { $0.model == nil }
            // The last line holding a time: whether one was seen since the last
            // cost-state, and the time it held (nil when it held none readable).
            var stamped: (seen: Bool, value: String?) = (false, nil)
            func lastStamp() -> String? { stamped.seen ? (stamped.value ?? stamp) : stamp }

            guard let base = buffer.baseAddress else {
                return Entry(size: size, file: file, mtime: mtime, head: digest(buffer, offset), offset: offset,
                             lines: lineNumber, records: records, prompts: prompts, costs: costs, stamp: lastStamp())
            }
            let total = buffer.count

            while offset < total {
                guard let newline = memchr(base + offset, 0x0A, total - offset) else {
                    // A line still being written; pick it up whole next time.
                    break
                }
                let lineStart = offset
                let lineLength = base.distance(to: UnsafeRawPointer(newline)) - lineStart + 1
                let line = base + lineStart
                offset += lineLength
                lineNumber += 1

                // A cost-state line carries no time of its own: it was written when
                // the line before it was, read only when one turns up.
                if let at = lastTimestamp(line, lineLength) {
                    stamped = (true, stampValue(line, lineLength, at))
                }

                // Cheap pre-filter before JSON parsing keeps files with unrelated
                // lines inexpensive.
                if !prefilter.contains(where: { find(line, lineLength, $0) != nil }) { continue }

                let raw = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: line), count: lineLength, deallocator: .none)
                var parsedAny = try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])
                if parsedAny == nil {
                    let repaired = Data(String(decoding: raw, as: UTF8.self).utf8)
                    parsedAny = try? JSONSerialization.jsonObject(with: repaired, options: [.fragmentsAllowed])
                }
                // A line of JSON that isn't an object is a bad row, not a bad file.
                guard let parsed = parsedAny as? JSONObject else { continue }

                let message = parsed["message"] as? JSONObject ?? [:]
                let type = parsed["type"] as? String

                if type == "cost-state" {
                    stamp = lastStamp()
                    stamped = (false, nil)
                    let day = stamp.flatMap { localDay($0) }
                    if let cost = costState(parsed), stamp == nil || day != nil {
                        let session = ccTruthy(parsed["sessionId"]) ? ccStr(parsed["sessionId"]) : path
                        costs.append(Cost(lineage: cost.lineage, session: session, day: day, moment: moment(stamp), models: cost.models))
                    }
                    continue
                }

                // A prompt copied into a resumed or forked transcript keeps its uuid,
                // so the uuid counts it once.
                // A local command's output takes back the prompt its command line
                // looked like.
                if let command = localCommand(parsed) {
                    if let index = prompts.firstIndex(where: { $0.key == command }) {
                        let held = prompts.remove(at: index)
                        unanswered.removeAll { $0 === held }
                    }
                    continue
                }

                if type == "user" || type == "attachment" {
                    if typedPrompt(parsed) {
                        let (trusted, day) = lineDay(parsed, message)
                        let key = ccTruthy(parsed["uuid"]) ? ccStr(parsed["uuid"]) : "\(path):\(lineNumber)"
                        if trusted && !prompted.contains(key) {
                            prompted.insert(key)
                            let session = ccTruthy(parsed["sessionId"]) ? ccStr(parsed["sessionId"]) : path
                            let prompt = Prompt(key: key, day: day, session: session, model: nil)
                            prompts.append(prompt)
                            unanswered.append(prompt)
                        }
                    }
                    continue
                }

                if type != "assistant" && message["role"] as? String != "assistant" { continue }

                let usageValue = ccTruthy(message["usage"]) ? message["usage"] : parsed["usage"]
                guard let usage = usageValue as? JSONObject else { continue }

                // One response is one message id and one request id, across every
                // transcript a copy of it lands in: a gateway can reuse a message id for
                // every response it serves, and only the request tells those apart.
                let messageID = ccFirstTruthy(message["id"], parsed["messageId"]).map(ccStr) ?? ""
                let requestID = ccTruthy(parsed["requestId"]) ? ccStr(parsed["requestId"]) : ""
                let key: String
                if !messageID.isEmpty {
                    key = requestID.isEmpty ? messageID : "\(messageID):\(requestID)"
                } else {
                    let tail = ccTruthy(parsed["uuid"]) ? ccStr(parsed["uuid"]) : (requestID.isEmpty ? String(lineNumber) : requestID)
                    key = "\(path):\(tail)"
                }

                let (trusted, day) = lineDay(parsed, message)
                if !trusted { continue }
                let when = day == nil ? nil : moment(ccPresent(parsed["timestamp"]) ?? message["timestamp"])

                // An advisor the model consulted is billed apart, under its own model:
                // Claude Code prices each `advisor_message` iteration on its own, and the
                // reply's top-level usage is the main model's alone.
                let session = ccTruthy(parsed["sessionId"]) ? ccStr(parsed["sessionId"]) : path
                let sidechain = isJSONBool(parsed["isSidechain"]) && (parsed["isSidechain"] as? Bool == true)
                let model = ccFirstTruthy(message["model"], parsed["model"]).map(ccStr) ?? "claude"
                var served: [(key: String, id: String, model: String, counts: JSONObject)] = [(key, messageID, model, usage)]
                for (index, item) in arr(usage["iterations"]).enumerated() {
                    if let iteration = item as? JSONObject, iteration["type"] as? String == "advisor_message", ccTruthy(iteration["model"]) {
                        served.append(("\(key):advisor:\(index)", messageID.isEmpty ? "" : "\(messageID):advisor:\(index)",
                                       ccStr(iteration["model"]), iteration))
                    }
                }

                for item in served {
                    let input = usageTokens(item.counts, "input_tokens", "inputTokens")
                    let output = usageTokens(item.counts, "output_tokens", "outputTokens")
                    let cacheRead = usageTokens(item.counts, "cache_read_input_tokens", "cacheReadInputTokens")
                    let cacheWrite = usageTokens(item.counts, "cache_creation_input_tokens", "cacheCreationInputTokens")
                    if input + output + cacheRead + cacheWrite <= 0 { continue }

                    // The first reply a model spent tokens on says who answered the
                    // prompts before it: not a subagent's, which answers the subagent,
                    // and not one Claude Code made up itself (`<synthetic>`, no tokens).
                    if item.key == key && !sidechain {
                        for prompt in unanswered { prompt.model = item.model }
                        unanswered.removeAll()
                    }

                    let held = positions[item.key]
                    if let held, output < records[held].output { continue }

                    let record = Reply(key: item.key, model: item.model, day: day, input: input, output: output, cacheRead: cacheRead,
                                       cacheWrite: cacheWrite, session: session, messageID: item.id, sidechain: sidechain, moment: when)
                    if let held {
                        records[held] = record
                    } else {
                        positions[item.key] = records.count
                        records.append(record)
                    }
                }
            }

            return Entry(size: size, file: file, mtime: mtime, head: digest(buffer, offset), offset: offset,
                         lines: lineNumber, records: records, prompts: prompts, costs: costs, stamp: lastStamp())
        }
    }

    // MARK: - Reading every transcript

    /// Whether `index` holds every transcript in `files` as it is now, and no
    /// other, so nothing needs reading.
    static func indexFresh(_ index: [String: Entry], _ files: [URL]) -> Bool {
        if index.count != files.count { return false }
        for url in files {
            var info = stat()
            guard let entry = index[url.path], stat(url.path, &info) == 0 else { return false }
            if entry.size != Int64(info.st_size) || entry.mtime != mtimeNs(info) { return false }
        }
        return true
    }

    /// Each transcript's index entry, reusing `previous`, the order they were
    /// read in, whether every one could be read, and whether any changed.
    static func readTranscripts(_ files: [URL], _ previous: [String: Entry]) -> (current: [String: Entry], order: [String], complete: Bool, changed: Bool) {
        var current: [String: Entry] = [:]
        var order: [String] = []
        var unreadable = 0
        var examples: [String] = []
        var changed = false
        for url in files {
            let key = url.path
            do {
                let before = previous[key]
                let entry = try readTranscript(url, before)
                if before == nil || before!.size != entry.size || before!.mtime != entry.mtime || before!.offset != entry.offset { changed = true }
                current[key] = entry
            } catch {
                unreadable += 1
                if examples.count < 3 { examples.append(String(describing: error)) }
                // What was read before is still true of the file.
                if let before = previous[key] { current[key] = before }
            }
            if current[key] != nil { order.append(key) }
        }
        if unreadable > 0 {
            warn("Ignoring \(unreadable) unreadable Claude project files (examples: \(examples.joined(separator: "; ")))", collector: "claude-code")
        }
        if Set(current.keys) != Set(previous.keys) { changed = true }
        return (current, order, unreadable == 0, changed)
    }

    /// Every `*.jsonl` under `projects`, sorted by path.
    static func transcripts(_ projects: URL) -> [URL] {
        guard Paths.isDir(projects),
              let walker = FileManager.default.enumerator(at: projects, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return [] }
        var files: [URL] = []
        for case let url as URL in walker where url.lastPathComponent.hasSuffix(".jsonl") {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            files.append(url.standardizedFileURL)
        }
        return files.sorted { $0.path < $1.path }
    }

    // MARK: - Usage

    /// Where the index is: the one every collector shares for `projects`, none
    /// (read every transcript without one), or a given file.
    public enum Index: Sendable {
        case shared
        case none
        case at(URL)
    }

    /// The rows (replies, cost-state extras, typed prompts, sessions in use)
    /// `owner` bills, and whether every transcript was read.
    public static func usage(owner: String, projects: URL? = nil, baseURL: String? = nil, reread: Bool = false) -> (rows: [UsageRow], complete: Bool) {
        usage(owner: owner, projects: projects, index: .shared, baseURL: baseURL, reread: reread)
    }

    /// The Claude Code usage `owner` counts, and whether every transcript was
    /// read: one that can't be read keeps what was read of it before, and a scan
    /// missing the rest is not one to cache. The rows are each reply once (with
    /// no prompts of its own), each typed prompt once (no tokens), and a tokenless
    /// row for every session in use on a day, for Stats.addRow(). A prompt's row
    /// names the model that answered it ("" for none yet), so a collector that
    /// keeps some models alone can keep their prompts alone too.
    ///
    /// `projects` defaults to the Claude Code home's projects/, `index` to the
    /// index every collector shares there, and `baseURL` to where Claude Code is
    /// sent now. `reread` reads every transcript from the start and replaces the
    /// index, which other collectors keep reading meanwhile. Every reply is
    /// deduplicated across transcripts before Routing.claudeCodeOwner splits
    /// them, so a reply a fork copied lands once, under one owner.
    public static func usage(owner: String, projects: URL?, index: Index, baseURL: String? = nil, reread: Bool = false) -> (rows: [UsageRow], complete: Bool) {
        let projects = projects ?? dir.appendingPathComponent("projects")
        let baseURL = baseURL ?? self.baseURL(projects.deletingLastPathComponent())
        let indexFile: URL?
        switch index {
        case .shared: indexFile = indexPath(projects)
        case .none: indexFile = nil
        case .at(let url): indexFile = url
        }
        // Every collector reading Claude Code runs at once (the refresh runs one
        // per agent), so one of them brings the index up to date while the
        // others wait on its lock and then find nothing left to read. An index
        // that already answers for every transcript is read without waiting.
        // Sorted by path (upstream walks directory order): when one API message
        // shows up in several transcripts with the same output count, the last
        // file visited wins, and the numbers must not move between runs.
        let files = transcripts(projects)
        var current: [String: Entry]
        var order: [String]
        var complete: Bool
        if let indexFile {
            let lockFile = indexFile.deletingLastPathComponent().appendingPathComponent(indexFile.lastPathComponent + ".lock")
            func build(_ previous: [String: Entry]) -> ([String: Entry], [String], Bool) {
                let (current, order, complete, changed) = readTranscripts(files, previous)
                if changed {
                    do {
                        let payload = IndexFile(version: indexVersion, zone: indexZone(), files: current)
                        var data = try JSONEncoder().encode(payload)
                        data.append(0x0A)
                        try writeAtomically(indexFile, data)
                    } catch {
                        warn("could not write the Claude scan index \(indexFile.path) (\(error))", collector: "claude-code")
                    }
                }
                return (current, order, complete)
            }
            let loaded = indexStamp(indexFile)
            var previous = reread ? [:] : loadIndex(indexFile)
            var built: ([String: Entry], [String], Bool)?
            if reread || !indexFresh(previous, files) {
                withExclusiveLock(lockFile) {
                    if reread || indexStamp(indexFile) == loaded { built = build(previous) }
                }
                // Whoever held the lock wrote the index meanwhile, most likely all
                // this reader needs.
                if built == nil {
                    previous = loadIndex(indexFile)
                    if !indexFresh(previous, files) {
                        withExclusiveLock(lockFile) { built = build(loadIndex(indexFile)) }
                    }
                }
            }
            // An index fresh for every transcript read them all.
            (current, order, complete) = built ?? (previous, files.map(\.path), true)
        } else {
            let read = readTranscripts(files, [:])
            (current, order, complete) = (read.current, read.order, read.complete)
        }
        return (rows(owner: owner, current: current, order: order, baseURL: baseURL), complete)
    }

    struct ActiveKey: Hashable { let day: String?; let session: String; let model: String }
    struct ParentKey: Hashable { let id: String; let session: String; let counts: [Int] }

    static func rows(owner: String, current: [String: Entry], order: [String], baseURL: String) -> [UsageRow] {
        var owners: [String?: String?] = [:]
        func ours(_ model: String?) -> Bool {
            if owners[model] == nil { owners[model] = .some(Routing.claudeCodeOwner(model, baseURL: baseURL)) }
            return owners[model]! == owner
        }

        // One API message can show up in several transcripts (a resumed session
        // carries the earlier ones). As within a file, the record with the highest
        // output count wins, the last one visited breaking a tie. Only the tokens
        // are deduplicated: every transcript holding a reply on a day was a session
        // in use that day, so a fork that copied a session's replies never takes
        // that session out of the count.
        var seen: [Reply] = []
        var seenAt: [String: Int] = [:]
        // When a reply was first written, whichever copy of it counts.
        var earliest: [String: Double] = [:]
        var active = Set<ActiveKey>()
        for key in order {
            for record in current[key]?.records ?? [] {
                if ours(record.model) { active.insert(ActiveKey(day: record.day, session: record.session, model: record.model)) }
                if let moment = record.moment, moment < (earliest[record.key] ?? .infinity) { earliest[record.key] = moment }
                if let held = seenAt[record.key] {
                    if record.output < seen[held].output { continue }
                    seen[held] = record
                } else {
                    seenAt[record.key] = seen.count
                    seen.append(record)
                }
            }
        }

        // A sidechain (a /btw side question) replays its parent's messages whole
        // under new request ids; the parent's own copy is the one that counts. A
        // subagent's own reply is a request of its own, which a gateway reusing one
        // message id can still give its parent's id, so only a whole copy is one.
        let parents = Set(seen.filter { !$0.messageID.isEmpty && !$0.sidechain }.map { ParentKey(id: $0.messageID, session: $0.session, counts: $0.counts) })
        let scanDay = Day.today
        var rows: [UsageRow] = []
        var replies: [Reply] = []
        for record in seen {
            if record.sidechain && parents.contains(ParentKey(id: record.messageID, session: record.session, counts: record.counts)) { continue }
            replies.append(record)
            if ours(record.model) {
                rows.append(UsageRow(day: record.day ?? scanDay, session: record.session, provider: owner, model: record.model, input: record.input,
                                     output: record.output, cacheRead: record.cacheRead, cacheWrite: record.cacheWrite, prompts: 0))
            }
        }
        for extra in unrecorded(current: current, order: order, replies: replies, earliest: earliest) where ours(extra.model) {
            rows.append(UsageRow(day: extra.day ?? scanDay, session: extra.session, provider: owner, model: extra.model, input: extra.counts[0],
                                 output: extra.counts[1], cacheRead: extra.counts[2], cacheWrite: extra.counts[3], prompts: 0))
        }

        // A prompt is what a person typed, not each API request a tool loop makes,
        // so replies carry no prompts and the typed ones are counted on their own,
        // once each across transcripts, under whoever answered them.
        var typed: [Prompt] = []
        var typedKeys = Set<String>()
        for key in order {
            for prompt in current[key]?.prompts ?? [] {
                if ours(prompt.model) { active.insert(ActiveKey(day: prompt.day, session: prompt.session, model: prompt.model ?? "")) }
                if typedKeys.insert(prompt.key).inserted { typed.append(prompt) }
            }
        }
        for prompt in typed where ours(prompt.model) {
            rows.append(UsageRow(day: prompt.day ?? scanDay, session: prompt.session, provider: owner, model: prompt.model ?? "",
                                 input: 0, output: 0, cacheRead: 0, cacheWrite: 0, prompts: 1))
        }
        let sessions = active.sorted { a, b in
            let (ad, bd) = (a.day ?? "None", b.day ?? "None")
            if ad != bd { return ad < bd }
            if a.session != b.session { return a.session < b.session }
            return a.model < b.model
        }
        for item in sessions {
            rows.append(UsageRow(day: item.day ?? scanDay, session: item.session, provider: owner, model: item.model,
                                 input: 0, output: 0, cacheRead: 0, cacheWrite: 0, prompts: 0))
        }
        return rows
    }

    /// What the cost-state lines say was used beyond the replies, as (day,
    /// session, model, [input, output, cacheRead, cacheWrite]): the requests no
    /// reply line records, a compaction's, the session title's, a side query's.
    ///
    /// A cost lineage (one `startTime`) holds every session that carried it on,
    /// forks included, so each is counted once: its cost-states are taken in
    /// time order, each against every reply of its sessions written by then
    /// (subagents' included, which run under their parent's session), and only
    /// what one says beyond the most already counted is new, on that cost-state's
    /// day. A fork's total includes its parent's, and the parent's own replies
    /// are among those it is held against, so the parent is never counted twice;
    /// two branches that both went on are held against each other's replies too,
    /// which can only count too little. Nor can a model name the replies don't
    /// use add anything: no more counts, kind by kind, than the whole cost-state
    /// says beyond all the replies.
    static func unrecorded(current: [String: Entry], order: [String], replies: [Reply], earliest: [String: Double])
        -> [(day: String?, session: String, model: String, counts: [Int])] {
        var lineages: [String: [Cost]] = [:]
        var lineageOrder: [String] = []
        for key in order {
            for cost in current[key]?.costs ?? [] {
                if lineages[cost.lineage] == nil { lineageOrder.append(cost.lineage) }
                lineages[cost.lineage, default: []].append(cost)
            }
        }
        if lineages.isEmpty { return [] }

        var bySession: [String: [(moment: Double, model: String, counts: [Int])]] = [:]
        for record in replies {
            // A reply with no time is held against every cost-state.
            bySession[record.session, default: []].append((earliest[record.key] ?? -.infinity, record.model, record.counts))
        }

        struct Slot: Hashable { let day: String?; let session: String; let model: String }
        var unrecorded: [Slot: [Int]] = [:]
        var slotOrder: [Slot] = []
        for lineage in lineageOrder {
            var events = lineages[lineage]!
            var sessions: [String] = []
            for event in events where !sessions.contains(event.session) { sessions.append(event.session) }
            let lineageReplies = sessions.flatMap { bySession[$0] ?? [] }.enumerated()
                .sorted { $0.element.moment != $1.element.moment ? $0.element.moment < $1.element.moment : $0.offset < $1.offset }
                .map(\.element)
            // A cost-state with no time is the last, held against every reply.
            events = events.enumerated().sorted {
                let (a, b) = ($0.element.moment ?? .infinity, $1.element.moment ?? .infinity)
                return a != b ? a < b : $0.offset < $1.offset
            }.map(\.element)
            var replied: [String: [Int]] = [:]
            var repliedTotal = [0, 0, 0, 0]
            var counted: [String: [Int]] = [:]
            var position = 0
            for event in events {
                let until = event.moment ?? .infinity
                while position < lineageReplies.count && lineageReplies[position].moment <= until {
                    let reply = lineageReplies[position]
                    var held = replied[reply.model] ?? [0, 0, 0, 0]
                    for kind in 0..<4 {
                        held[kind] += reply.counts[kind]
                        repliedTotal[kind] += reply.counts[kind]
                    }
                    replied[reply.model] = held
                    position += 1
                }
                let models = event.models.keys.sorted()
                var beyond: [String: [Int]] = [:]
                for model in models {
                    let totals = event.models[model]!
                    let done = replied[model] ?? [0, 0, 0, 0]
                    beyond[model] = (0..<4).map { max(0, (totals.count > $0 ? totals[$0] : 0) - done[$0]) }
                }
                for kind in 0..<4 {
                    let all = models.reduce(0) { $0 + (event.models[$1]!.count > kind ? event.models[$1]![kind] : 0) }
                    let room = max(0, all - repliedTotal[kind])
                    let claimed = beyond.values.reduce(0) { $0 + $1[kind] }
                    if claimed > room {
                        for model in models {
                            // extra * room // claimed, without overflowing.
                            let product = beyond[model]![kind].multipliedFullWidth(by: room)
                            beyond[model]![kind] = claimed.dividingFullWidth((product.high, product.low)).quotient
                        }
                    }
                }
                for model in models {
                    let extra = beyond[model]!
                    let done = counted[model] ?? [0, 0, 0, 0]
                    let new = (0..<4).map { max(0, extra[$0] - done[$0]) }
                    if new.contains(where: { $0 != 0 }) {
                        counted[model] = (0..<4).map { max(done[$0], extra[$0]) }
                        let slot = Slot(day: event.day, session: event.session, model: model)
                        if unrecorded[slot] == nil { slotOrder.append(slot); unrecorded[slot] = [0, 0, 0, 0] }
                        for kind in 0..<4 { unrecorded[slot]![kind] += new[kind] }
                    }
                }
            }
        }
        return slotOrder.map { ($0.day, $0.session, $0.model, unrecorded[$0]!) }
    }
}

// MARK: - Python truthiness, for reading Claude Code's lines as upstream does

/// A value Python reads as true: not None, False, 0, "", [] or {}.
private func ccTruthy(_ value: Any?) -> Bool {
    switch value {
    case nil, is NSNull: return false
    case let s as String: return !s.isEmpty
    case let n as NSNumber: return isJSONBool(n) ? n.boolValue : n.doubleValue != 0
    case let d as [String: Any]: return !d.isEmpty
    case let a as [Any]: return !a.isEmpty
    default: return true
    }
}

/// The first value Python's `a or b` keeps, nil when none is truthy.
private func ccFirstTruthy(_ values: Any?...) -> Any? { values.first { ccTruthy($0) } ?? nil }

/// A value that is there: not missing and not JSON null.
private func ccPresent(_ value: Any?) -> Any? {
    guard let value, !(value is NSNull) else { return nil }
    return value
}

/// Python's str() of a JSON value.
private func ccStr(_ value: Any?) -> String {
    switch value {
    case nil, is NSNull: return "None"
    case let s as String: return s
    case let n as NSNumber where isJSONBool(n): return n.boolValue ? "True" : "False"
    case let n as NSNumber: return n.stringValue
    default: return String(describing: value!)
    }
}

/// Python's str.ccLstrip(): leading whitespace removed.
private func ccLstrip(_ text: String) -> Substring {
    text.drop { $0.isWhitespace }
}
