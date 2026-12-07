import Foundation

public enum Shell {
    /// PATH with the places agent CLIs install to on a Mac. An app launched
    /// from Finder gets a bare PATH, so these always join it.
    public static var searchPath: [String] {
        let home = Paths.home.path
        var parts = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        parts += [
            "\(home)/.local/bin", "\(home)/.npm-global/bin", "\(home)/.local/share/mise/shims",
            "\(home)/.bun/bin", "\(home)/.cargo/bin", "\(home)/.volta/bin", "\(home)/.opencode/bin",
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        var seen = Set<String>()
        return parts.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath.joined(separator: ":")
        return env
    }

    public static func which(_ name: String) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for dir in searchPath {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    public struct Result: Sendable {
        public let status: Int32
        public let stdout: Data
        public let stderr: Data
        public let timedOut: Bool
        public var out: String { String(decoding: stdout, as: UTF8.self) }
        public var err: String { String(decoding: stderr, as: UTF8.self) }
    }

    /// Run a program with arguments (never a shell string), bounded by
    /// `timeout`. nil when it can't be found or started.
    @discardableResult
    public static func run(_ program: String, _ args: [String], input: Data? = nil, timeout: TimeInterval = 20,
                           env: [String: String]? = nil, cwd: URL? = nil) -> Result? {
        guard let path = which(program) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.environment = env ?? environment
        if let cwd { process.currentDirectoryURL = cwd }
        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = input == nil ? FileHandle.nullDevice : inPipe
        let outBox = DataBox(), errBox = DataBox()
        let group = DispatchGroup()
        group.enter(); group.enter()
        DispatchQueue.global().async { outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        DispatchQueue.global().async { errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        do { try process.run() } catch { return nil }
        if let input {
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
        }
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while process.isRunning {
            if Date() > deadline { timedOut = true; process.terminate(); break }
            usleep(10_000)
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 2)
        return Result(status: process.terminationStatus, stdout: outBox.data, stderr: errBox.data, timedOut: timedOut)
    }
}

final class DataBox: @unchecked Sendable { var data = Data() }

/// Generic-password items in the login Keychain, read through
/// /usr/bin/security: the agents' own CLIs create their items with it, so
/// it is on each item's access list and reading asks no confirmation.
/// Only ever read; a secret never goes to stdout, stderr, or a record.
public enum Keychain {
    public static func password(service: String, account: String? = nil) -> String? {
        var args = ["find-generic-password", "-s", service]
        if let account { args += ["-a", account] }
        args.append("-w")
        guard let result = Shell.run("/usr/bin/security", args, timeout: 10), result.status == 0 else { return nil }
        let value = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// The account attribute of an item, which some CLIs set to the user.
    public static func account(service: String) -> String? {
        guard let result = Shell.run("/usr/bin/security", ["find-generic-password", "-s", service], timeout: 10), result.status == 0 else { return nil }
        for line in result.out.split(separator: "\n") where line.contains("\"acct\"<blob>=") {
            let parts = line.components(separatedBy: "<blob>=")
            guard parts.count == 2 else { continue }
            return parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        }
        return nil
    }

    public static func exists(service: String) -> Bool {
        Shell.run("/usr/bin/security", ["find-generic-password", "-s", service], timeout: 10)?.status == 0
    }
}
