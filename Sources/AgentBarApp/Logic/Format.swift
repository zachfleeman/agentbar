import Foundation

/// Text helpers (spec §5.2, §5.3). Numbers are ungrouped, as upstream
/// prints them ("$1234.50", "1000.0K"), for parity (§9.3 #22).
enum Fmt {
    /// `formatNumber(n, d?)`: `String(n)` without decimals, `toFixed(d)` with.
    static func number(_ n: Double, _ digits: Int? = nil) -> String {
        guard n.isFinite else { return n.isNaN ? "NaN" : (n > 0 ? "Infinity" : "-Infinity") }
        if let digits { return String(format: "%.\(digits)f", n) }
        if n == n.rounded(), abs(n) < 1e21 { return String(Int64(n)) }
        return String(n)
    }
    static func number(_ n: Int) -> String { String(n) }

    /// "%1", "%2", "%3" filled in order.
    static func fill(_ template: String, _ args: String...) -> String {
        var out = template
        for (i, a) in args.enumerated() { out = out.replacingOccurrences(of: "%\(i + 1)", with: a) }
        return out
    }

    /// English one/other on the raw count.
    static func plural(_ count: Double, _ one: String, _ other: String, _ args: String...) -> String {
        var out = count == 1 ? one : other
        for (i, a) in args.enumerated() { out = out.replacingOccurrences(of: "%\(i + 1)", with: a) }
        return out
    }

    /// "1.0K", not "1K".
    static func tokenCount(_ n: Double?) -> String {
        guard let n else { return "0" }
        if n >= 1e9 { return number(n / 1e9, 1) + "B" }
        if n >= 1e6 { return number(n / 1e6, 1) + "M" }
        if n >= 1e3 { return number(n / 1e3, 1) + "K" }
        return number(n)
    }

    /// "2h 13m", "3d 4h", "1m"; "now" for zero or less.
    static func duration(_ ms: Double) -> String {
        guard ms > 0 else { return "now" }
        let minutes = Int((ms / 60000).rounded(.down)), hours = minutes / 60, days = hours / 24
        if days > 0 { return "\(days)d \(hours % 24)h" }
        if hours > 0 { return "\(hours)h \(minutes % 60)m" }
        return "\(max(1, minutes))m"
    }

    static func windowDisplayTitle(_ t: String) -> String {
        switch t {
        case "Session", "Weekly", "Monthly", "Spend limit", "Limit": return t
        default:
            if let part = Limits.scopedPart(t) { return "\(part.model) \(part.window)" }
            return t
        }
    }

    static func scopedAllowanceText(_ s: ScopedTick, _ windowTitle: String) -> String {
        let pct = number((s.percent * 100).rounded())
        switch windowTitle {
        case "Session", "Weekly", "Monthly":
            return "\(s.title): \(pct)% of its \(windowTitle.lowercased()) allowance"
        default:
            return "\(s.title): \(pct)% of its \(windowDisplayTitle(windowTitle)) allowance"
        }
    }

    static func planLabel(_ tier: String) -> String {
        if tier == "Prepaid" || tier.isEmpty { return tier }
        return tier.prefix(1).uppercased() + tier.dropFirst()
    }

    /// Collectors write fixed English and AgentBar is English only, so these
    /// map to themselves (upstream localizes them).
    static func statusDisplayText(_ s: String) -> String { s }
    static func helpDisplayText(_ h: String) -> String { h }

