import Foundation

// Generic-password items in the login Keychain, behind a protocol so the
// account switching that moves them can be tested against a fake.
//
// The real store goes through /usr/bin/security, as Claude Code itself does:
// it's on the ACL of every item Claude Code (or this store) creates, so
// reading and rewriting them asks nothing. A secret travels only through a
// pipe: read from `find-generic-password -w`'s stdout into memory, written
// as `add-generic-password … -X <hex>` on `security -i`'s stdin. Never argv,
// never stdout or stderr of this process, never a log.

public struct SecretStoreError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public protocol SecretStore: AnyObject {
    /// The item's secret, nil when there's no such item (or it can't be read).
    func read(service: String, account: String) -> String?
    /// Create or replace the item.
    func write(service: String, account: String, value: String) throws
    /// Whether the item exists, asked of its attributes only (no secret is
    /// read, so an item another app owns asks nothing).
    func exists(service: String, account: String) -> Bool
    /// Delete the item; true when it's gone (or never was).
    @discardableResult func delete(service: String, account: String) -> Bool
}

public final class SecurityCLIStore: SecretStore {
    public init() {}

    /// `security -i` reads one command per line and refuses longer ones
    /// (Claude Code's own limit for the same command).
    public static let stdinLimit = 4032

    public func read(service: String, account: String) -> String? {
        guard let result = Shell.run("/usr/bin/security", ["find-generic-password", "-a", account, "-s", service, "-w"], timeout: 10),
              result.status == 0 else { return nil }
        var value = result.out
        if value.hasSuffix("\n") { value.removeLast() }
        // An item whose bytes aren't all printable comes back as bare hex.
        if !value.isEmpty, value.count % 2 == 0, value.allSatisfy(\.isHexDigit), let decoded = Self.unhex(value),
           let text = String(data: decoded, encoding: .utf8), text.hasPrefix("{") {
            return text
        }
        return value.isEmpty ? nil : value
    }

    public func write(service: String, account: String, value: String) throws {
        let command = "add-generic-password -U -a \(Self.quote(account)) -s \(Self.quote(service)) -X \"\(Self.hex(Data(value.utf8)))\"\n"
        guard command.utf8.count <= Self.stdinLimit else {
            throw SecretStoreError("The sign-in is too large to move through the Keychain tool, so nothing was moved.")
        }
        guard let result = Shell.run("/usr/bin/security", ["-i"], input: Data(command.utf8), timeout: 15) else {
            throw SecretStoreError("Couldn't run /usr/bin/security.")
        }
        // `security -i` exits 0 even when a command fails, and says so on stderr.
        if result.status != 0 || !result.err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SecretStoreError("The Keychain refused the sign-in for \(service).")
        }
        guard read(service: service, account: account) == value else {
            throw SecretStoreError("The Keychain didn't keep the sign-in for \(service).")
        }
    }

    public func exists(service: String, account: String) -> Bool {
        Shell.run("/usr/bin/security", ["find-generic-password", "-a", account, "-s", service], timeout: 10)?.status == 0
    }

    @discardableResult
    public func delete(service: String, account: String) -> Bool {
        guard let result = Shell.run("/usr/bin/security", ["delete-generic-password", "-a", account, "-s", service], timeout: 10) else { return false }
        // 44: errSecItemNotFound, already gone.
        return result.status == 0 || result.status == 44
    }

    static func quote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func unhex(_ text: String) -> Data? {
        var data = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

/// An in-memory Keychain for tests.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    public var items: [String: String] = [:]
    /// Services whose writes fail, to test rollback.
    public var refuse: Set<String> = []
    public init() {}

    static func key(_ service: String, _ account: String) -> String { "\(service)\u{0}\(account)" }

    public func read(service: String, account: String) -> String? { items[Self.key(service, account)] }

    public func exists(service: String, account: String) -> Bool { items[Self.key(service, account)] != nil }

    public func write(service: String, account: String, value: String) throws {
        if refuse.contains(service) { throw SecretStoreError("refused \(service)") }
        items[Self.key(service, account)] = value
    }

    @discardableResult
    public func delete(service: String, account: String) -> Bool {
        items.removeValue(forKey: Self.key(service, account))
        return true
    }

    /// The services holding an item, for assertions.
    public var services: [String] { items.keys.map { String($0.split(separator: "\u{0}").first ?? "") }.sorted() }
}
