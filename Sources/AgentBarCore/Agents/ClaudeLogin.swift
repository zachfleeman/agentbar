import CryptoKit
import Foundation

// Where a Claude Code login lives on macOS.
//
// Upstream moves `<home>/.credentials.json` between homes. On a Mac Claude
// Code keeps that same JSON in the login Keychain instead (falling back to
// the file only when the Keychain can't be used), as a generic password:
//
//   account  $USER
//   service  "Claude Code-credentials"                 CLAUDE_CONFIG_DIR unset
//            "Claude Code-credentials-<sha8>"          CLAUDE_CONFIG_DIR set
//
// where <sha8> is the first 8 hex digits of SHA-256 of CLAUDE_CONFIG_DIR's
// value exactly as given (NFC-normalized; not resolved, a trailing slash
// counts). Found in Claude Code 2.1.337's bundle (`VX()`), and confirmed by
// running it with a stand-in `security` that only logged the service asked
// for. A set CLAUDE_CONFIG_DIR always hashes, even when it names ~/.claude.
//
// A login too large for one item spills sections into
// "<service>-overflow-a" / "-overflow-b", sealed with a key the main item
// holds, so all three move together and verbatim.
//
// So a home's login is keyed by the string its sessions are started with:
// the primary home (~/.claude) by no CLAUDE_CONFIG_DIR at all, every other
// by its path, which is why AgentBar always launches a home by the same
// `URL.path` it stores in the registry.

public enum ClaudeLogin {
    public static let baseService = "Claude Code-credentials"
    public static let overflowSlots = ["a", "b"]

    /// The Keychain service Claude Code reads its login from, for sessions
    /// started with `CLAUDE_CONFIG_DIR=configDir` (nil: unset).
    public static func service(configDir: String?) -> String {
        guard let dir = configDir else { return baseService }
        let digest = SHA256.hash(data: Data(dir.precomposedStringWithCanonicalMapping.utf8))
        return baseService + "-" + digest.map { String(format: "%02x", $0) }.joined().prefix(8)
    }

    /// The CLAUDE_CONFIG_DIR a home is started with: none for the primary.
    public static func configDir(for home: URL) -> String? {
        AccountState.envPath(home) == AccountState.envPath(AccountState.primaryHome(.claude)) ? nil : AccountState.envPath(home)
    }

    public static func service(for home: URL) -> String { service(configDir: configDir(for: home)) }

    /// The account attribute Claude Code files its items under.
    public static var keychainAccount: String {
        if let user = Env.get("USER"), user.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil { return user }
        let name = NSUserName()
        return name.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil ? name : "claude-code-user"
    }

    /// One home's whole login: the main item and any overflow sections, or
    /// the plaintext file when that's where Claude Code put it.
    public struct Blob: Equatable {
        public var main: String
        public var overflow: [String: String] = [:]
        public var fromFile = false
    }

    public static func credentialsFile(_ home: URL) -> URL { home.appendingPathComponent(".credentials.json") }

    public static func read(_ home: URL) -> Blob? {
        let store = AgentRuntime.secrets
        let service = service(for: home)
        if let main = store.read(service: service, account: keychainAccount) {
            var blob = Blob(main: main)
            for slot in overflowSlots {
                if let section = store.read(service: "\(service)-overflow-\(slot)", account: keychainAccount) { blob.overflow[slot] = section }
            }
            return blob
        }
        if let data = try? Data(contentsOf: credentialsFile(home)), let text = String(data: data, encoding: .utf8) {
            return Blob(main: text, fromFile: true)
        }
        return nil
    }

    /// The `claudeAiOauth` a home is signed in with, [:] for none.
    public static func oauth(_ home: URL) -> JSONObject {
        guard let blob = read(home), let data = blob.main.data(using: .utf8) else { return [:] }
        return obj(obj(parseJSON(data))["claudeAiOauth"])
    }

    public static func hasLogin(_ home: URL) -> Bool { !oauth(home).isEmpty }

    /// Put a login in a home, replacing whatever was there. Written where
    /// Claude Code reads first: the Keychain.
    public static func write(_ home: URL, _ blob: Blob) throws {
        let store = AgentRuntime.secrets
        let service = service(for: home)
        try store.write(service: service, account: keychainAccount, value: blob.main)
        for slot in overflowSlots {
            let name = "\(service)-overflow-\(slot)"
            if let section = blob.overflow[slot] {
                try store.write(service: name, account: keychainAccount, value: section)
            } else {
                store.delete(service: name, account: keychainAccount)
            }
        }
        // A plaintext copy left beside it would be a second, dying copy of a
        // refresh token that works once.
        try? FileManager.default.removeItem(at: credentialsFile(home))
    }

    /// Take a home's login away, wherever it is.
    public static func forget(_ home: URL) {
        let store = AgentRuntime.secrets
        let service = service(for: home)
        store.delete(service: service, account: keychainAccount)
        for slot in overflowSlots { store.delete(service: "\(service)-overflow-\(slot)", account: keychainAccount) }
        try? FileManager.default.removeItem(at: credentialsFile(home))
    }
}
