import Foundation

// Days are local days, as the panel counts them; stamps are floored epoch ms.

public enum Day {
    nonisolated(unsafe) private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let lock = NSLock()

    public static func string(_ date: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    public static func parse(_ day: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        formatter.timeZone = .current
        return formatter.date(from: day)
    }

    public static var today: String { string(Date()) }

    /// The `count` local days ending with `end`, oldest first.
    public static func window(ending end: Date = Date(), count: Int) -> [String] {
        let cal = Calendar.current
        return (0..<count).reversed().map { string(cal.date(byAdding: .day, value: -$0, to: end)!) }
    }

    /// The last seven local days, oldest first, today last.
    public static var recent: [String] { window(count: 7) }
}

public func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

/// Whether a stamp is younger than the limit. A negative age is a stamp from
/// the future (the clock went back) and proves nothing.
public func ageBelow(_ stampSeconds: Double, _ limitSeconds: Double) -> Bool {
    let age = Date().timeIntervalSince1970 - stampSeconds
    return age >= 0 && age < limitSeconds
}

public enum ISOTime {
    /// Parse ISO 8601 with or without fractional seconds or zone; a time
    /// without a zone is UTC when `assumeUTC`, local otherwise (Python's
    /// naive datetime is local).
    public static func parse(_ raw: String, assumeUTC: Bool = false) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = full.date(from: text) { return d }
        full.formatOptions = [.withInternetDateTime]
        if let d = full.date(from: text) { return d }
        // Microseconds or more digits than ISO8601DateFormatter takes.
        if let regex = try? NSRegularExpression(pattern: #"^(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:?\d{2})?$"#),
           let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
            let base = String(text[Range(m.range(at: 1), in: text)!]).replacingOccurrences(of: " ", with: "T")
            var frac = 0.0
            if let r = Range(m.range(at: 2), in: text) { frac = Double("0" + text[r]) ?? 0 }
            var zone = m.range(at: 3).location != NSNotFound ? String(text[Range(m.range(at: 3), in: text)!]) : ""
            if zone.isEmpty {
                if assumeUTC { zone = "Z" } else {
                    let f = DateFormatter()
                    f.locale = Locale(identifier: "en_US_POSIX")
                    f.timeZone = .current
                    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
                    return f.date(from: base).map { $0.addingTimeInterval(frac) }
                }
            }
            full.formatOptions = [.withInternetDateTime]
            return full.date(from: base + zone).map { $0.addingTimeInterval(frac) }
        }
        let dayOnly = DateFormatter()
        dayOnly.locale = Locale(identifier: "en_US_POSIX")
        dayOnly.timeZone = assumeUTC ? TimeZone(identifier: "UTC") : .current
        dayOnly.dateFormat = "yyyy-MM-dd"
        return dayOnly.date(from: text)
    }

    /// The UTC ISO time the collectors print (`2026-12-06T18:00:00+00:00`).
    public static func string(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }

    /// A reset time as the service gave it: epoch seconds or ms, or ISO,
    /// normalized to ISO. Unparseable text is kept as it is.
    public static func normalizeReset(_ value: Any?) -> String {
        if value == nil || value is NSNull { return "" }
        let raw = str(value).trimmingCharacters(in: .whitespaces)
        if raw.isEmpty { return "" }
        if raw.allSatisfy(\.isASCII) && raw.allSatisfy(\.isNumber), var ts = Double(raw) {
            if ts < 1e12 { ts *= 1000 }
            return string(Date(timeIntervalSince1970: ts / 1000))
        }
        if let d = parse(raw, assumeUTC: true) { return string(d) }
        return raw
    }
}

/// The local day a row was spent on, or nil when its time can't be trusted
/// (the caller skips that row). A row with no time at all is today's. Epoch
/// seconds or ms, digit strings and ISO times are read; anything outside
/// 2000–2100 is a damaged stamp.
public func localDay(_ value: Any?) -> String? {
    guard let value, !(value is NSNull) else { return Day.today }
    var v: Any = value
    if let s = value as? String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty, t.count <= 20, t.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Double(t) { v = NSNumber(value: n) }
    }
    if isJSONBool(v) { return nil }
    var date: Date?
    if let n = jsonNumber(v) ?? (v as? Double) ?? (v as? Int).map(Double.init) {
        guard number(n) > 0 else { return nil }
        var seconds = n.rounded(.down)
        if seconds > 10_000_000_000 { seconds /= 1000 }
        date = Date(timeIntervalSince1970: seconds)
    } else if let s = v as? String {
        date = ISOTime.parse(s)
    }
    guard let d = date else { return nil }
    let year = Calendar.current.component(.year, from: d)
    guard (2000...2100).contains(year) else { return nil }
    return Day.string(d)
}
