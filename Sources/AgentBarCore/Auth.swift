import Foundation

// MARK: - Tokens

public enum JWT {
    /// The claims a JWT carries, read without checking its signature (only
    /// ever to tell whose it is, or when it lapses), [:] for anything else.
    public static func claims(_ token: String?) -> JSONObject {
        guard let token else { return [:] }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return [:] }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64), let parsed = parseJSON(data) as? JSONObject else { return [:] }
        return parsed
    }

    /// A sign-in token whose expiry has passed. An opaque key never lapses.
    public static func lapsed(_ token: String) -> Bool {
        let exp = finite(claims(token)["exp"])
        return exp > 0 && exp <= Date().timeIntervalSince1970
    }

    /// Who a token signs in as (its subject); an opaque key stands for itself
    /// (caches hash it, never store it).
    public static func accountKey(_ token: String) -> String {
        let sub = str(claims(token)["sub"])
        return sub.isEmpty ? token : sub
    }
}

// MARK: - Accounts

/// A second (third…) sign-in of the same agent, registered with
/// `agentbar account add`, in `accounts/<agent>.json`:
/// `{active, threshold, accounts: [{id, label, email, plan, home, login, primary}]}`.
public struct Accounts {
    public static func registryURL(_ agent: String) -> URL { Paths.accountsDir.appendingPathComponent("\(agent).json") }

    /// The registered accounts, each marked `active` and carrying the alert
    /// threshold as `switch`. Only a registry holding a second account
    /// matters: with one, the record is what it always was.
    public static func registered(_ agent: String) -> [JSONObject] {
        let registry = readJSON(registryURL(agent))
        var accounts = arr(registry["accounts"]).compactMap { $0 as? JSONObject }.filter { !str($0["id"]).isEmpty }
        guard accounts.count >= 2 else { return [] }
        var active = str(registry["active"])
        if !accounts.contains(where: { str($0["id"]) == active }) { active = str(accounts[0]["id"]) }
        let raw = registry["threshold"]
        let threshold = (jsonNumber(raw) != nil || raw is String) && finite(raw) > 0 ? max(50, min(100, Int(finite(raw)))) : 95
        for i in accounts.indices {
            accounts[i]["active"] = str(accounts[i]["id"]) == active
            accounts[i]["switch"] = ["threshold": threshold]
        }
        return accounts
    }

    /// One registered account in the record's `accounts`.
    public static func entry(_ account: JSONObject, limits: LimitsResult, plan: String, extra: JSONObject = [:]) -> JSONObject {
        var e: JSONObject = [
            "id": str(account["id"]),
            "label": str(account["label"]).isEmpty ? str(account["id"]) : str(account["label"]),
            "email": str(account["email"]),
            "plan": plan.isEmpty ? str(account["plan"]) : plan,
            "active": account["active"] as? Bool ?? false,
            "primary": account["primary"] as? Bool ?? false,
            "limits": limits.limits,
            "stale": !limits.live && !limits.limits.isEmpty,
            "fetchedAt": limits.fetchedAtMs,
            "usageStatusText": limits.usageStatusText,
            "authHelpText": limits.authHelpText,
            "retryAdvised": limits.retryAdvised,
        ]
        e.merge(extra) { _, new in new }
        return e
    }
}

/// What one limits check answered: the windows, whether they are live
/// (probed now or within the reuse window), when measured, and status text.
public struct LimitsResult {
    public var limits: [JSONObject] = []
    public var usageStatusText = ""
    public var authHelpText = ""
    public var live = false
    public var fetchedAtMs: Int64 = 0
    public var retryAdvised = false
    public var extra: JSONObject = [:]
    public init() {}

    public var stale: Bool { !live && !limits.isEmpty }

    /// Copy the limits fields into a record.
    public func apply(to record: inout JSONObject) {
        record["limits"] = limits
        record["usageStatusText"] = usageStatusText
        record["authHelpText"] = authHelpText
        record["limitsStale"] = stale
        record["limitsFetchedAt"] = stale || live ? fetchedAtMs : 0
        if retryAdvised { record["retryAdvised"] = true }
    }
}

// MARK: - Routing: which collector bills what a base URL serves.

