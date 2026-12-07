import Foundation

public let HTTP_BODY_LIMIT = 1_048_576

/// A request that brought back no usable answer. `status` is a refusal's
/// HTTP status (a redirect included), `transport` a connection that failed
/// before any reply (the only cause for retryAdvised), `cutShort` a reply cut
/// short; otherwise the body wasn't the expected JSON (`invalid`).
public struct HttpError: Error, Sendable {
    public var status: Int = 0
    public var transport = false
    public var cutShort = false
    public var body = Data()
    public var headers: [String: String] = [:]
    public var invalid: Bool { status == 0 && !transport }

    public func header(_ name: String) -> String { headers[name.lowercased()] ?? "" }
}

/// Refuses every redirect: a redirect would carry the credential to
/// whatever host it names, so it answers as the 3xx status it is.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum HTTP {
    /// Tests answer requests here instead of the network: return
    /// (status, headers, body), or throw HttpError(transport: true) for an
    /// unreachable service. nil lets the request through.
    public typealias Stub = @Sendable (URLRequest) throws(HttpError) -> (Int, [String: String], Data)?
    nonisolated(unsafe) public static var stub: Stub?

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    public static func request(_ url: String, method: String = "GET", headers: [String: String] = [:],
                               body: Data? = nil, timeout: TimeInterval = 10) -> URLRequest? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue("agentbar/1.0", forHTTPHeaderField: "User-Agent") }
        req.httpBody = body
        return req
    }

    /// The raw reply, or HttpError saying why there's none.
    public static func data(_ request: URLRequest?, timeout: TimeInterval = 10, limit: Int = HTTP_BODY_LIMIT) async throws(HttpError) -> (Data, HTTPURLResponse) {
        guard var request else { throw HttpError() }
        request.timeoutInterval = timeout
        let req = request
        if let stub, let (status, headers, body) = try stub(req) {
            let lower = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
            if !(200..<300).contains(status) { throw HttpError(status: status, body: body, headers: lower) }
            if body.count > limit { throw HttpError() }
            return (body, HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        }
        let result: (Data, URLResponse)
        do {
            result = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                group.addTask { try await session.data(for: req) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(3 * timeout * 1e9))
                    throw URLError(.timedOut)
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
        } catch let error as URLError {
            switch error.code {
            case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData:
                throw HttpError(cutShort: true)
            case .unsupportedURL, .badURL:
                throw HttpError()
            default:
                throw HttpError(transport: true)
            }
        } catch {
            throw HttpError(transport: true)
        }
        guard let response = result.1 as? HTTPURLResponse else { throw HttpError() }
        var headers: [String: String] = [:]
        for (k, v) in response.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        let body = result.0
        if !(200..<300).contains(response.statusCode) {
            throw HttpError(status: response.statusCode, body: body.prefix(limit), headers: headers)
        }
        if body.count > limit { throw HttpError() }
        if response.expectedContentLength > 0 && Int64(body.count) < response.expectedContentLength
            && headers["content-encoding"] == nil {
            throw HttpError(cutShort: true)
        }
        return (body, response)
    }

    /// The JSON a request answers with, or HttpError saying why there's none.
    public static func json(_ request: URLRequest?, timeout: TimeInterval = 10, limit: Int = HTTP_BODY_LIMIT) async throws(HttpError) -> Any {
        let (body, _) = try await data(request, timeout: timeout, limit: limit)
        guard let parsed = parseJSON(body) else { throw HttpError(body: body) }
        return parsed
    }

    /// Whether a credential may go to `url`, an endpoint the environment can
    /// move: https, or plain http to loopback only, and no userinfo.
    public static func trustedEndpoint(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url) else { return false }
        if parts.user != nil || parts.password != nil { return false }
        let host = (parts.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let loopback = ["localhost", "127.0.0.1", "::1"].contains(host)
        return parts.scheme == "https" || (parts.scheme == "http" && loopback)
    }
}

/// Run async work from synchronous code (CLI entry, tests).
public func blocking<T: Sendable>(_ work: @escaping @Sendable () async -> T) -> T {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached { box.value = await work(); sem.signal() }
    sem.wait()
    return box.value!
}

final class ResultBox<T>: @unchecked Sendable { var value: T? }