    static func friendlyModelName(_ id: String) -> String {
        guard !id.isEmpty else { return "Unknown" }
        var name = id
        if name.hasPrefix("claude-") { name.removeFirst(7) }
        if let r = name.range(of: #"-\d{8}$"#, options: .regularExpression) { name.removeSubrange(r) }
        var words: [String] = [], version: [String] = []
        for part in name.split(separator: "-", omittingEmptySubsequences: true).map(String.init) {
            if part.first?.isNumber == true, part.first!.isASCII { version.append(part); continue }
            if !version.isEmpty { words.append(version.joined(separator: ".")); version = [] }
            switch part {
            case "gpt": words.append("GPT")
            case "deepseek": words.append("DeepSeek")
            default: words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        if !version.isEmpty { words.append(version.joined(separator: ".")) }
        let out = words.joined(separator: " ")
        return out.isEmpty ? "Unknown" : out
    }

    /// The full weekday name of "YYYY-MM-DD"; unparseable dates raw.
    static func dayName(_ date: String) -> String {
        guard let d = localDay(date) else { return date }
        let f = DateFormatter()
        f.locale = Locale.current
        f.setLocalizedDateFormatFromTemplate("EEEE")
        return f.string(from: d)
    }

    /// "YYYY-MM-DD" at local noon.
    static func localDay(_ date: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: date + "T12:00:00")
    }

    static func ymd(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    // MARK: Money (§5.3)

    static func currencyPrefix(_ c: String) -> String {
        let code = (c.isEmpty ? "USD" : c).uppercased()
        switch code {
        case "USD": return "$"
        case "EUR": return "€"
        case "GBP": return "£"
        default: return code + " "
        }
    }

    static func money(_ v: Double, _ c: String) -> String { currencyPrefix(c) + number(v.isFinite ? v : 0, 2) }

    static func balanceAlarming(_ b: Balance?) -> Bool {
        guard let b, b.funded > 0 else { return false }
        return b.remaining / b.funded <= 0.1
    }

    static func spendAlarming(_ s: Spend?) -> Bool {
        guard let s, s.cap > 0 else { return false }
        return s.amount / s.cap >= 0.9
    }

    static func spendValueText(_ s: Spend) -> String {
        let amount = money(s.amount, s.currency)
        if s.estimated { return "≈ \(amount)" }
        if s.cap > 0 { return "\(amount) of \(money(s.cap, s.currency))" }
        return amount
    }

    /// A spend bar's tooltip.
    static func spendDayText(_ s: Spend, recentDays: [DayCount], index i: Int, now: Date) -> String {
        guard i >= 0, i < s.days.count else { return "" }
        let recent = s.utc ? [] : recentDays
        let last = !s.through.isEmpty ? s.through : (recent.last?.date ?? "")
        var day = (last.isEmpty ? nil : localDay(last)) ?? now
        day = Calendar.current.date(byAdding: .day, value: -(s.days.count - 1 - i), to: day) ?? day
        let f = DateFormatter()
        f.locale = Locale.current
        f.setLocalizedDateFormatFromTemplate("d MMM")
        let label = f.string(from: day)
        var cost = money(s.days[i], s.currency)
        if s.estimated { cost = "≈ " + cost }
        let key = ymd(day)
        let tokens = recent.first { $0.date == key }?.messageCount ?? 0
        if tokens > 0 {
            return plural(Double(tokens), "%1: %2 for %3 token", "%1: %2 for %3 tokens", label, cost, tokenCount(Double(tokens)))
        }
        return "\(label): \(cost)"
    }

    static func resetCreditsText(_ c: ResetCredits?, nowMs: Double) -> String {
        guard let c, c.available > 0 else { return "" }
        let n = c.available
        let exp = parseDateMs(c.nextExpiresAt)
        if exp.isFinite, exp > nowMs {
            return plural(n, "%1 free reset · next expires in %2", "%1 free resets · next expires in %2",
                          number(n), duration(exp - nowMs))
        }
        return plural(n, "%1 free reset", "%1 free resets", number(n))
    }

    static func cliInstallTitle(_ stage: String) -> String {
        switch stage {
        case "downloading": return "Downloading"
        case "verifying": return "Verifying"
        default: return "Installing"
        }
    }

    static func downloadRate(_ bytesPerSec: Double) -> String {
        bytesPerSec > 0 ? "\(number((bytesPerSec / 1e6).rounded())) MB/s" : ""
    }
}
