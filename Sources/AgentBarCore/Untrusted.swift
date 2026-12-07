import Foundation

// Reading untrusted values the same way everywhere (collectors.py's obj,
// number, token_count, dollars, usage_tokens, finite, stamp). Anything read
// from disk or the network goes through these: a value of the wrong shape
// reads as nothing, never a crash.

public typealias JSONObject = [String: Any]

/// A count or time is untrusted at or past this.
public let numberCeiling: Double = 1e15

/// A nested field of the wrong shape reads as empty.
@inline(__always)
public func obj(_ value: Any?) -> JSONObject {
    value as? JSONObject ?? [:]
}

@inline(__always)
public func arr(_ value: Any?) -> [Any] {
    value as? [Any] ?? []
}

/// Whether a parsed JSON value is a boolean. JSONSerialization hands booleans
/// back as NSNumber, which also casts to Int/Double, so check the CF type.
public func isJSONBool(_ value: Any?) -> Bool {
    guard let n = value as? NSNumber else { return false }
    return CFGetTypeID(n) == CFBooleanGetTypeID()
}

/// A plain JSON number (not a boolean, not a string).
public func jsonNumber(_ value: Any?) -> Double? {
    guard let n = value as? NSNumber, !isJSONBool(n) else { return nil }
    return n.doubleValue
}

/// A count or time from disk or the network, 0 when it can't be trusted.
/// Strings of digits are read, as Python's float() reads them.
public func number(_ value: Any?) -> Int {
    if value == nil || value is NSNull || isJSONBool(value) { return 0 }
    var d: Double?
    if let n = jsonNumber(value) {
        d = n
    } else if let s = value as? String {
        d = Double(s.trimmingCharacters(in: .whitespaces))
        if s.isEmpty { d = 0 }
    } else if let i = value as? Int {
        d = Double(i)
    } else if let x = value as? Double {
        d = x
    }
    guard let n = d, n.isFinite, n >= 0, n < numberCeiling else { return 0 }
    return Int(n.rounded(.toNearestOrEven))
}

/// A token count from disk: only a plain JSON number number() trusts.
public func tokenCount(_ value: Any?) -> Int {
    guard jsonNumber(value) != nil || value is Int || value is Double else { return 0 }
    if isJSONBool(value) { return 0 }
    return number(value)
}

/// A cost a store wrote beside a reply, 0 unless a finite, positive, sane number.
public func dollars(_ value: Any?) -> Double {
    guard let n = jsonNumber(value) ?? (value as? Double), n.isFinite, n > 0, n < numberCeiling else { return 0 }
    return n
}

/// pi, omp, and the harnesses that copy them spell usage camelCase or
/// snake_case; the first spelling present wins.
public func usageTokens(_ usage: JSONObject, _ keys: String...) -> Int {
    for key in keys where usage.keys.contains(key) {
        return tokenCount(usage[key])
    }
    return 0
}

/// A float from an answer or a token, 0 when it isn't a finite number.
public func finite(_ value: Any?) -> Double {
    if value == nil || isJSONBool(value) { return 0 }
    if let n = jsonNumber(value) { return n.isFinite ? n : 0 }
    if let s = value as? String, let n = Double(s.trimmingCharacters(in: .whitespaces)) { return n.isFinite ? n : 0 }
    if let n = value as? Double { return n.isFinite ? n : 0 }
    if let n = value as? Int { return Double(n) }
    return 0
}

/// An epoch-ms stamp a collector wrote, read back without trusting it.
public func stamp(_ value: Any?) -> Int64 {
    guard let n = jsonNumber(value), n.isFinite else { return 0 }
    return max(0, Int64(n))
}

public func str(_ value: Any?) -> String {
    switch value {
    case let s as String: return s
    case nil, is NSNull: return ""
    case let n as NSNumber where !isJSONBool(n): return n.stringValue
    default: return ""
    }
}

// MARK: - JSON files

public func parseJSON(_ data: Data) -> Any? {
    try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
}

/// A JSON object from disk, [:] when missing, unreadable, or not an object.
/// Read whatever the file's time: freshness is judged by stamps inside.
public func readJSON(_ url: URL) -> JSONObject {
    guard let data = try? Data(contentsOf: url), let parsed = parseJSON(data) as? JSONObject else { return [:] }
    return parsed
}

/// Replace `url` atomically with `payload` as compact JSON. A temp name unique
/// to this writer, since several collectors run at once.
public func writeJSON(_ url: URL, _ payload: Any, sorted: Bool = false, mode: Int16 = 0o644) throws {
    var options: JSONSerialization.WritingOptions = [.withoutEscapingSlashes]
    if sorted { options.insert(.sortedKeys) }
    var data = try JSONSerialization.data(withJSONObject: sanitizeFinite(payload), options: options)
    data.append(0x0A)
    try writeAtomically(url, data, mode: mode)
}

public func writeAtomically(_ url: URL, _ data: Data, mode: Int16 = 0o644) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).\(UInt32.random(in: 0...UInt32.max)).tmp")
    do {
        try data.write(to: tmp, options: [.withoutOverwriting])
        chmod(tmp.path, mode_t(mode))
        if rename(tmp.path, url.path) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    } catch {
        try? FileManager.default.removeItem(at: tmp)
        throw error
    }
}

/// NaN and infinities aren't JSON: they print as 0 so one bad number never
/// costs the whole record.
public func sanitizeFinite(_ value: Any) -> Any {
    switch value {
    case let d as Double where !isJSONBool(value): return d.isFinite ? d : 0
    case let dict as [String: Any]: return dict.mapValues(sanitizeFinite)
    case let list as [Any]: return list.map(sanitizeFinite)
    default: return value
    }
}

extension String {
    /// Keep only [A-Za-z0-9_-], as the collectors key caches by identity.
    public var cacheSafe: String { String(unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-" }.map(Character.init)) }
}
