import CryptoKit
import Foundation

// MARK: - Locks

/// Hold flock on `url` for `body`, or run it unlocked when the lock file
/// isn't a regular file of ours that others can't write: the lock only
/// dedups concurrent runs.
public func withExclusiveLock<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
    let flags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    var fd = open(url.path, flags | O_EXCL, 0o600)
    if fd < 0 && errno == EEXIST { fd = open(url.path, flags) }
    if fd >= 0 {
        var info = stat()
        if fstat(fd, &info) != 0 || (info.st_mode & S_IFMT) != S_IFREG || info.st_nlink == 0
            || info.st_uid != geteuid() || (info.st_mode & 0o022) != 0 || flock(fd, LOCK_EX) != 0 {
            close(fd); fd = -1
        }
    }
    defer { if fd >= 0 { close(fd) } }
    return try body()
}

public func sha256Hex(_ text: String, prefix: Int = 16) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(prefix).description
}

public func sha1Hex(_ text: String, prefix: Int = 16) -> String {
    Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(prefix).description
}

// MARK: - Scan cache

public let SCAN_CACHE_VERSION = 2
let STATS_KEYS = ["todayPrompts", "todayTotalTokens", "recentDays", "activeDates", "modelUsage"]

public struct CollectOptions: Sendable {
    public var force: Bool
    public var limitsOnly: Bool
    public init(force: Bool = false, limitsOnly: Bool = false) { self.force = force; self.limitsOnly = limitsOnly }

    /// How old a cached scan this run may reuse.
    public var scanMaxAge: Double { force ? 0 : (limitsOnly ? LIMITS_ONLY_REUSE_SECONDS : SCAN_REUSE_SECONDS) }
}

func readCachedScan(_ file: URL, maxAge: Double, match: JSONObject) -> JSONObject? {
    let cached = readJSON(file)
    guard number(cached["schemaVersion"]) == SCAN_CACHE_VERSION, str(cached["scanDate"]) == Day.today else { return nil }
    for (key, value) in match where !jsonEqual(cached[key], value) { return nil }
    guard ageBelow(Double(stamp(cached["scannedAtMs"])) / 1000, maxAge) else { return nil }
    guard let stats = cached["stats"] as? JSONObject, STATS_KEYS.allSatisfy({ stats[$0] != nil }) else { return nil }
    return stats
}

func jsonEqual(_ a: Any?, _ b: Any?) -> Bool {
    switch (a, b) {
    case (nil, nil): return true
    case (nil, _), (_, nil): return false
    default:
        let wrap: (Any) -> Data? = { try? JSONSerialization.data(withJSONObject: ["v": $0], options: [.sortedKeys, .fragmentsAllowed]) }
        return wrap(a!) == wrap(b!)
    }
}

/// Local stats from a scan cached per day, or from `scan` under flock.
/// `scan` returns (stats, complete); only a complete scan is kept. `match`
/// names options the scan applied, required to match on reuse. The cache is
/// a pure optimization: any failure degrades to a direct scan.
public func cachedScan(_ agentID: String, sources: [String], maxAge: Double, match: JSONObject = [:],
                       _ scan: () -> (JSONObject, Bool)) -> (stats: JSONObject, complete: Bool) {
    let digest = sha1Hex(sources.joined(separator: "\0"))
    let root = Paths.cacheRoot
    let file = root.appendingPathComponent("\(agentID)-scan-\(digest).json")
    let lock = root.appendingPathComponent("\(agentID)-scan-\(digest).lock")
    if let cached = readCachedScan(file, maxAge: maxAge, match: match) { return (cached, true) }
    return withExclusiveLock(lock) {
        if let cached = readCachedScan(file, maxAge: maxAge, match: match) { return (cached, true) }
        let (stats, complete) = scan()
        if complete {
            var payload: JSONObject = ["schemaVersion": SCAN_CACHE_VERSION, "scanDate": Day.today, "scannedAtMs": nowMs(), "stats": stats]
            payload.merge(match) { _, new in new }
            do { try writeJSON(file, payload) } catch { warn("could not write usage cache (\(error))", collector: agentID) }
        }
        return (stats, complete)
    }
}

// MARK: - Limits cache

/// A kept window whose reset has passed comes back at percent 0 with
/// resetsAt "": renewed, not unknown. Never dropped.
public func openLimits(_ entries: Any?) -> [JSONObject] {
    let now = Date()
    return arr(entries).compactMap { $0 as? JSONObject }.map { entry in
        let raw = str(entry["resetsAt"])
        guard !raw.isEmpty, let resets = ISOTime.parse(raw, assumeUTC: true), resets <= now else { return entry }
        var e = entry
        e["percent"] = 0.0
        e["resetsAt"] = ""
        return e
    }
}

/// One credential's last good answer at `<id>-<kind>-<hash>.json`, keyed by
/// who the credential signs in as, so another sign-in never shows its numbers.
public final class LimitsCache {
    public let url: URL
    public private(set) var data: JSONObject = [:]
    public private(set) var fetchedAt: Int64 = 0
    public private(set) var limits: [JSONObject] = []

    public convenience init(_ agentID: String, _ identity: String..., kind: String = "limits") {
        let digest = sha256Hex(identity.joined(separator: "\0"))
        self.init(at: Paths.cacheRoot.appendingPathComponent("\(agentID)-\(kind)-\(digest).json"))
    }

    public init(at url: URL) {
        self.url = url
        reload()
    }

    public static func named(_ name: String) -> LimitsCache { LimitsCache(at: Paths.cacheRoot.appendingPathComponent(name)) }

    public func reload() {
        data = readJSON(url)
        fetchedAt = stamp(data["fetchedAtMs"])
        limits = openLimits(data["limits"])
    }

    public func youngerThan(_ seconds: Double) -> Bool { ageBelow(Double(fetchedAt) / 1000, seconds) }

    /// Whether the kept answer stands in for a probe: recent, and no --force.
    public func fresh(_ force: Bool, seconds: Double = PROBE_MIN_INTERVAL_SECONDS, allowEmpty: Bool = false) -> Bool {
        if force || !youngerThan(seconds) { return false }
        return !limits.isEmpty || (allowEmpty && fetchedAt > 0)
    }

    /// The stale fallback: the kept limits and their limitsFetchedAt.
    public func kept() -> (limits: [JSONObject], fetchedAt: Int64) { (limits, limits.isEmpty ? 0 : fetchedAt) }

    /// Keep a good answer, stamped now. With `onlyIfNewer` a file another run
    /// stamped later (up to five minutes ahead) is left alone.
    @discardableResult
    public func save(_ limits: [JSONObject], onlyIfNewer: Bool = false, extra: JSONObject = [:]) -> Int64 {
        let now = nowMs()
        var payload: JSONObject = ["fetchedAtMs": now, "limits": limits]
        payload.merge(extra) { _, new in new }
        let keptStamp = onlyIfNewer ? stamp(readJSON(url)["fetchedAtMs"]) : 0
        if !(now < keptStamp && keptStamp <= now + 300_000) {
            do { try writeJSON(url, payload) } catch { warn("could not write limits cache (\(error))") }
        }
        data = payload
        fetchedAt = now
        self.limits = openLimits(limits)
        return now
    }

    public func lock<T>(_ body: () throws -> T) rethrows -> T {
        try withExclusiveLock(url.deletingPathExtension().appendingPathExtension("lock"), body)
    }
}
