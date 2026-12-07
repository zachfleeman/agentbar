import CryptoKit
import Foundation

// Codex rollouts under $CODEX_HOME/sessions (last 30 days), shared by every
// collector Codex can be routed to. Port of collectors.py codex_* (~2344-3040).
//
// Codex CLI fronts any OpenAI-compatible backend: the built-in `openai`
// provider, `--oss`'s local daemon, or a custom model_provider in
// config.toml. A rollout names only its provider's id, so which collector
// bills it is read from the config's base URLs (codex_route_owner).

public enum Codex {
    /// The Codex collector counts rollouts on the built-in provider, and ones
    /// too old to name a provider at all.
    public static let nativeProvider = "openai"

    /// Codex rollouts are read back this far, matching the Codex collector.
    public static let windowDays = 30

    /// Per-file totals of Codex rollouts survive between runs, so a rescan only
    /// reads the files that changed. Bumping it retires every older record
    /// (upstream's history: 2 dropped totals cached while an untrusted time
    /// counted on the file's day, 3 every request counted as a prompt, 4 the
    /// responses only token_usage_record lines name, 5 records with no session,
    /// 6 built-in rollouts left unread silently, 7 a switched-to model's first
    /// requests booked to the model before it, 8 no turns read from a rollout
    /// naming no session_meta). AgentBar's cache is its own file, never
    /// upstream's, so it starts at upstream's current version.
    public static let rolloutSchema = 8

    static let markers = [
        "\"token_count\"", "\"token_usage_record\"", "\"turn_context\"", "\"thread_settings_applied\"",
        "\"session_meta\"", "\"user_message\"", "\"UserMessage\"",
    ]
    static let markerBytes = markers.map { Array($0.utf8) }

    /// What a token_usage_record's running total is compared by.
    static let usageFields = ["input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens",
                              "reasoning_output_tokens", "total_tokens"]

    /// A rollout that only grew is read on from where the last read stopped,
    /// with the reader's state as it was there, when the first and last few
    /// kilobytes of what was read are still in place.
    static let headBytes = 4096

    /// How long a refresh's start (RefreshClock) speaks for a forced read:
    /// longer than any refresh takes, so a stamp inherited from elsewhere soon
    /// stops standing in for --force.
    static let refreshSeconds: Double = 300

    public static var home: URL { Paths.expand(Env.get("CODEX_HOME") ?? "~/.codex") }

    // MARK: - Rollout records

    /// One rollout's provider, session (rolloutSession) and day -> model ->
    /// [input, output, cacheRead, cacheWrite, prompts]. `mtime` nil is a
    /// partial read, never cached as the file's whole story.
    public struct Record {
        public var mtime: Double?
        public var size: Int
        public var provider: String
        public var session: String?
        public var days: [String: [String: [Int]]]
        public var skipped = false
        var resume: JSONObject?

        var json: JSONObject {
            var out: JSONObject = [
                "mtime": mtime.map { $0 as Any } ?? NSNull(), "size": size, "provider": provider,
                "session": session.map { $0 as Any } ?? NSNull(),
                "days": days,
            ]
            if skipped { out["skipped"] = true }
            if let resume { out["resume"] = resume }
            return out
        }

        /// A cached record, nil unless every field has its type
        /// (_codex_record_valid).
        init?(json value: Any?) {
            guard let v = value as? JSONObject,
                  let mtime = jsonNumber(v["mtime"]), !isJSONBool(v["mtime"]),
                  let sizeN = v["size"] as? NSNumber, !isJSONBool(sizeN), CFNumberIsFloatType(sizeN) == false,
                  let provider = v["provider"] as? String,
                  let rawDays = v["days"] as? JSONObject else { return nil }
            let session: String?
            if v["session"] == nil || v["session"] is NSNull { session = nil }
            else if let s = v["session"] as? String { session = s }
            else { return nil }
            var days: [String: [String: [Int]]] = [:]
            for (day, models) in rawDays {
                guard let models = models as? JSONObject else { return nil }
                var out: [String: [Int]] = [:]
                for (model, totals) in models {
                    guard let list = totals as? [Any], list.count == 5 else { return nil }
                    var ints: [Int] = []
                    for n in list {
                        guard let num = n as? NSNumber, !isJSONBool(num), !CFNumberIsFloatType(num) else { return nil }
                        ints.append(num.intValue)
                    }
                    out[model] = ints
                }
                days[day] = out
            }
            self.mtime = mtime
            self.size = sizeN.intValue
            self.provider = provider
            self.session = session
            self.days = days
            self.skipped = v["skipped"] as? Bool ?? false
            self.resume = v["resume"] as? JSONObject
        }

        init(mtime: Double?, size: Int, provider: String, session: String?, days: [String: [String: [Int]]] = [:]) {
            self.mtime = mtime; self.size = size; self.provider = provider; self.session = session; self.days = days
        }
    }

    // MARK: - Rollout lines

    /// Whether a rollout line is a prompt the user typed, as the Codex
    /// collector reads it: an item_completed UserMessage in paginated
    /// rollouts, a plain user_message event in legacy ones.
    static func typedPrompt(_ entry: JSONObject) -> Bool {
        guard str(entry["type"]) == "event_msg", entry["type"] is String else { return false }
        let payload = obj(entry["payload"])
        if payload["type"] as? String == "user_message" {
            let kind = payload["kind"]
            return kind == nil || kind is NSNull || kind as? String == "plain"
        }
        return payload["type"] as? String == "item_completed" && obj(payload["item"])["type"] as? String == "UserMessage"
    }

    /// The model a thread_settings_applied event switches the thread to, or "".
    /// Codex 0.163 writes one when `-m` on a resume or /model picks another
    /// model, ahead of any request on it: a compaction the switch sends goes
    /// out on the new model before that turn's turn_context names it.
    static func settingsModel(_ entry: JSONObject) -> String {
        let payload = obj(entry["payload"])
        guard entry["type"] as? String == "event_msg", payload["type"] as? String == "thread_settings_applied" else { return "" }
        let settings = obj(payload["thread_settings"])
        let nested = obj(obj(settings["collaboration_mode"])["settings"])["model"]
        return pyStr(truthy(settings["model"]) ? settings["model"] : (truthy(nested) ? nested : ""))
    }

