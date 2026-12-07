import Foundation

// MiniMax Code's sessions under $MINIMAX_DATA_DIR (or $MAVIS_DATA_DIR, else
// ~/.minimax)/v2/sessions/<…>/messages.jsonl, and the custom providers its
// config.yaml routes elsewhere. Port of collectors.py mcode_* / scan_mcode.

public enum MiniMaxCode {
    /// The routes that are MiniMax's own.
    public static let providers = ["minimax", "minimax_api", "minimax_oauth"]

    public static var dataDir: URL {
        for name in ["MINIMAX_DATA_DIR", "MAVIS_DATA_DIR"] {
            if let value = Env.get(name) { return Paths.expand(value) }
        }
        return Paths.home.appendingPathComponent(".minimax")
    }

    /// The block mappings of a YAML file, scalars as plain strings: enough to
    /// read MiniMax Code's config.yaml without a YAML dependency. Lists, flow
    /// values, anchors and multi-line scalars aren't read.
    public static func yamlBlocks(_ text: String) -> JSONObject {
        // Each level is a dictionary under construction plus the key path
        // it hangs from; nested dictionaries are written back on pop.
        final class Node { var indent: Int; var dict: JSONObject = [:]; var key: String
            init(_ indent: Int, _ key: String) { self.indent = indent; self.key = key } }
        var stack = [Node(-1, "")]
        func pop() {
            let node = stack.removeLast()
            stack[stack.count - 1].dict[node.key] = node.dict
        }
        let quotes = CharacterSet(charactersIn: "'\"")
        for raw in text.components(separatedBy: CharacterSet.newlines) {
            var body = raw
            while let last = body.last, last.isWhitespace { body.removeLast() }
            let stripped = String(body.drop(while: { $0 == " " }))
            if stripped.isEmpty || stripped.hasPrefix("#") || stripped.hasPrefix("-") { continue }
            let indent = body.count - stripped.count
            guard let colon = stripped.firstIndex(of: ":") else { continue }
            let key = String(stripped[..<colon]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: quotes)
            var value = String(stripped[stripped.index(after: colon)...])
            if !value.isEmpty && !value.hasPrefix(" ") { continue }
            while stack.last!.indent >= indent { pop() }
            if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]) }
            value = value.trimmingCharacters(in: .whitespaces)
            if !value.isEmpty {
                stack[stack.count - 1].dict[key] = value.trimmingCharacters(in: quotes)
            } else {
                stack[stack.count - 1].dict[key] = JSONObject()
                stack.append(Node(indent, key))
            }
        }
        while stack.count > 1 { pop() }
        return stack[0].dict
    }

    /// custom_provider name -> the collector that bills its baseURL ("" for
    /// one nothing here can place), from MiniMax Code's config.yaml.
    public static func routes(_ dataDir: URL? = nil) -> [String: String] {
        guard let data = try? Data(contentsOf: (dataDir ?? self.dataDir).appendingPathComponent("config.yaml")) else { return [:] }
        guard let providers = yamlBlocks(String(decoding: data, as: UTF8.self))["custom_provider"] as? JSONObject else { return [:] }
        var routes: [String: String] = [:]
        for (name, entry) in providers {
            if let options = obj(entry)["options"] as? JSONObject {
                routes[name] = Routing.endpointOwner(str(options["baseURL"]))
            } else {
                routes[name] = ""
            }
        }
        return routes
    }

    /// The collector that bills a MiniMax Code reply by `model` on route
    /// `provider`. A reply naming none predates third-party routes and ran on
    /// MiniMax. A custom provider is its baseURL's (a provider's host, or the
    /// user's own hardware, where a cloud-tagged model only passed through a
    /// local Ollama daemon to Ollama's servers); one gone from the config, or
    /// behind a gateway nothing here can place, is nobody's here.
    public static func routeOwner(_ provider: Any?, _ routes: [String: String], model: String? = nil) -> String? {
        if provider == nil || provider is NSNull { return "minimax" }
        guard let name = provider as? String else { return nil }
        if name.isEmpty || providers.contains(name) { return "minimax" }
        guard name.hasPrefix("custom_provider:") else { return nil }
        let route = String(name.dropFirst("custom_provider:".count))
        guard let owner = routes[route], !owner.isEmpty else { return nil }
        return owner == "local" && Routing.cloudModel(model) ? "ollama" : owner
    }

    /// For a collector's cachedScan(match:): which collector each custom
    /// provider bills, which the config can change without a session changing.
    public static func scanMatch() -> JSONObject {
        ["mcodeRoutes": routes().sorted { $0.key < $1.key }.map { [$0.key, $0.value] }]
    }

    static func tokens(_ usage: JSONObject) -> (Int, Int, Int, Int) {
        var input = tokenCount(usage["input"])
        let output = tokenCount(usage["output"])
        let cacheRead = tokenCount(usage["cacheRead"])
        let cacheWrite = tokenCount(usage["cacheWrite"])
        if input == 0 && output == 0 {
            // Only a total: MiniMax's input excludes the cache tokens, which
            // keep their own buckets.
            input = max(0, tokenCount(usage["totalTokens"]) - cacheRead - cacheWrite)
        }
        return (input, output, cacheRead, cacheWrite)
    }

    /// The day of a MiniMax Code line: the message's time, else the line's.
    /// A line with neither, or with neither trusted, is skipped.
    static func day(_ message: JSONObject, _ entry: JSONObject) -> String? {
        for value in [message["timestamp"], entry["timestamp"]] {
            guard let value, !(value is NSNull) else { continue }
            if let day = localDay(value) { return day }
        }
        return nil
    }

    /// Python's `x or y`: the first value that isn't empty, as text.
    static func firstText(_ values: Any?...) -> String {
        for value in values {
            if isJSONBool(value) { if (value as? Bool) == true { return "True" }; continue }
            if let n = jsonNumber(value), n == 0 { continue }
            let text = str(value)
            if !text.isEmpty { return text }
        }
        return ""
    }

    /// MiniMax Code's replies and typed prompts that `owner` bills, as rows
    /// (replies with no prompts of their own, prompts with no tokens), and
    /// whether every session was read. A prompt goes with the route and
    /// model of the reply that answers it, so a collector keeping some
    /// models alone keeps their prompts too; one left unanswered with the
    /// session's last route and no model.
    public static func scan(owner: String) -> (rows: [UsageRow], complete: Bool) {
        let root = dataDir.appendingPathComponent("v2/sessions")
        guard Paths.isDir(root) else { return ([], true) }
        let routes = self.routes()
        // A directory the walk can't list has sessions the scan missed.
        let unlisted = Flag()
        var found: [URL] = []
        if let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [],
                                                       errorHandler: { _, _ in unlisted.set = true; return true }) {
            for case let url as URL in walker where url.lastPathComponent == "messages.jsonl" { found.append(url) }
        }
        var complete = !unlisted.set
        var rows: [UsageRow] = []
        for path in found.sorted(by: { $0.path < $1.path }) {
            // One directory per session; its messages carry no session id of their own.
            let session = "mcode:" + path.deletingLastPathComponent().path
            var pending: [String] = []
            var route: String? = "minimax"
            guard let data = try? Data(contentsOf: path) else { complete = false; continue }
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
                guard let entry = parseJSON(Data(line.utf8)) as? JSONObject,
                      let message = entry["message"] as? JSONObject else { continue }
                guard let day = day(message, entry) else { continue }
                // MiniMax Code books a typed prompt and the assistant's usage
                // on lines of their own.
                let role = message["role"] as? String
                if role == "user" { pending.append(day); continue }
                if role != "assistant" { continue }
                var model = firstText(message["model"], entry["model"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if model.isEmpty { model = "minimax" }
                route = routeOwner(message["provider"], routes, model: model)
                if route == owner {
                    rows += pending.map { UsageRow(day: $0, session: session, provider: owner, model: model, input: 0, output: 0, cacheRead: 0, cacheWrite: 0) }
                }
                pending = []
                guard route == owner, let usage = message["usage"] as? JSONObject else { continue }
                let (input, output, cacheRead, cacheWrite) = tokens(usage)
                if input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 { continue }
                rows.append(UsageRow(day: day, session: session, provider: owner, model: model, input: input, output: output,
                                     cacheRead: cacheRead, cacheWrite: cacheWrite, prompts: 0))
            }
            if route == owner {
                rows += pending.map { UsageRow(day: $0, session: session, provider: owner, model: "", input: 0, output: 0, cacheRead: 0, cacheWrite: 0) }
            }
        }
        return (rows, complete)
    }

    final class Flag: @unchecked Sendable { var set = false }
}
