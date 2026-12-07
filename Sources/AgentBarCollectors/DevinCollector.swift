import Foundation
import AgentBarCore

// Collect Devin usage into one display-ready JSON record
//.
//
// Token stats come from the Devin CLI session database at
// $XDG_DATA_HOME/devin/cli/sessions.db, where each assistant message carries
// metadata.metrics with its input/output/cache token counts and the model that
// generated it, and from pi/omp sessions and opencode's message database (both
// of its stores) that ran on the devin provider.
//
// The daily and weekly quota comes from the user-status cache the Devin CLI
// writes at $XDG_CACHE_HOME/devin/cli/user_status.*.bin every time it starts:
// the GetUserStatus answer it fetched, base64 protobuf. The collector reads that
// cache, the same data the CLI's /usage command renders, and makes no network
// call of its own.
//
// macOS: Devin's docs say the CLI keeps the XDG layout on macOS too
// (~/.local/share/devin, ~/.cache/devin), so those stay primary; the
// ~/Library locations are read only when the XDG ones are absent.

public struct DevinCollector: Collector {
    public let id = "devin"
    public let name = "Devin"
    public init() {}

    static let provider = "devin"
    static let authHelp = "Run `devin auth login` so Devin can record its quota."
    static let refreshHelp = "Devin hasn't recorded its quota since it was signed in. Start Devin to refresh it."

    // The quota comes from a cache the CLI writes when it starts, never from a
    // check of ours, and cloud sessions keep spending it meanwhile. Numbers this
    // recent still describe the account; older ones are reported stale, with
    // their age.
    static let limitsCurrentEnoughSeconds: Double = 900

    // The plan tiers GetUserStatus numbers, named as Devin names them. Only
    // asked when the plan carries no name of its own.
    static let teamsTier: [Int64: String] = [
        1: "Teams", 2: "Pro", 3: "Enterprise Saas", 4: "Hybrid", 5: "Enterprise Self Hosted",
        6: "Waitlist Pro", 7: "Teams Ultimate", 8: "Pro Ultimate", 9: "Trial", 10: "Enterprise Self Serve",
        11: "Enterprise Saas Pooled", 12: "Devin Enterprise", 14: "Devin Teams", 15: "Devin Teams V2", 16: "Devin Pro",
        17: "Devin Max", 18: "Max", 19: "Devin Free", 20: "Devin Trial",
    ]

    // The CLI's status cache dates its fetch in epoch seconds; past these
    // bounds the stamp is garbage, not a time.
    static let earliestEpoch: Double = 946_684_800  // 2000-01-01
    static let latestEpoch: Double = 4_102_444_800  // 2100-01-01

    // The CLI rewrites credentials.toml on sign-in, so a status fetched before
    // that write describes the account signed in before. The new account's
    // first fetch can land a beat before the file is flushed, hence the
    // allowance.
    static let signInAllowanceSeconds: Double = 30

    static func epochSeconds(_ value: Any?) -> Double? {
        guard !isJSONBool(value), let v = jsonNumber(value) ?? (value as? Double) ?? (value as? Int).map(Double.init), v.isFinite else { return nil }
        // Stamps are seconds or milliseconds.
        let seconds = v > 100_000_000_000 ? v / 1000 : v
        guard seconds >= earliestEpoch && seconds < latestEpoch else { return nil }
        return seconds
    }

    static func isoFromUnix(_ value: Int64?) -> String {
        guard let value, let seconds = epochSeconds(Double(value)), seconds != 0 else { return "" }
        return ISOTime.string(Date(timeIntervalSince1970: seconds))
    }

    // The Devin CLI dates every row it writes, so a row without a time is
    // unreadable rather than today's.
    static func storedDay(_ value: Any?) -> String? {
        value == nil ? nil : localDay(sqliteValue(value))
    }

    static func modelName(_ raw: Any?) -> String {
        let s = (raw as? String ?? sqliteText(raw)).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "devin" : s
    }

    // MARK: - Devin CLI

    /// DEVIN_DATA_DIR, else $XDG_DATA_HOME/devin/cli, else (macOS, only when
    /// the XDG one is absent) ~/Library/Application Support/devin/cli.
    static var dataDir: URL {
        if let dir = Env.get("DEVIN_DATA_DIR") { return Paths.expand(dir) }
        let xdg = Paths.xdgDataHome.appendingPathComponent("devin/cli", isDirectory: true)
        let mac = Paths.libraryAppSupport.appendingPathComponent("devin/cli", isDirectory: true)
        return !Paths.isDir(xdg) && Paths.isDir(mac) ? mac : xdg
    }