    /// A subagent's thread, or one of Codex's own (a guardian review, memory
    /// consolidation), is prompted by Codex, not by anyone typing: its
    /// requests still spend tokens, but its messages are no prompts.
    static func typedSession(_ meta: JSONObject) -> Bool {
        guard let source = meta["source"] as? JSONObject else { return true }
        return source["subagent"] == nil && source["internal"] == nil
    }

    /// The session a rollout's tokens count under. A thread someone started is
    /// its own, by its thread id. Codex's own threads (a review, a guardian
    /// check, a spawned agent) name the root thread that started them in
    /// session_id, or their parent in parent_thread_id, and count under it, as
    /// a Claude Code sidechain counts under its parent's sessionId: they spend
    /// tokens but start no session. One that names no thread but its own,
    /// such as a memory consolidation, counts under none.
    public static func rolloutSession(_ meta: JSONObject, typed: Bool, path: String) -> String? {
        let thread = meta["id"]
        if typed { return truthy(thread) ? pyStr(thread) : path }
        for starter in [meta["session_id"], meta["parent_thread_id"]] where truthy(starter) {
            if !jsonEqual(starter, thread) { return pyStr(starter) }
        }
        return nil
    }

    // MARK: - Reading one rollout

    static func digest(_ handle: FileHandle, _ length: Int) -> String {
        var hasher = Insecure.SHA1()
        let n = min(length, headBytes)
        try? handle.seek(toOffset: 0)
        hasher.update(data: (try? handle.read(upToCount: n)) ?? Data())
        try? handle.seek(toOffset: UInt64(max(0, length - headBytes)))
        hasher.update(data: (try? handle.read(upToCount: n)) ?? Data())
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A response's identity in the resume state. Upstream hashes it with
    /// blake2b; any stable hash does, since only this cache reads it back.
    static func responseKey(_ id: String, _ counts: [Int]) -> String {
        let text = "[" + ([jsonString(id)] + counts.map(String.init)).joined(separator: ", ") + "]"
        return sha256Hex(text, prefix: 16)
    }

    static func jsonString(_ s: String) -> String {
        (try? String(decoding: JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed]), as: UTF8.self))
            .map { String($0.dropFirst().dropLast()) } ?? "\"\""
    }

    struct FileID: Equatable { let dev: Int; let ino: Int }

    static func fileID(_ fd: Int32) -> (FileID, Int)? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return (FileID(dev: Int(info.st_dev), ino: Int(info.st_ino)), Int(info.st_size))
    }

    /// The reader state a cached record stopped in, when the open rollout is
    /// that same file, grown past it with what was read still in place, else
    /// nil. The record's days have the prompts no request had answered yet
    /// taken back out, since the read goes on to find who answers them.
    static func resumeState(_ handle: FileHandle, _ previous: Record) -> (JSONObject, [String: [String: [Int]]])? {
        guard let state = previous.resume, let (id, size) = fileID(handle.fileDescriptor) else { return nil }
        guard let offsetN = state["offset"] as? NSNumber, !isJSONBool(offsetN), !CFNumberIsFloatType(offsetN) else { return nil }
        let offset = offsetN.intValue
        let file = arr(state["file"]).compactMap { ($0 as? NSNumber)?.intValue }
        guard size > previous.size, size >= offset, offset >= 0, file == [id.dev, id.ino],
              state["model"] is String,
              ["meta", "typed", "records", "done"].allSatisfy({ isJSONBool(state[$0]) || state[$0] is Bool }),
              let pending = state["pending"] as? [Any], pending.allSatisfy({ $0 is String }),
              let responses = state["responses"] as? [Any], responses.allSatisfy({ $0 is String }),
              str(state["head"]) == digest(handle, offset) else { return nil }
        let model = str(state["model"])
        var days = previous.days
        for case let day as String in pending {
            guard var totals = days[day]?[model] else { return nil }
            totals[4] -= 1
            if totals[4] < 0 { return nil }
            // A prompt's bucket holds nothing else until a request lands in it.
            if totals.allSatisfy({ $0 == 0 }) {
                days[day]![model] = nil
                if days[day]!.isEmpty { days[day] = nil }
            } else {
                days[day]![model] = totals
            }
        }
        return (state, days)
    }

    /// Every rollout under `root`, plain or compressed. Codex compresses a
    /// finished rollout to .jsonl.zst and decompresses it again to append, so
    /// for a moment both exist; the plain one is what Codex reads.
    static func rolloutFiles(_ root: URL) -> [URL] {
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var paths = Set<String>()
        for case let rel as String in walker {
            let name = (rel as NSString).lastPathComponent
            if name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") {
                let full = root.path + "/" + rel
                if Paths.isFile(URL(fileURLWithPath: full)) { paths.insert(full) }
            }
        }
        return paths.filter { !($0.hasSuffix(".zst") && paths.contains(String($0.dropLast(4)))) }.sorted()
            .map { URL(fileURLWithPath: $0) }
    }

    /// stat() of a path: (mtime seconds, size), nil when it can't be read.
    static func statFile(_ path: String) -> (mtime: Double, size: Int)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return (Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9, Int(info.st_size))
    }

    /// One rollout, read as read_codex_rollout() reads it. A rollout on the
    /// built-in provider, or naming none, is left unread and marked `skipped`,
    /// unless `native` asks for it, as the Codex collector does and
    /// openai_base_url can.
    ///
    /// A prompt counts on its own day, under the model that answered it: the
    /// one in effect at the next request, since a legacy rollout can write the
    /// prompt before the turn_context naming its model. A partial read has an
    /// mtime of nil, so it is never cached as the file's whole story.
    ///
    /// `previous`, the file's last record, is read on from where it stopped
    /// when the file only grew; the record's `resume` holds what that takes.
    /// A rollout dated by its mtime, or ending in a line still being written,
    /// is read whole next time.
    ///
    /// Compressed rollouts (.jsonl.zst): Foundation has no zstd, so they read
    /// as upstream reads them on a Python without zstd support: a failed read
    /// (mtime nil), which leaves the scan incomplete.
    static func readRollout(_ path: URL, mtime: Double, size: Int, previous: Record? = nil, native: Bool = false) -> Record {
        let pathString = path.path
        var record = Record(mtime: mtime, size: size, provider: "", session: pathString)
        var currentModel = "local"
        var seenMeta = false
        var typed = true
        var pendingPrompts: [String] = []
        var previousTotalUsage: Any? = nil
        // Codex 0.163 writes a token_usage_record for every response it is
        // billed for, a compaction's included, where token_count only follows a
        // sampling request. Once one appears, the records are the usage and the
        // token_count lines after it repeat them; those before it still count.
        var seenRecords = false
        var seenResponses = Set<String>()
        var offset = 0
        var done = false
        var resumable = true
        var resume: JSONObject?

        func add(_ day: String, _ model: String, _ index: Int, _ n: Int) {
            var models = record.days[day] ?? [:]
            var totals = models[model] ?? [0, 0, 0, 0, 0]
            totals[index] += n
            models[model] = totals
            record.days[day] = models
        }

        // A compressed rollout never grows in place, and can't be read here.
        if path.lastPathComponent.hasSuffix(".zst") {
            record.mtime = nil
            return record
        }
        guard let handle = try? FileHandle(forReadingFrom: path) else {
            record.mtime = nil
            return record
        }
        defer { try? handle.close() }

        if let previous, let (state, days) = resumeState(handle, previous) {
            record.provider = previous.provider
            record.session = previous.session
            record.days = days
            currentModel = str(state["model"])
            seenMeta = state["meta"] as? Bool ?? false
            typed = state["typed"] as? Bool ?? true
            pendingPrompts = arr(state["pending"]).map(str)
            previousTotalUsage = state["total"] is NSNull ? nil : state["total"]
            seenRecords = state["records"] as? Bool ?? false
            seenResponses = Set(arr(state["responses"]).map(str))
            offset = number(state["offset"])
            done = state["done"] as? Bool ?? false
        }

        var readFailed = false
        if !done {
            do {
                try handle.seek(toOffset: UInt64(offset))
                let data = try handle.readToEnd() ?? Data()
                data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                    guard let base = buffer.baseAddress else { return }
                    let count = buffer.count
                    var start = 0
                    lines: while start < count {
                        var end = start
                        if let nl = memchr(base + start, 0x0A, count - start) {
                            end = base.distance(to: UnsafeRawPointer(nl)) + 1
                        } else {
                            end = count
                        }
                        let rawStart = start, rawLen = end - start
                        start = end
                        // A line still being written is read again once it is whole.
                        let whole = base.load(fromByteOffset: end - 1, as: UInt8.self) == 0x0A
                        if whole { offset += rawLen }
                        let linePtr = base + rawStart
                        guard markerBytes.contains(where: { m in
                            m.withUnsafeBytes { memmem(linePtr, rawLen, $0.baseAddress!, m.count) != nil }
                        }) else { continue }
                        let text = String(decoding: UnsafeRawBufferPointer(start: linePtr, count: rawLen), as: UTF8.self)
                        let pieces: [String] = text.contains("\r") ? splitLineEnds(text) : [text]
                        for line in pieces {
                            guard markers.contains(where: { line.contains($0) }) else { continue }
                            guard let entry = parseJSON(Data(line.utf8)) as? JSONObject else { continue }
                            if !whole { resumable = false }
                            let type = entry["type"] as? String
                            if type == "session_meta" {
                                // A forked rollout copies its parent's session_meta after
                                // its own, so only the first one, as Codex reads it, says
                                // who served this.
                                if seenMeta { continue }
                                seenMeta = true
                                let meta = obj(entry["payload"])
                                record.provider = (truthy(meta["model_provider"]) ? pyStr(meta["model_provider"]) : "")
                                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                // The built-in provider, or none recorded, is the Codex
                                // collector's unless openai_base_url sends it elsewhere.
                                if record.provider == "" || record.provider == nativeProvider {
                                    if !native {
                                        record.skipped = true
                                        done = true
                                        break lines
                                    }
                                    // A turn naming no model is Codex's own, as the Codex
                                    // collector reads it.
                                    currentModel = "codex"
                                }
                                typed = typedSession(meta)
                                record.session = rolloutSession(meta, typed: typed, path: pathString)
                                continue
                            }
                            if !seenMeta {
                                // A rollout from before Codex wrote session_meta names no
                                // provider, so its turns are the built-in provider's.
                                if !native {
                                    record.skipped = true
                                    done = true
                                    break lines
                                }
                                seenMeta = true
                                currentModel = "codex"
                            }
                            if typedPrompt(entry) {
                                // A prompt with no time is the file's; one whose time
                                // can't be trusted counts nowhere.
                                let ts = entry["timestamp"]
                                let untimed = ts == nil || ts is NSNull
                                if untimed { resumable = false }
                                if typed, let day = localDay(untimed ? mtime : ts) { pendingPrompts.append(day) }
                                continue
                            }
                            if type == "turn_context" {
                                let payload = obj(entry["payload"])
                                let named = truthy(payload["model"]) ? payload["model"] : payload["model_slug"]
                                if truthy(named) { currentModel = pyStr(named) }
                                continue
                            }
                            let switched = settingsModel(entry)
                            if !switched.isEmpty {
                                currentModel = switched
                                continue
                            }
                            let usage: JSONObject
                            var totalUsage: Any? = nil
                            if type == "token_usage_record" {
                                seenRecords = true
                                let payload = obj(entry["payload"])
                                // One response, with the thread's running total after it.
                                // Only the same response id under an unchanged total is a
                                // repeat: a backend may reuse an id from turn to turn.
                                let thread = obj(payload["thread_token_usage"])
                                let rid = truthy(payload["response_id"]) ? pyStr(payload["response_id"]) : ""
                                let key = responseKey(rid, usageFields.map { tokenCount(thread[$0]) })
                                if seenResponses.contains(key) { continue }
                                seenResponses.insert(key)
                                usage = obj(payload["usage"])
                            } else {
                                var payload: Any = truthy(entry["payload"]) ? entry["payload"]! : entry
                                if type == "response_item", let p = payload as? JSONObject {
                                    payload = truthy(p["payload"]) ? p["payload"]! : p
                                }
                                guard let p = payload as? JSONObject, p["type"] as? String == "token_count", !seenRecords else { continue }
                                let info = obj(p["info"])
                                // total_token_usage is cumulative for the session; the
                                // last turn is what this one spent.
                                usage = obj(info["last_token_usage"])
                                totalUsage = info["total_token_usage"]
                            }
                            let cacheRead = tokenCount(usage["cached_input_tokens"])
                            let cacheWrite = tokenCount(usage["cache_write_input_tokens"])
                            // Cached tokens are inside input_tokens, and reasoning inside
                            // output_tokens.
                            let input = max(0, tokenCount(usage["input_tokens"]) - cacheRead - cacheWrite)
                            let output = tokenCount(usage["output_tokens"])
                            if input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 { continue }
                            // Quota updates can repeat the previous request's
                            // last_token_usage. Only an unchanged cumulative snapshot
                            // proves this is a repeat: separate requests may spend
                            // identical counts.
                            if let total = totalUsage as? JSONObject, !total.isEmpty {
                                if let prev = previousTotalUsage, jsonEqual(total, prev) { continue }
                                previousTotalUsage = total
                            }
                            // A turn with no time is dated by the file; one whose time
                            // can't be trusted counts nowhere, as in the Codex collector.
                            let ts = entry["timestamp"]
                            let untimed = ts == nil || ts is NSNull
                            if untimed { resumable = false }
                            guard let day = localDay(untimed ? mtime : ts) else { continue }
                            add(day, currentModel, 0, input)
                            add(day, currentModel, 1, output)
                            add(day, currentModel, 2, cacheRead)
                            add(day, currentModel, 3, cacheWrite)
                            // One prompt can take many requests, one per tool call it
                            // makes; the requests count no prompts of their own.
                            for promptDay in pendingPrompts { add(promptDay, currentModel, 4, 1) }
                            pendingPrompts = []
                        }
                        if done { break }
                    }
                }
            } catch {
                readFailed = true
            }
        }
        if readFailed {
            record.mtime = nil
            resumable = false
        } else if resumable, let (id, _) = fileID(handle.fileDescriptor) {
            resume = [
                "file": [id.dev, id.ino], "offset": offset, "head": digest(handle, offset),
                "model": currentModel, "meta": seenMeta, "typed": typed, "pending": pendingPrompts,
                "total": previousTotalUsage ?? NSNull(), "records": seenRecords, "responses": seenResponses.sorted(), "done": done,
            ]
        }
        // A prompt no request answered yet, or ever, was put to the last model.
        for promptDay in pendingPrompts { add(promptDay, currentModel, 4, 1) }
        if resumable { record.resume = resume }
        return record
    }

    /// The line ends a text-mode read splits a rollout on.
    static func splitLineEnds(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var iterator = text.unicodeScalars.makeIterator()
        var pendingCR = false
        while let c = iterator.next() {
            if pendingCR {
                pendingCR = false
                if c == "\n" { continue }
            }
            if c == "\r" { out.append(current); current = ""; pendingCR = true }
            else if c == "\n" { out.append(current); current = "" }
            else { current.unicodeScalars.append(c) }
        }
        out.append(current)
        return out
    }

    // MARK: - The shared rollout cache

    /// Records hold local days, so they are only true in the timezone that
    /// wrote them.
    static var cacheZone: [Any] { [Env.get("TZ").map { $0 as Any } ?? NSNull(), TimeZone.current.identifier] }

    /// When the refresh this collector runs in began, or `now` outside one.
    static func refreshStarted(_ now: Double) -> Double {
        let started = Double(RefreshClock.startedAtMs) / 1000
        return (now - refreshSeconds <= started && started <= now) ? started : now
    }

    /// Where the Codex rollout records of this Codex home are kept. A record
    /// keeps every turn whatever its provider, so every collector shares the
    /// one file.
    public static var rolloutCache: URL {
        Paths.cacheRoot.appendingPathComponent("codex-rollouts-\(sha1Hex(home.path)).json")
    }

    /// Test hook: how many rollouts were read from disk (not replayed).
    nonisolated(unsafe) static var filesRead = 0

    /// Every Codex rollout of the last `windowDays`, as readRollout() reads
    /// it, keyed by path, and whether every one was read in full. Those on the
    /// built-in provider are read only with `native`, while openai_base_url
    /// sends it elsewhere (nativeEndpoint), and a record that skipped one is
    /// read again once they are.
    ///
    /// Rollouts are append-only, so a file whose mtime and size both match its
    /// cached record cannot have grown a turn since, and one that grew is read
    /// on from where its record stopped; `reuse` false reads them all again,
    /// but takes what another forced read wrote since this one or its refresh
    /// (RefreshClock) began, so the collectors one refresh forces read every
    /// rollout once between them. Every collector reading Codex runs at once,
    /// so one of them brings the cache up to date under its `.lock` while the
    /// others wait and then find nothing left to read; a cache that already
    /// answers for every rollout is read without waiting. Only the files a
    /// scan saw are written back, so deleted rollouts and ones past the window
    /// leave the cache. `cached` false reads with no cache at all.
    public static func rollouts(reuse: Bool = true, native: Bool = false, cached useCache: Bool = true) -> (records: [String: Record], complete: Bool) {
        let shared: URL? = useCache ? rolloutCache : nil

        func listRollouts() -> [(String, URL, Double, Int)] {
            var found: [(String, URL, Double, Int)] = []
            let cutoff = Date().timeIntervalSince1970 - Double(windowDays) * 86400
            for root in [home.appendingPathComponent("sessions"), home.appendingPathComponent("archived_sessions")] where Paths.isDir(root) {
                for url in rolloutFiles(root) {
                    guard let (mtime, size) = statFile(url.path) else { continue }
                    if mtime >= cutoff { found.append((url.path, url, mtime, size)) }
                }
            }
            return found
        }

        let started = refreshStarted(Date().timeIntervalSince1970)
        // When a forced read last wrote the cache: every record in it was read
        // afresh since, replayed from that read or read since.
        var forcedAt: Double? = nil

        func load() -> [String: Record] {
            forcedAt = nil
            guard let shared else { return [:] }
            let payload = readJSON(shared)
            guard number(payload["schemaVersion"]) == rolloutSchema, jsonEqual(payload["zone"], cacheZone) else { return [:] }
            let stamp = isJSONBool(payload["forcedAt"]) ? nil : jsonNumber(payload["forcedAt"])
            // A forced read reuses only what another forced read of the same
            // refresh wrote, so a refresh rereads every rollout once, whichever
            // collector gets to the lock first, and never replays an older cache.
            if !reuse && (stamp == nil || stamp! < started) { return [:] }
            forcedAt = stamp
            var out: [String: Record] = [:]
            for (path, value) in obj(payload["files"]) {
                if let record = Record(json: value) { out[path] = record }
            }
            return out
        }

        func current(_ record: Record?, _ mtime: Double, _ size: Int) -> Bool {
            guard let record else { return false }
            return record.mtime == mtime && record.size == size && !(native && record.skipped)
        }

        func scan(_ files: [(String, URL, Double, Int)], _ cached: [String: Record]) -> ([String: Record], Bool) {
            var records: [String: Record] = [:]
            var kept: [String: Record] = [:]
            var complete = true
            var changed = Set(files.map(\.0)) != Set(cached.keys)
            for (key, url, mtime, size) in files {
                var record = cached[key]
                if !current(record, mtime, size) {
                    // A built-in rollout once skipped is read from the start.
                    let previous = (record?.skipped ?? false) ? nil : record
                    record = readRollout(url, mtime: mtime, size: size, previous: previous, native: native)
                    filesRead += 1
                    changed = true
                }
                if record!.mtime == nil { complete = false } else { kept[key] = record! }
                records[key] = record!
            }
            if let shared, changed {
                let stamp: Double? = reuse ? forcedAt : Date().timeIntervalSince1970
                let payload: JSONObject = [
                    "schemaVersion": rolloutSchema, "zone": cacheZone, "forcedAt": stamp.map { $0 as Any } ?? NSNull(),
                    "files": kept.mapValues { $0.json },
                ]
                do { try writeJSON(shared, payload) } catch { warn("could not write file cache (\(error))") }
            }
            return (records, complete)
        }

        guard let shared else { return scan(listRollouts(), [:]) }
        let files = listRollouts()
        let cachedNow = load()
        if reuse && cachedNow.count == files.count && files.allSatisfy({ current(cachedNow[$0.0], $0.2, $0.3) }) {
            var out: [String: Record] = [:]
            for f in files { out[f.0] = cachedNow[f.0] }
            return (out, true)
        }
        return withExclusiveLock(shared.deletingLastPathComponent().appendingPathComponent(shared.lastPathComponent + ".lock")) {
            // Whoever held the lock meanwhile most likely read what this scan is after.
            let files = listRollouts()
            return scan(files, load())
        }
    }

    // MARK: - Config

    /// A Codex config.toml: [:] when missing, nil when it can't be read or
    /// isn't TOML.
    public static func loadConfig(_ url: URL) -> JSONObject? {
        guard Paths.exists(url) else { return [:] }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return nil }
        return MiniTOML.parse(text)
    }

    static func config(_ url: URL) -> JSONObject { loadConfig(url) ?? [:] }

    /// Whether a configURLs() key is the built-in provider's openai_base_url,
    /// plain or a profile's (`openai@<model>`).
    public static func nativeKey(_ pid: String) -> Bool {
        pid == nativeProvider || pid.hasPrefix(nativeProvider + "@")
    }

    /// The system layer, `/etc/codex/config.toml` (AGENTBAR_CODEX_SYSTEM_CONFIG
    /// moves it, for tests).
    static var systemConfig: URL { Env.get("AGENTBAR_CODEX_SYSTEM_CONFIG").map(Paths.expand) ?? URL(fileURLWithPath: "/etc/codex/config.toml") }

    /// provider id -> base_url, from the Codex CLI's own config: the system
    /// layer, the user's config.toml over it, and the profiles
    /// (<name>.config.toml) Codex layers over that when one is selected. The
    /// built-in `openai` provider's is its openai_base_url.
    ///
    /// Codex 0.163 applies a profile only to a run given --profile, and its
    /// rollouts still name only `openai`, so only the system layer and
    /// config.toml say where the built-in provider goes. A profile's
    /// openai_base_url is kept as `openai@<model>` for the model it sets, the
    /// one thing its rollouts can be told apart by: never an OpenAI model,
    /// which plain `codex` runs too, nor the one the plain config sets, and
    /// none when two profiles send that model to different places.
    public static func configURLs() -> [String: String] {
        let h = home
        var urls: [String: String] = [:]
        var profiles: [String: String?] = [:]
        var profileOrder: [String] = []
        var plainModel = ""
        let profileFiles = ((try? FileManager.default.contentsOfDirectory(atPath: h.path)) ?? [])
            .filter { $0.hasSuffix(".config.toml") }.sorted().map { h.appendingPathComponent($0) }
        for path in [systemConfig, h.appendingPathComponent("config.toml")] + profileFiles {
            let cfg = config(path)
            if let providers = cfg["model_providers"] as? JSONObject {
                for (name, entry) in providers {
                    guard let entry = entry as? JSONObject else { continue }
                    urls[name.lowercased()] = truthy(entry["base_url"]) ? pyStr(entry["base_url"]) : ""
                }
            }
            let model = (cfg["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let base = cfg["openai_base_url"] as? String
            if path.lastPathComponent != "config.toml" {
                if !model.isEmpty, let base, !openAIModel(model) {
                    if profiles[model] == nil { profileOrder.append(model); profiles[model] = .some(base) }
                    else if profiles[model]! != base { profiles[model] = .some(nil) }
                }
                continue
            }
            // Where the built-in provider goes in place of OpenAI's API. Codex
            // 0.163 reads it from the config only, never from OPENAI_BASE_URL.
            if let base { urls[nativeProvider] = base }
            if !model.isEmpty { plainModel = model }
        }
        for model in profileOrder {
            if let base = profiles[model]!, model != plainModel { urls["\(nativeProvider)@\(model)"] = base }
        }
        return urls
    }

    public static var providersPath: URL { Paths.appSupport.appendingPathComponent("local-codex-providers.json") }

    /// provider id -> base_url, for every Codex provider config.toml has named.
    ///
    /// A rollout records only its provider's id, never the URL it reached, so
    /// a custom provider that leaves config.toml would take its history with
    /// it. Each run remembers the endpoints the config names, per Codex home,
    /// and a provider the config no longer has keeps the last one it had. The
    /// current config always wins. A provider only ever given on the command
    /// line (`-c model_providers...`) or in a project's .codex/config.toml is
    /// never seen here. The built-in provider's openai_base_url is never
    /// remembered: once the config drops it, Codex is back on OpenAI's API.
    public static func providerURLs() -> [String: String] {
        let path = providersPath
        var homes = obj(readJSON(path)["homes"])
        let key = home.path
        var known: [String: String] = [:]
        for (pid, url) in obj(homes[key]) {
            if let u = url as? String, !u.isEmpty, !nativeKey(pid) { known[pid] = u }
        }
        var urls = known
        urls.merge(configURLs()) { _, new in new }
        let remembered = urls.filter { !$0.value.isEmpty && !nativeKey($0.key) }
        if remembered != known {
            homes[key] = remembered
            // Remembering costs nothing when it fails: the current config
            // still classifies.
            do { try writeJSON(path, ["homes": homes], sorted: true) } catch { warn("could not remember Codex providers (\(error))") }
        }
        return urls
    }

    // MARK: - Routing

    /// Whether a model is one OpenAI serves Codex (gpt-5.1-codex,
    /// codex-auto-review, o3), or none is named; gpt-oss is open weights
    /// anyone runs.
    public static func openAIModel(_ model: String?) -> Bool {
        let full = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = full.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        if name.hasPrefix("gpt-oss") { return false }
        if name.isEmpty || name.hasPrefix("gpt-") || name.hasPrefix("chatgpt-") || name.contains("codex") { return true }
        return name.range(of: #"^o[1-9](-.*)?$"#, options: .regularExpression) != nil && !name.contains("\n")
    }

    /// Where an openai_base_url sends the built-in provider: "" for OpenAI's
    /// own API (no override), a provider collector's id, `local`, or `other`
    /// for a host nothing here can place.
    public static func nativeClass(_ base: String?) -> String {
        let h = Routing.host(base)
        if h.isEmpty || h == "openai.com" || h == "chatgpt.com" || h.hasSuffix(".openai.com") || h.hasSuffix(".chatgpt.com") { return "" }
        let owner = Routing.endpointOwner(base)
        return owner.isEmpty ? "other" : owner
    }

    /// nativeClass() of the openai_base_url a built-in turn on `model` went
    /// to: the profile's that sets that model, else the plain config's.
    public static func nativeEndpoint(_ urls: [String: String], model: String? = nil) -> String {
        let profile = "\(nativeProvider)@\((model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        return nativeClass(urls[profile] ?? urls[nativeProvider] ?? "")
    }

    /// Whether any built-in rollout may be another collector's, so rollouts()
    /// has to read them (its `native`).
    public static func nativeRouted(_ urls: [String: String]) -> Bool {
        urls.contains { nativeKey($0.key) && !nativeClass($0.value).isEmpty }
    }

    /// The collector that bills a Codex rollout on `provider`, with the model
    /// that answered, or nil for one no provider's collector counts (the local
    /// collector decides which of those `--oss` and local.json ran itself).
    ///
    /// The built-in provider is `codex`'s until openai_base_url (the
    /// profile's for the model a profile sets, else the plain config's) sends
    /// it elsewhere. A provider's host there bills all of it. Otherwise an
    /// Ollama cloud tag is Ollama's, and OpenAI's own models stay `codex`'s
    /// through a proxy that may forward to it; a self-hosted URL makes any
    /// other model `local`'s, and a host nothing here can place counts it
    /// nowhere, as claudeCodeOwner() reads ANTHROPIC_BASE_URL.
    ///
    /// A model_providers entry whose base_url is a provider's host is that
    /// provider's, whatever its id; one at a host nothing here can place is
    /// no provider's. Past that, `ollama-cloud`, and a cloud-tagged model
    /// through the local daemon's `ollama`, are Ollama Cloud's, and any other
    /// model on the user's own hardware is `local`'s, whatever the entry's id:
    /// the base URL decides, not an id another collector claims elsewhere.
    public static func routeOwner(provider: String?, model: String?, urls: [String: String]) -> String? {
        let name = (provider ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.isEmpty || name == nativeProvider {
            let endpoint = nativeEndpoint(urls, model: model)
            if !["", "local", "other"].contains(endpoint) { return endpoint }
            if !endpoint.isEmpty && Routing.cloudModel(model) { return "ollama" }
            if endpoint.isEmpty || openAIModel(model) { return "codex" }
            return endpoint == "local" ? "local" : nil
        }
        let owner = Routing.endpointOwner(urls[name])
        if !owner.isEmpty && owner != "local" { return owner }
        if name == "ollama-cloud" || (name == "ollama" && Routing.cloudModel(model)) { return "ollama" }
        return owner == "local" && !Routing.cloudModel(model) ? "local" : nil
    }

    /// For a collector's cachedScan(match:): which collector each Codex
    /// provider's base_url bills, which the config can change without a
    /// rollout changing. The built-in provider's is read as routeOwner()
    /// reads it, which tells OpenAI's own API from a host nothing can place.
    public static func scanMatch() -> JSONObject {
        ["codexRoutes": providerURLs().sorted { $0.key < $1.key }.map { pid, url -> [String] in
            [pid, nativeKey(pid) ? nativeClass(url) : Routing.endpointOwner(url)]
        }]
    }

    /// The Codex rollout totals routeOwner() says `owner` bills, as rows (one
    /// per rollout, day and model, prompts counted), and whether every rollout
    /// was read (scan_codex_routed). Only Ollama Cloud bills a provider no
    /// base_url names, so a collector no configured provider points at reads
    /// nothing.
    ///
    /// `codex` is the Codex collector's own read (scan_native_codex_sessions):
    /// every rollout on the built-in provider, or naming none, read with
    /// `native`, less the models openai_base_url gives another collector.
    public static func routed(owner: String, reuse: Bool = true) -> (rows: [UsageRow], complete: Bool) {
        let urls = providerURLs()
        let isCodex = owner == "codex"
        if !isCodex && owner != "ollama" && !urls.values.contains(where: { Routing.endpointOwner($0) == owner }) {
            return ([], true)
        }
        let (records, complete) = rollouts(reuse: reuse, native: isCodex || nativeRouted(urls))
        var owners: [String: String?] = [:]
        var rows: [UsageRow] = []
        for key in records.keys.sorted() {
            let record = records[key]!
            if isCodex && !(record.provider.isEmpty || record.provider == nativeProvider) { continue }
            for (day, models) in record.days.sorted(by: { $0.key < $1.key }) {
                for (model, totals) in models.sorted(by: { $0.key < $1.key }) {
                    let cacheKey = record.provider + "\0" + model
                    if owners[cacheKey] == nil { owners[cacheKey] = .some(routeOwner(provider: record.provider, model: model, urls: urls)) }
                    guard owners[cacheKey]! == owner else { continue }
                    rows.append(UsageRow(day: day, session: record.session, provider: owner, model: model, input: totals[0],
                                         output: totals[1], cacheRead: totals[2], cacheWrite: totals[3], prompts: totals[4]))
                }
            }
        }
        return (rows, complete)
    }
}

// MARK: - Python truthiness, for reading untrusted values as upstream does

/// Python's bool(value) for a parsed JSON value.
func truthy(_ value: Any?) -> Bool {
    switch value {
    case nil, is NSNull: return false
    case let s as String: return !s.isEmpty
    case let n as NSNumber: return n.doubleValue != 0
    case let a as [Any]: return !a.isEmpty
    case let d as [String: Any]: return !d.isEmpty
    default: return true
    }
}

// MARK: - A minimal TOML reader

/// Just enough TOML for Codex's config: tables, dotted and quoted keys,
/// every string form, numbers, booleans, dates (kept as text), arrays and
/// inline tables. Anything it can't read makes the whole file nil, as
/// tomllib's decode error makes upstream read the file as {}.
public enum MiniTOML {
    public static func parse(_ text: String) -> JSONObject? {
        var p = Parser(Array(text.unicodeScalars))
        return p.document()
    }

    struct Parser {
        let s: [Unicode.Scalar]
        var i = 0
        var root: NSMutableDictionary = NSMutableDictionary()

        init(_ s: [Unicode.Scalar]) { self.s = s }

        var atEnd: Bool { i >= s.count }
        var peek: Unicode.Scalar? { i < s.count ? s[i] : nil }

        mutating func skipSpaces() { while let c = peek, c == " " || c == "\t" { i += 1 } }
        mutating func skipComment() { if peek == "#" { while let c = peek, c != "\n" { i += 1 } } }
        mutating func skipBlank() {
            while true {
                skipSpaces(); skipComment()
                if let c = peek, c == "\n" || c == "\r" { i += 1; continue }
                return
            }
        }
        mutating func endOfLine() -> Bool {
            skipSpaces(); skipComment()
            if atEnd { return true }
            if peek == "\r" { i += 1 }
            if peek == "\n" { i += 1; return true }
            return false
        }

        mutating func document() -> JSONObject? {
            var current: NSMutableDictionary = root
            while true {
                skipBlank()
                guard let c = peek else { break }
                if c == "[" {
                    i += 1
                    let arrayTable = peek == "["
                    if arrayTable { i += 1 }
                    skipSpaces()
                    guard let path = key() else { return nil }
                    skipSpaces()
                    guard peek == "]" else { return nil }
                    i += 1
                    if arrayTable { guard peek == "]" else { return nil }; i += 1 }
                    guard endOfLine() else { return nil }
                    if arrayTable {
                        guard let parent = table(root, Array(path.dropLast())) else { return nil }
                        let list = (parent[path.last!] as? NSMutableArray) ?? NSMutableArray()
                        if parent[path.last!] != nil && !(parent[path.last!] is NSMutableArray) { return nil }
                        let entry = NSMutableDictionary()
                        list.add(entry)
                        parent[path.last!] = list
                        current = entry
                    } else {
                        guard let t = table(root, path) else { return nil }
                        current = t
                    }
                    continue
                }
                guard let path = key() else { return nil }
                skipSpaces()
                guard peek == "=" else { return nil }
                i += 1
                skipSpaces()
                guard let v = value(), let parent = table(current, Array(path.dropLast())) else { return nil }
                if parent[path.last!] != nil { return nil }
                parent[path.last!] = v
                guard endOfLine() else { return nil }
            }
            return freeze(root) as? JSONObject
        }

        func table(_ base: NSMutableDictionary, _ path: [String]) -> NSMutableDictionary? {
            var t = base
            for part in path {
                if let existing = t[part] {
                    if let d = existing as? NSMutableDictionary { t = d }
                    else if let a = existing as? NSMutableArray, let last = a.lastObject as? NSMutableDictionary { t = last }
                    else { return nil }
                } else {
                    let d = NSMutableDictionary()
                    t[part] = d
                    t = d
                }
            }
            return t
        }

        func freeze(_ v: Any) -> Any {
            if let d = v as? NSDictionary {
                var out: JSONObject = [:]
                for (k, val) in d { out[String(describing: k)] = freeze(val) }
                return out
            }
            if let a = v as? NSArray { return a.map { freeze($0) } }
            return v
        }

        mutating func key() -> [String]? {
            var parts: [String] = []
            while true {
                skipSpaces()
                guard let c = peek else { return nil }
                if c == "\"" || c == "'" {
                    guard let k = string(), !k.multiline else { return nil }
                    parts.append(k.text)
                } else {
                    var k = ""
                    while let ch = peek, CharacterSet.alphanumerics.contains(ch) && ch.isASCII || ch == "_" || ch == "-" {
                        k.unicodeScalars.append(ch); i += 1
                    }
                    if k.isEmpty { return nil }
                    parts.append(k)
                }
                skipSpaces()
                if peek == "." { i += 1; continue }
                return parts
            }
        }

        mutating func string() -> (text: String, multiline: Bool)? {
            guard let q = peek else { return nil }
            let literal = q == "'"
            let triple = i + 2 < s.count && s[i + 1] == q && s[i + 2] == q
            if triple {
                i += 3
                if peek == "\r" { i += 1 }
                if peek == "\n" { i += 1 }
                var out = ""
                while true {
                    guard let c = peek else { return nil }
                    if c == q && i + 2 < s.count && s[i + 1] == q && s[i + 2] == q {
                        i += 3
                        // Up to two more quotes belong to the string.
                        var extra = 0
                        while peek == q && extra < 2 { out.unicodeScalars.append(q); i += 1; extra += 1 }
                        return (out, true)
                    }
                    if !literal && c == "\\" {
                        // A line-ending backslash trims the whitespace after it.
                        var j = i + 1
                        while j < s.count, s[j] == " " || s[j] == "\t" { j += 1 }
                        if j < s.count, s[j] == "\n" || s[j] == "\r" {
                            i = j
                            while let w = peek, w == " " || w == "\t" || w == "\n" || w == "\r" { i += 1 }
                            continue
                        }
                        guard let e = escape() else { return nil }
                        out.unicodeScalars.append(e)
                        continue
                    }
                    out.unicodeScalars.append(c); i += 1
                }
            }
            i += 1
            var out = ""
            while true {
                guard let c = peek, c != "\n" else { return nil }
                if c == q { i += 1; return (out, false) }
                if !literal && c == "\\" {
                    guard let e = escape() else { return nil }
                    out.unicodeScalars.append(e)
                    continue
                }
                out.unicodeScalars.append(c); i += 1
            }
        }

        mutating func escape() -> Unicode.Scalar? {
            i += 1
            guard let c = peek else { return nil }
            i += 1
            switch c {
            case "b": return "\u{08}"
            case "t": return "\t"
            case "n": return "\n"
            case "f": return "\u{0C}"
            case "r": return "\r"
            case "e": return "\u{1B}"
            case "\"": return "\""
            case "\\": return "\\"
            case "u", "U":
                let n = c == "u" ? 4 : 8
                guard i + n <= s.count else { return nil }
                let hex = String(String.UnicodeScalarView(s[i..<(i + n)]))
                i += n
                guard let code = UInt32(hex, radix: 16) else { return nil }
                return Unicode.Scalar(code)
            default: return nil
            }
        }

        mutating func value() -> Any? {
            guard let c = peek else { return nil }
            if c == "\"" || c == "'" { return string()?.text }
            if c == "[" {
                i += 1
                let list = NSMutableArray()
                while true {
                    skipBlank()
                    if peek == "]" { i += 1; return list }
                    guard let v = value() else { return nil }
                    list.add(v)
                    skipBlank()
                    if peek == "," { i += 1; continue }
                    skipBlank()
                    guard peek == "]" else { return nil }
                    i += 1
                    return list
                }
            }
            if c == "{" {
                i += 1
                let t = NSMutableDictionary()
                skipSpaces()
                if peek == "}" { i += 1; return t }
                while true {
                    skipSpaces()
                    guard let path = key() else { return nil }
                    skipSpaces()
                    guard peek == "=" else { return nil }
                    i += 1
                    skipSpaces()
                    guard let v = value(), let parent = table(t, Array(path.dropLast())), parent[path.last!] == nil else { return nil }
                    parent[path.last!] = v
                    skipSpaces()
                    if peek == "," { i += 1; continue }
                    guard peek == "}" else { return nil }
                    i += 1
                    return t
                }
            }
            // A bare scalar: boolean, number or date, up to a delimiter.
            var raw = ""
            while let ch = peek, ch != ",", ch != "]", ch != "}", ch != "\n", ch != "\r", ch != "#" {
                raw.unicodeScalars.append(ch); i += 1
            }
            raw = raw.trimmingCharacters(in: .whitespaces)
            if raw == "true" { return true }
            if raw == "false" { return false }
            if raw.isEmpty { return nil }
            let digits = raw.replacingOccurrences(of: "_", with: "")
            if let n = Int(digits) { return n }
            for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] where digits.hasPrefix(prefix) {
                return Int(digits.dropFirst(2), radix: radix)
            }
            if ["inf", "+inf", "-inf", "nan", "+nan", "-nan"].contains(digits) { return Double(digits.replacingOccurrences(of: "inf", with: "infinity")) }
            if let d = Double(digits), digits.first.map({ $0.isNumber || $0 == "-" || $0 == "+" }) == true { return d }
            // A date or time: kept as its text.
            if raw.first?.isNumber == true, raw.allSatisfy({ $0.isNumber || "-:.TtZz+ ".contains($0) }) { return raw }
            return nil
        }
    }
}
