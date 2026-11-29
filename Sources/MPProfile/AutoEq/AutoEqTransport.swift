import Foundation

/// A plain HTTP GET request issued by `AutoEqCatalog`.
public struct AutoEqHTTPRequest: Sendable, Equatable {
    public var url: URL
    /// Extra request headers (e.g. `Accept`, `If-None-Match`). The transport adds its own User-Agent.
    public var headers: [String: String]

    public init(url: URL, headers: [String: String] = [:]) { self.url = url; self.headers = headers }
}

/// The response to an `AutoEqHTTPRequest`. Non-2xx statuses are returned, not thrown.
public struct AutoEqHTTPResponse: Sendable, Equatable {
    public var statusCode: Int
    /// Response headers with **lower-cased** names.
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        self.body = body
    }

    /// Header value by case-insensitive name.
    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// The network seam of the AutoEq catalog. Implementations perform one GET and return whatever
/// status the server sent; they throw only when no HTTP response was obtained (offline, DNS,
/// timeout, TLS…). Tests inject a fake; production uses `URLSessionAutoEqTransport`.
public protocol AutoEqTransport: Sendable {
    func send(_ request: AutoEqHTTPRequest) async throws -> AutoEqHTTPResponse
}

/// `URLSession`-backed transport: ephemeral session (no shared cookies or URL cache, since the
/// catalog keeps its own disk cache), request/resource timeouts, and a generic User-Agent that
/// carries no personal or product-identifying details.
public final class URLSessionAutoEqTransport: AutoEqTransport, @unchecked Sendable {
    /// User-Agent sent with every request.
    public static let defaultUserAgent = "autoeq-results-client/1.0"

    private let session: URLSession
    private let userAgent: String

    /// - Parameters:
    ///   - requestTimeout: seconds without data before a request fails.
    ///   - resourceTimeout: total seconds allowed for one download.
    public init(requestTimeout: TimeInterval = 15, resourceTimeout: TimeInterval = 60,
                userAgent: String = URLSessionAutoEqTransport.defaultUserAgent) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        self.userAgent = userAgent
    }

    deinit { session.finishTasksAndInvalidate() }

    public func send(_ request: AutoEqHTTPRequest) async throws -> AutoEqHTTPResponse {
        var r = URLRequest(url: request.url)
        r.httpMethod = "GET"
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: r)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let k = k as? String { headers[k.lowercased()] = "\(v)" }
        }
        return AutoEqHTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }
}

/// Errors from the AutoEq catalog.
public enum AutoEqError: Error, Equatable, LocalizedError {
    /// No HTTP response (offline, DNS, timeout…). `reason` is the transport's description.
    case network(reason: String)
    /// GitHub refused because the unauthenticated rate limit is exhausted. `resetAt` when known.
    case rateLimited(resetAt: Date?)
    /// HTTP 404 for `url` (wrong commit, renamed model, or a file the result does not have).
    case notFound(url: URL)
    /// Any other non-success HTTP status.
    case httpStatus(code: Int, url: URL)
    /// The results index could not be parsed into any entries.
    case malformedIndex(reason: String)
    /// A downloaded result file could not be parsed (`file` is its name).
    case malformedResult(file: String, reason: String)
    /// A commit identifier that is not 7–40 hexadecimal characters.
    case invalidCommit(String)
    /// The network failed and no cached index exists to fall back to.
    case noCachedIndex(underlying: String)

    public var errorDescription: String? {
        switch self {
        case .network(let r): return "AutoEq: network unavailable (\(r))"
        case .rateLimited(let d):
            return "AutoEq: GitHub rate limit reached" + (d.map { ", resets \($0)" } ?? "")
        case .notFound(let u): return "AutoEq: not found: \(u.absoluteString)"
        case .httpStatus(let c, let u): return "AutoEq: HTTP \(c) for \(u.absoluteString)"
        case .malformedIndex(let r): return "AutoEq: malformed results index: \(r)"
        case .malformedResult(let f, let r): return "AutoEq: malformed \(f): \(r)"
        case .invalidCommit(let s): return "AutoEq: invalid commit SHA \"\(s)\""
        case .noCachedIndex(let u): return "AutoEq: offline and no cached index (\(u))"
        }
    }

    /// True for errors where retrying later or falling back to the cache makes sense.
    public var isConnectivityProblem: Bool {
        switch self {
        case .network, .rateLimited: return true
        case .httpStatus(let c, _): return c >= 500 || c == 408
        default: return false
        }
    }
}