    static var credentialsPath: URL { dataDir.deletingLastPathComponent().appendingPathComponent("credentials.toml") }

    /// The CLI's own database, or failing that the older layout some builds
    /// wrote straight under $XDG_DATA_HOME/devin. Never both: a machine that
    /// moved to the newer layout may still have the old files, holding the
    /// same work.
    static func sessionDatabases() -> [URL] {
        let primary = dataDir.appendingPathComponent("sessions.db")
        if Paths.isFile(primary) { return [primary] }
        let root = Paths.xdgDataHome.appendingPathComponent("devin")
        return [root.appendingPathComponent("cli_sessions.db"), root.appendingPathComponent("sessions.db")].filter(Paths.isFile)
    }

    static func scanMessageNodes(_ db: CollectorSQLiteDB, _ stats: Stats, _ prefix: String) throws {
        // Every assistant message records what it spent under metadata.metrics.
        // The LIKE gate skips rows that cannot hold metrics before any parse.
        try db.each("SELECT session_id, created_at, chat_message FROM message_nodes WHERE chat_message LIKE '%\"metrics\"%'") { row in
            let raw = row[2]
            let data: Data? = (raw as? String).map { Data($0.utf8) } ?? (raw as? Data)
            guard let data, let parsed = parseJSON(data) else { return }
            let metadata = obj(obj(parsed)["metadata"])
            let metrics = obj(metadata["metrics"])
            let day = storedDay(row[1])
            guard !metrics.isEmpty, let day else { return }
            // The Devin CLI records what a reply spent and what a person asked
            // in separate rows: prompts are counted from prompt_history, where
            // each one is a row.
            stats.add(day: day, session: prefix + sqliteText(row[0]), model: modelName(metadata["generation_model"]),
                      input: tokenCount(metrics["input_tokens"]), output: tokenCount(metrics["output_tokens"]),
                      cacheRead: tokenCount(metrics["cache_read_tokens"]), cacheWrite: tokenCount(metrics["cache_creation_tokens"]),
                      prompts: 0)
        }
    }

    static func scanPromptHistory(_ db: CollectorSQLiteDB, _ stats: Stats, _ prefix: String) throws {
        try db.each("SELECT session_id, timestamp FROM prompt_history") { row in
            if let day = storedDay(row[1]) { stats.addPrompts(day: day, session: prefix + sqliteText(row[0])) }
        }
    }

    static func scanSessionTotals(_ db: CollectorSQLiteDB, _ stats: Stats, _ prefix: String, _ tables: Set<String>) throws {
        // The older layout keeps one lifetime total per session and no split by
        // kind, so the tokens land on the day the session was last active and
        // in inputTokens, the one bucket that cannot overstate a split it
        // doesn't have.
        try db.each("SELECT id, model, created_at, last_activity_at, total_tokens FROM sessions") { row in
            if let day = storedDay(row[3]) ?? storedDay(row[2]) {
                stats.add(day: day, session: prefix + sqliteText(row[0]), model: modelName(row[1]),
                          input: tokenCount(sqliteValue(row[4])), output: 0, cacheRead: 0, cacheWrite: 0, prompts: 0)
            }
        }
        if tables.contains("messages") && ["role", "timestamp", "session_id"].allSatisfy(db.columns("messages").contains) {
            try db.each("SELECT session_id, role, timestamp FROM messages WHERE role = 'assistant'") { row in
                if let day = storedDay(row[2]) { stats.addPrompts(day: day, session: prefix + sqliteText(row[0])) }
            }
        }
    }