public enum Routing {
    public static let providerHosts: [(String, String)] = [
        ("api.z.ai", "zai"), ("open.bigmodel.cn", "zai"), ("ollama.com", "ollama"),
        ("api.minimax.io", "minimax"), ("api.minimaxi.com", "minimax"), ("api.deepseek.com", "deepseek"),
        ("api.moonshot.ai", "kimi"), ("api.moonshot.cn", "kimi"), ("api.kimi.com", "kimi"), ("api.kimi.ai", "kimi"),
        ("aliyuncs.com", "qwen"), ("alibabacloud.com", "qwen"), ("qwen.ai", "qwen"),
        ("openrouter.ai", "openrouter"), ("api.synthetic.new", "synthetic"), ("kimchi.dev", "kimchi"),
    ]

    public static func host(_ url: String?) -> String {
        guard let url = url?.trimmingCharacters(in: .whitespaces), !url.isEmpty,
              let host = URLComponents(string: url)?.host else { return "" }
        var h = host.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        return h.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    /// This machine, a private or link-local address, or a LAN name.
    public static func selfHosted(_ url: String?) -> Bool {
        let h = host(url)
        if h.isEmpty { return false }
        if h == "localhost" { return true }
        if let ip = IPAddress(h) { return ip.isLoopback || ip.isPrivate || ip.isLinkLocal }
        if !h.contains(".") { return true }
        return [".home", ".lan", ".local", ".internal", ".localdomain", ".home.arpa"].contains { h.hasSuffix($0) }
    }

    /// A provider host's collector, `local` for the user's hardware, or "".
    public static func endpointOwner(_ url: String?) -> String {
        let h = host(url)
        if h.isEmpty { return "" }
        if let owner = providerHosts.first(where: { h == $0.0 || h.hasSuffix("." + $0.0) })?.1 { return owner }
        return selfHosted(url) ? "local" : ""
    }

    /// One of Ollama's hosted models (a `:cloud` or `-cloud` tag).
    public static func cloudModel(_ model: String?) -> Bool {
        let text = (model ?? "").lowercased()
        guard let colon = text.lastIndex(of: ":") else { return false }
        let tag = text[text.index(after: colon)...]
        return tag == "cloud" || tag.hasSuffix("-cloud")
    }

    public static let claudeCodeModelOwners: [(String, String)] = [
        ("glm-", "zai"), ("minimax-", "minimax"), ("deepseek-", "deepseek"), ("kimi-", "kimi"),
        ("moonshot", "kimi"), ("hf:", "synthetic"), ("syn:", "synthetic"),
    ]

    /// The kind of endpoint Claude Code is sent to: "" for Anthropic's own,
    /// a provider id, `local`, or `other` for a host nothing can place.
    public static func claudeCodeEndpoint(_ baseURL: String) -> String {
        let h = host(baseURL)
        if h.isEmpty || h == "anthropic.com" || h.hasSuffix(".anthropic.com") { return "" }
        let owner = endpointOwner(baseURL)
        return owner.isEmpty ? "other" : owner
    }

    /// The collector that counts a Claude Code reply by `model` (nil model:
    /// a prompt no reply answered) while Claude Code is sent to `baseURL`,
    /// or nil when nothing can say who billed it.
    public static func claudeCodeOwner(_ model: String?, baseURL: String = "") -> String? {
        let endpoint = claudeCodeEndpoint(baseURL)
        if !["", "local", "other"].contains(endpoint) { return endpoint }
        let name = model?.lowercased() ?? ""
        if cloudModel(name) { return "ollama" }
        if model == nil || name.contains("claude") { return "claude" }
        if endpoint == "local" { return "local" }
        if endpoint == "other" { return nil }
        return claudeCodeModelOwners.first { name.hasPrefix($0.0) }?.1
    }
}

/// Just enough of an IP address to classify it.
struct IPAddress {
    let bytes: [UInt8]
    init?(_ text: String) {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else { return nil }
    }
    var isV4: Bool { bytes.count == 4 }
    var isLoopback: Bool { isV4 ? bytes[0] == 127 : bytes == Array(repeating: 0, count: 15) + [1] }
    var isLinkLocal: Bool { isV4 ? (bytes[0] == 169 && bytes[1] == 254) : (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80) }
    var isPrivate: Bool {
        if isV4 {
            return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
                || (bytes[0] == 100 && (64...127).contains(bytes[1])) || bytes[0] == 0
        }
        return bytes[0] & 0xfe == 0xfc
    }
}
