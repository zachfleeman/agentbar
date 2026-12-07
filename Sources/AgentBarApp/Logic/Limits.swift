import Foundation

/// A model-scoped allowance drawn as a tick on its window's meter.
struct ScopedTick: Hashable, Sendable {
    var title: String
    var percent: Double
    var resetAt: String
}

/// One meter row's data.
struct LimitWindowRow: Hashable, Sendable {
    var title: String
    /// Fraction 0…1 (not clamped; the meter clamps).
    var percent: Double
    var resetAt: String
    var scoped: [ScopedTick] = []
}

/// Limits normalization. `nowMs` is the panel clock.
enum Limits {
    static func firstMatch(_ pattern: String, _ text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            Range(m.range(at: i), in: text).map { String(text[$0]) } ?? ""
        }
    }

    static func isLong(_ t: String) -> Bool {
        ["week", "7-day", "seven", "month", "30-day"].contains { t.contains($0) }
    }

    static func spanMs(_ label: String) -> Double {
        let t = label.lowercased()
        if t.contains("month") || t.contains("30-day") { return 30 * 86_400_000 }
        if isLong(t) { return 7 * 86_400_000 }
        if let m = firstMatch(#"(\d+)\s*-?\s*h(?:our)?\b"#, t), let n = Double(m[1]) { return n * 3_600_000 }
        if let m = firstMatch(#"(\d+)\s*-?\s*m(?:in(?:ute)?s?)?\b"#, t), let n = Double(m[1]) { return n * 60_000 }
        return 0
    }

    static func title(_ label: String) -> String {
        let t = label.lowercased()
        if t.contains("month") { return "Monthly" }
        if isLong(t) { return "Weekly" }
        // A span written in hours or minutes ("720h window", Codex's free
        // plan) is titled by its length, as the collectors title windows.
        let span = spanMs(label)
        if span >= 28 * 86_400_000 { return "Monthly" }
        if span >= 86_400_000 { return "Weekly" }
        if t.contains("session") || span > 0 { return "Session" }
        var plain = label
        if let r = plain.range(of: #"\s*\(.*\)\s*"#, options: .regularExpression) { plain.replaceSubrange(r, with: "") }
        plain = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? "Limit" : plain
    }

    static func window(label: String, percent: Double, resetAt: String, title t: String, nowMs: Double) -> LimitWindowRow {
        let reset = parseDateMs(resetAt)
        let expired = reset.isFinite && reset <= nowMs
        return LimitWindowRow(title: t.isEmpty ? title(label) : t, percent: expired ? 0 : percent,
                              resetAt: expired ? "" : resetAt)
    }

    /// NaN, negative or missing percents are dropped.
    static func windows(_ limits: [LimitEntry], nowMs: Double) -> [LimitWindowRow] {
        limits.compactMap { e in
            guard e.percent >= 0 else { return nil }
            return window(label: e.label, percent: e.percent, resetAt: e.resetsAt, title: e.title, nowMs: nowMs)
        }
    }

    /// "Fable Weekly" → (Fable, Weekly). A plain "Weekly" doesn't match.
    static func scopedPart(_ title: String) -> (model: String, window: String)? {
        guard let m = firstMatch(#"^(.+) (Session|Weekly|Monthly)$"#, title) else { return nil }
        return (m[1], m[2])
    }

    /// Unscoped windows in record order, scoped ones folded in as ticks;
    /// a scoped one with no base becomes its own row, after the others.
    static func displayWindows(_ limits: [LimitEntry], nowMs: Double) -> [LimitWindowRow] {
        let ws = windows(limits, nowMs: nowMs)
        var out: [LimitWindowRow] = []
        var byTitle: [String: Int] = [:]
        for w in ws where scopedPart(w.title) == nil {
            var w = w
            w.scoped = []
            byTitle[w.title] = out.count   // a later duplicate title wins
            out.append(w)
        }
        for w in ws {
            guard let part = scopedPart(w.title) else { continue }
            if let base = byTitle[part.window] {
                out[base].scoped.append(ScopedTick(title: part.model, percent: w.percent, resetAt: w.resetAt))
            } else {
                var w = w
                w.scoped = []
                out.append(w)
            }
        }
        return out
    }

    /// The highest percent (the first wins a tie).
    static func binding(_ ws: [LimitWindowRow]) -> LimitWindowRow? {
        var best: LimitWindowRow?
        for w in ws where best == nil || w.percent > best!.percent { best = w }
        return best
    }

    static func resetMs(_ w: LimitWindowRow?, nowMs: Double) -> Double {
        guard let w, !w.resetAt.isEmpty else { return -1 }
        let t = parseDateMs(w.resetAt)
        return t.isFinite ? t - nowMs : -1
    }
}