    /// Add one session database. Returns whether it was read to the end.
    static func scanDevinDatabase(_ path: URL, _ stats: Stats) -> Bool {
        // Read-only: Devin may be writing right now.
        guard let db = CollectorSQLiteDB(path) else { return false }
        let prefix = "devin:" + path.lastPathComponent + ":"
        do {
            let tables = try db.tables()
            var known = false
            if tables.contains("message_nodes") && ["session_id", "created_at", "chat_message"].allSatisfy(db.columns("message_nodes").contains) {
                known = true
                try scanMessageNodes(db, stats, prefix)
            }
            if tables.contains("prompt_history") && ["session_id", "timestamp"].allSatisfy(db.columns("prompt_history").contains) {
                known = true
                try scanPromptHistory(db, stats, prefix)
            }
            if !known && tables.contains("sessions")
                && ["id", "model", "created_at", "last_activity_at", "total_tokens"].allSatisfy(db.columns("sessions").contains) {
                known = true
                try scanSessionTotals(db, stats, prefix, tables)
            }
            if !known {
                // A layout this collector doesn't know: reading it again won't help.
                warn("\(path.path) has no session tables this collector reads", collector: "devin")
            }
        } catch {
            // Transient lock, schema migration, corruption: the numbers stop
            // here, incomplete.
            warn("\(path.path): \((error as? CollectorSQLiteDB.Failure)?.message ?? "\(error)")", collector: "devin")
            return false
        }
        return true
    }

    // MARK: - scan

    static var scanSources: [String] {
        ([Paths.home, dataDir, Paths.xdgDataHome] + Pi.sessionRoots() + [OpenCode.db]).map(\.path)
    }

    /// The local stats and whether every source was read; a session database
    /// that couldn't be read is added to `unreadable`.
    static func runLocalScans(_ unreadable: inout [URL]) -> (JSONObject, Bool) {
        let stats = Stats()
        // pi, omp, and opencode name the provider alike, by its exact id.
        let billedHere: Accept = { provider, _, _ in provider == "devin" }
        var (piRows, complete) = Pi.scan(pattern: #""provider"\s*:\s*"devin""#, accept: billedHere)
        for path in sessionDatabases() where !scanDevinDatabase(path, stats) {
            complete = false
            unreadable.append(path)
        }
        // The closing quote makes the database's prefilter match the whole id.
        let (dbRows, dbComplete) = OpenCode.scan(providers: [provider + "\""], accept: billedHere)
        for row in piRows + dbRows { stats.addRow(row, model: modelName(row.model)) }
        return (stats.snapshot(), complete && dbComplete)
    }

    // MARK: - quota
    //
    // GetUserStatus is protobuf, and the record needs a handful of its fields,
    // so they are walked by hand rather than through generated code. In the
    // cached UserStatus, field 10 is the plan tier and field 13 the
    // PlanStatus; inside that, field 1 is the PlanInfo, 3 the plan's end, 5-7
    // the credits used, 14/15 the daily/weekly percent remaining and 17/18
    // their reset times.

    enum ProtoValue { case varint(UInt64), bytes([UInt8]) }

    struct ProtoError: Error {}

    static func decodeVarint(_ data: [UInt8], _ pos: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard pos < data.count else { throw ProtoError() }
            let byte = data[pos]
            result |= UInt64(byte & 0x7F) &<< shift
            pos += 1
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { throw ProtoError() }
        }
    }

    /// field number -> first value: an int for a varint, bytes for a message.
    static func protoFields(_ data: [UInt8]) -> [UInt64: ProtoValue] {
        var found: [UInt64: ProtoValue] = [:]
        var pos = 0
        do {
            while pos < data.count {
                let tag = try decodeVarint(data, &pos)
                let number = tag >> 3, wire = tag & 0x07
                var value: ProtoValue?
                switch wire {
                case 0: value = .varint(try decodeVarint(data, &pos))
                case 1: pos += 8
                case 2:
                    let length = try decodeVarint(data, &pos)
                    // A slice past the end is cut short, as Python slices.
                    let end = length > UInt64(data.count - pos) ? data.count : pos + Int(length)
                    value = .bytes(Array(data[pos..<end]))
                    pos = length > UInt64(Int.max / 2) ? data.count + 1 : pos + Int(length)
                case 5: pos += 4
                default: return found
                }
                if let value, found[number] == nil { found[number] = value }
            }
        } catch {}
        return found
    }

    static func message(_ fields: [UInt64: ProtoValue], _ number: UInt64) -> [UInt64: ProtoValue] {
        if case .bytes(let b)? = fields[number] { return protoFields(b) }
        return [:]
    }

    static func varint(_ fields: [UInt64: ProtoValue], _ number: UInt64) -> Int64? {
        if case .varint(let v)? = fields[number] { return Int64(bitPattern: v) }
        return nil
    }

    static func text(_ fields: [UInt64: ProtoValue], _ number: UInt64) -> String {
        if case .bytes(let b)? = fields[number] { return String(decoding: b, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        return ""
    }

    static func quotaWindow(_ label: String, _ remaining: Int64?, _ reset: Int64?) -> JSONObject {
        // The percent is what's left; the panel wants what's spent. Proto3
        // leaves a zero off the wire, so a window with nothing left carries no
        // percent.
        let left = max(0, min(100, remaining ?? 0))
        return ["label": label, "percent": Double(100 - left) / 100.0, "resetsAt": isoFromUnix(reset)]
    }

    static func parseUserStatus(_ payload: [UInt8]) -> (tierLabel: String, limits: [JSONObject]) {
        let status = protoFields(payload)
        let planStatus = message(status, 13)
        let plan = message(planStatus, 1)
        var tier = text(plan, 2)
        if tier.isEmpty { tier = varint(plan, 1).flatMap { teamsTier[$0] } ?? "" }
        if tier.isEmpty { tier = varint(status, 10).flatMap { teamsTier[$0] } ?? "" }

        var limits: [JSONObject] = []
        if !planStatus.isEmpty {
            // A credit plan leaves the quota percents at their defaults, so a
            // window only shows when the server dates its reset or the plan
            // bills by quota, and never when the plan hides it.
            let quotaPlan = varint(plan, 35) == 2
            for (label, hidden, remaining, reset) in [("Daily", UInt64(36), UInt64(14), UInt64(17)), ("Weekly", 37, 15, 18)] {
                if (varint(plan, hidden) ?? 0) != 0 { continue }
                if (varint(planStatus, reset) ?? 0) > 0 || quotaPlan {
                    limits.append(quotaWindow(label, varint(planStatus, remaining), varint(planStatus, reset)))
                }
            }
            // Monthly credit buckets exist only on credit plans, and last until
            // the plan's period ends; a quota plan reports no grant and is
            // skipped.
            let planEnd = isoFromUnix(varint(message(planStatus, 3), 1))
            for (label, limitField, usedField) in [("Prompt credits", UInt64(12), UInt64(6)), ("Flow credits", 13, 5), ("Flex credits", 14, 7)] {
                let limit = varint(plan, limitField) ?? 0
                let used = max(0, varint(planStatus, usedField) ?? 0)
                if limit > 0 {
                    limits.append(["label": label, "percent": min(1.0, Double(used) / Double(limit)), "resetsAt": planEnd])
                }
            }
        }
        return (tier, limits)
    }

    /// DEVIN_CACHE_DIR, else $XDG_CACHE_HOME/devin/cli, else (macOS, only
    /// when the XDG one is absent) ~/Library/Caches/devin/cli.
    static var userStatusDir: URL {
        if let dir = Env.get("DEVIN_CACHE_DIR") { return Paths.expand(dir) }
        let xdg = Paths.xdgCacheHome.appendingPathComponent("devin/cli", isDirectory: true)
        let mac = Paths.home.appendingPathComponent("Library/Caches/devin/cli", isDirectory: true)
        return !Paths.isDir(xdg) && Paths.isDir(mac) ? mac : xdg
    }

    static func signInTime() -> Double? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: credentialsPath.path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        return date.timeIntervalSince1970
    }

    static var signInStatePath: URL { Paths.cacheRoot.appendingPathComponent("devin-sign-in.json") }

    /// Which status caches belonged to the sign-in before this one.
    ///
    /// The allowance alone can't tell the old account's last fetch from the
    /// new one's first: both can land in the seconds before the rewrite. The
    /// cache this collector served under the previous sign-in is known to be
    /// the old account's, so it is remembered and kept out of that gap.
    static func signInState(_ signedInAt: Double) -> JSONObject {
        let state = readJSON(signInStatePath)
        let current = arr(state["current"]).compactMap { $0 as? String }
        let previous = arr(state["previous"]).compactMap { $0 as? String }
        if jsonNumber(state["signedInAt"]) != signedInAt {
            return ["signedInAt": signedInAt, "current": [String](), "previous": state["signedInAt"] != nil ? current : []]
        }
        return ["signedInAt": signedInAt, "current": current, "previous": previous]
    }

    static func rememberServed(_ state: JSONObject, _ name: String) {
        let current = state["current"] as? [String] ?? []
        if current.contains(name) { return }
        var updated = state
        updated["current"] = current + [name]
        do { try writeJSON(signInStatePath, updated) } catch { warn("could not write the sign-in state (\(error))", collector: "devin") }
    }

    /// The newest user-status cache fetched under the current sign-in, or nil.
    ///
    /// The CLI keeps one cache per sign-in and no marker of which is active, so
    /// the newest fetch wins, and fetches from before the last sign-in are
    /// dropped: after a switch with no fetch since, nothing qualifies rather
    /// than the previous account's numbers. Without a credentials file to date
    /// the sign-in, the newest fetch stands.
    static func readQuota() -> JSONObject? {
        let signedInAt = signInTime()
        let cutoff = signedInAt.map { $0 - signInAllowanceSeconds }
        let state = signedInAt.map(signInState)
        var best: (Double, (tierLabel: String, limits: [JSONObject]), String)?
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: userStatusDir.path)) ?? [])
            .filter { $0.hasPrefix("user_status.") && $0.hasSuffix(".bin") }.sorted()
        for name in names {
            let cache = readJSON(userStatusDir.appendingPathComponent(name))
            guard let payload = cache["payload"] as? String else { continue }
            guard let fetchedAt = epochSeconds(cache["fetched_at_secs"]) else { continue }
            if let cutoff, fetchedAt < cutoff { continue }
            if let state, let signedInAt, fetchedAt < signedInAt, (state["previous"] as? [String] ?? []).contains(name) { continue }
            guard let decoded = Data(base64Encoded: payload) else { continue }
            let quota = parseUserStatus([UInt8](decoded))
            if quota.limits.isEmpty && quota.tierLabel.isEmpty { continue }
            if best == nil || fetchedAt > best!.0 { best = (fetchedAt, quota, name) }
        }
        guard let (fetchedAt, quota, name) = best else { return nil }
        if let state { rememberServed(state, name) }
        let age = Date().timeIntervalSince1970 - fetchedAt
        return [
            "tierLabel": quota.tierLabel,
            // A window whose reset has passed is untouched, not unknown: it
            // comes back at zero with no reset time until the CLI fetches the
            // next one.
            "limits": openLimits(quota.limits),
            // Floored, never rounded: a stamp half a millisecond ahead reads as
            // a clock that went back.
            "limitsFetchedAt": Int64((fetchedAt * 1000).rounded(.down)),
            "limitsStale": !(age >= 0 && age < limitsCurrentEnoughSeconds),
        ]
    }

    // MARK: - record

    static func buildRecord(_ stats: JSONObject, _ unreadable: [URL]) -> JSONObject {
        let quota = readQuota()
        let signedIn = Paths.isFile(credentialsPath)
        let inUse = number(stats["totalPrompts"]) > 0 || !obj(stats["modelUsage"]).isEmpty
        // A sign-in with no sessions here has no local stats to show.
        let local = inUse || number(stats["totalSessions"]) > 0
        let quotaLimits = arr(quota?["limits"])
        var record = baseRecord("devin", "Devin", ["ready": inUse || signedIn || !quotaLimits.isEmpty, "hasLocalStats": local])
        if let quota {
            record.merge(quota) { _, new in new }
        } else if signedIn {
            record["usageStatusText"] = Status.limitsUnavailable("Devin")
            record["authHelpText"] = refreshHelp
        } else if inUse {
            record["usageStatusText"] = Status.waitingForAuth
            record["authHelpText"] = authHelp
        } else if !unreadable.isEmpty {
            // Nothing else to say, and a database that can't be read is trouble
            // the panel shows rather than a Devin it hides as unused.
            record["ready"] = true
            record["usageStatusText"] = Status.unavailable("Devin")
            record["authHelpText"] = "Couldn't read Devin's session database (" + unreadable.map(\.path).joined(separator: "; ") + ")."
        }
        record.merge(stats) { _, new in new }
        return record
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        // A scan served from the cache read every database.
        var unreadable: [URL] = []
        let (stats, _) = cachedScan(id, sources: Self.scanSources, maxAge: options.scanMaxAge) {
            Self.runLocalScans(&unreadable)
        }
        return Self.buildRecord(stats, unreadable)
    }
}
