import Foundation

/// Canonical identity for transport-security decisions.
///
/// The scheme and effective port are part of the identity so trusting an
/// HTTPS certificate on one service port does not silently trust a different
/// service, and allowing cleartext HTTP never authorizes HTTPS downgrade (or
/// the reverse). Paths and query items deliberately do not affect trust.
public struct NetworkEndpointIdentity: Hashable, Sendable {
    public let scheme: String
    public let host: String
    public let port: Int

    public init?(url: URL) {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        self.init(scheme: scheme, host: host, port: url.port)
    }

    public init?(scheme rawScheme: String, host rawHost: String, port rawPort: Int? = nil) {
        let scheme = rawScheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard scheme == "http" || scheme == "https",
              let host = InsecureHTTPHostPolicy.normalizedHost(rawHost) else { return nil }

        let port = rawPort ?? Self.defaultPort(for: scheme)
        guard (1...65_535).contains(port) else { return nil }

        self.scheme = scheme
        self.host = host
        self.port = port
    }

    public init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("://"),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme,
              let host = components.host else { return nil }
        self.init(scheme: scheme, host: host, port: components.port)
    }

    public var key: String {
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(formattedHost):\(port)"
    }

    public static func defaultPort(for scheme: String) -> Int {
        scheme.lowercased() == "https" ? 443 : 80
    }
}

/// Redirects may change only the path/query on the configured endpoint. The
/// sole cross-endpoint exception is the conventional same-host HTTP-to-HTTPS
/// upgrade (80 to 443); HTTPS downgrades and custom-port hops are rejected.
public enum HTTPRedirectSecurityPolicy {
    public static func allows(from source: URL, to destination: URL?) -> Bool {
        guard let destination,
              let sourceEndpoint = NetworkEndpointIdentity(url: source),
              let destinationEndpoint = NetworkEndpointIdentity(url: destination),
              sourceEndpoint.host == destinationEndpoint.host else {
            return false
        }
        if sourceEndpoint.scheme == destinationEndpoint.scheme {
            return sourceEndpoint.port == destinationEndpoint.port
        }
        return sourceEndpoint.scheme == "http"
            && destinationEndpoint.scheme == "https"
            && sourceEndpoint.port == 80
            && destinationEndpoint.port == 443
    }
}

/// Rebuilds a request only after the server actually returned a redirect.
///
/// This deliberately does not guess an HTTPS endpoint or proactively upgrade
/// HTTP. It only follows redirects accepted by `HTTPRedirectSecurityPolicy`,
/// preserving direct HTTP services while allowing the conventional same-host
/// 80 -> 443 upgrade when the server explicitly requests it.
public enum HTTPRedirectRequestPolicy {
    public static let maximumRedirects = 5

    public static func redirectedRequest(
        from original: URLRequest,
        response: HTTPURLResponse
    ) -> URLRequest? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let sourceURL = response.url ?? original.url,
              let location = response.value(forHTTPHeaderField: "Location"),
              let destinationURL = URL(string: location, relativeTo: sourceURL)?.absoluteURL,
              HTTPRedirectSecurityPolicy.allows(from: sourceURL, to: destinationURL) else {
            return nil
        }

        var redirected = original
        redirected.url = destinationURL
        redirected.setValue(nil, forHTTPHeaderField: "Host")

        let method = (original.httpMethod ?? "GET").uppercased()
        let changesToGET = (response.statusCode == 303 && method != "HEAD")
            || ((response.statusCode == 301 || response.statusCode == 302) && method == "POST")
        if changesToGET {
            redirected.httpMethod = "GET"
            redirected.httpBody = nil
            redirected.setValue(nil, forHTTPHeaderField: "Content-Length")
            redirected.setValue(nil, forHTTPHeaderField: "Content-Type")
            redirected.setValue(nil, forHTTPHeaderField: "Transfer-Encoding")
        }
        // 自定义请求头跟着源站走:同源跳转保留,换了源站的这一跳摘掉。
        return SourceCustomHeaderStore.shared.normalizing(redirected, redirectedFrom: sourceURL)
    }
}

/// Follows redirects for read-only media requests without forwarding source
/// credentials to an object-storage or CDN endpoint.
public enum HTTPMediaRedirectRequestPolicy {
    public static let maximumRedirects = HTTPRedirectRequestPolicy.maximumRedirects
    /// 换了主机的那一跳不带的头。最后两个是 FN Connect 网关的访问码:经网关打开的源,播放头里就有它。
    static let credentialHeaders = [
        "Authorization", "Proxy-Authorization", "Cookie", "Referer", "x-access-code", "x-access-source",
    ]

    public static func redirectedRequest(
        from original: URLRequest,
        response: HTTPURLResponse
    ) -> URLRequest? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let sourceURL = response.url ?? original.url,
              let location = response.value(forHTTPHeaderField: "Location"),
              let rawDestinationURL = URL(string: location, relativeTo: sourceURL)?.absoluteURL,
              let sourceEndpoint = NetworkEndpointIdentity(url: sourceURL),
              rawDestinationURL.user == nil,
              rawDestinationURL.password == nil else {
            return nil
        }

        let method = (original.httpMethod ?? "GET").uppercased()
        guard method == "GET" || method == "HEAD" else { return nil }

        if HTTPRedirectSecurityPolicy.allows(from: sourceURL, to: rawDestinationURL) {
            guard var redirected = HTTPRedirectRequestPolicy.redirectedRequest(
                from: original,
                response: response
            ) else {
                return nil
            }
            if containsPresignedQueryCredentials(in: rawDestinationURL) {
                redirected.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            return redirected
        }

        let destinationURL = upgradedPublicMediaURL(rawDestinationURL)
        guard let destinationEndpoint = NetworkEndpointIdentity(url: destinationURL),
              sourceEndpoint.scheme != "https" || destinationEndpoint.scheme == "https" else {
            return nil
        }
        var redirected = original
        redirected.url = destinationURL
        redirected.setValue(nil, forHTTPHeaderField: "Host")
        for name in credentialHeaders { redirected.setValue(nil, forHTTPHeaderField: name) }
        redirected.timeoutInterval = min(
            original.timeoutInterval,
            HTTPMediaRedirectRetryPolicy.requestTimeout
        )
        // 跨主机的这一跳只摘掉上面那几个凭据头,用户自定义的头要另外按源站摘。
        return SourceCustomHeaderStore.shared.normalizing(redirected, redirectedFrom: sourceURL)
    }

    private static func upgradedPublicMediaURL(_ url: URL) -> URL {
        // An overlay address (a tailnet peer, say) never has a publicly trusted
        // certificate, so upgrading its cleartext redirect to HTTPS guaranteed a
        // failure instead of adding protection. The tunnel already encrypts it.
        guard url.scheme?.lowercased() == "http",
              let host = url.host,
              !PrivateOverlayHostPolicy.isPrivateOrOverlayHost(host),
              url.port == nil || url.port == 80,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url ?? url
    }

    private static let presignedQueryParameterNames: Set<String> = [
        "x-amz-signature",
        "x-amz-credential",
        "awsaccesskeyid",
        "ossaccesskeyid",
        "googleaccessid",
        "x-goog-signature",
        "x-goog-credential",
        "q-signature",
        "q-sign-algorithm",
        "signature",
        "sig",
    ]

    public static func containsPresignedQueryCredentials(in url: URL) -> Bool {
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            return items.contains { presignedQueryParameterNames.contains($0.name.lowercased()) }
        }
        guard let rawQuery = url.query, !rawQuery.isEmpty else { return false }
        for pair in rawQuery.split(separator: "&") {
            let key = pair.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
            if presignedQueryParameterNames.contains(key.lowercased()) {
                return true
            }
        }
        return false
    }
}

/// Sanitizes HTTP 301/302/303/307/308 redirect requests for URLSession delegates:
/// - Rejects `https -> http` scheme downgrades, non-HTTP(S) schemes, and embedded credentials.
/// - Strips `Authorization`, `Proxy-Authorization`, `Cookie`, and `Referer` on cross-origin hops
///   (and normalizes source-scoped custom headers via `SourceCustomHeaderStore`).
/// - Bounds redirect hop count to `maximumRedirects`.
public enum HTTPAuthenticatedRedirectPolicy {
    public static let maximumRedirects = HTTPRedirectRequestPolicy.maximumRedirects
    private static let redirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]
    private static let crossOriginSensitiveHeaders: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "referer",
    ]

    public static func sanitizedRedirectRequest(
        from previousRequest: URLRequest?,
        response: HTTPURLResponse,
        newRequest request: URLRequest
    ) -> URLRequest? {
        guard redirectStatusCodes.contains(response.statusCode),
              let sourceURL = response.url ?? previousRequest?.url,
              let destinationURL = request.url,
              let sourceEndpoint = NetworkEndpointIdentity(url: sourceURL),
              let destinationEndpoint = NetworkEndpointIdentity(url: destinationURL),
              destinationURL.user == nil,
              destinationURL.password == nil else {
            return nil
        }

        if sourceEndpoint.scheme == "https" && destinationEndpoint.scheme != "https" {
            return nil
        }

        var sanitized = request
        if !HTTPRedirectSecurityPolicy.allows(from: sourceURL, to: destinationURL) {
            if let existing = sanitized.allHTTPHeaderFields {
                for key in existing.keys where crossOriginSensitiveHeaders.contains(key.lowercased()) {
                    sanitized.setValue(nil, forHTTPHeaderField: key)
                }
            }
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Referer")
        }
        return SourceCustomHeaderStore.shared.normalizing(sanitized, redirectedFrom: sourceURL)
    }

    public static func handleRedirect(
        task: URLSessionTask,
        response: HTTPURLResponse,
        newRequest request: URLRequest
    ) -> URLRequest? {
        let redirectCount = Int(task.taskDescription ?? "0") ?? 0
        guard redirectCount < maximumRedirects else { return nil }
        let previous = task.currentRequest ?? task.originalRequest
        guard let sanitized = sanitizedRedirectRequest(
            from: previous,
            response: response,
            newRequest: request
        ) else {
            return nil
        }
        task.taskDescription = String(redirectCount + 1)
        return sanitized
    }
}

/// Bounds a stalled object-storage/CDN hop and permits one fresh redirect.
/// Reacquiring the redirect is important for short-lived signed URLs and for
/// providers that may return a different CDN node on the next request.
public enum HTTPMediaRedirectRetryPolicy {
    public static let requestTimeout: TimeInterval = 6
    public static let maximumAttempts = 2

    public static func isRetryable(statusCode: Int) -> Bool {
        [401, 403, 404, 408, 425, 429, 500, 502, 503, 504].contains(statusCode)
    }

    /// 转到别的主机之后被拒、换一条新直链可能就好的回应。限流和写明 `Retry-After` 的
    /// 要照对方说的等,不算在内。
    public static func wantsFreshRedirect(after response: URLResponse, to request: URLRequest) -> Bool {
        guard let http = response as? HTTPURLResponse, isOutside(http.url, of: request) else { return false }
        return http.statusCode != 429
            && http.value(forHTTPHeaderField: "Retry-After") == nil
            && isRetryable(statusCode: http.statusCode)
    }

    /// `url` 已经不在 `request` 要去的那台服务器上。
    static func isOutside(_ url: URL?, of request: URLRequest) -> Bool {
        guard let url, let requestedURL = request.url else { return false }
        return !HTTPRedirectSecurityPolicy.allows(from: requestedURL, to: url)
    }

    public static func isRetryable(error: Error) -> Bool {
        if error is CancellationError { return false }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch URLError.Code(rawValue: nsError.code) {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .resourceUnavailable:
            return true
        default:
            return false
        }
    }
}

/// 核心包自己建会话取音频时逐跳跟跳转,规则和手机、Mac 的 `TrustedHTTPTransport` 一样:每一跳都按
/// `HTTPMediaRedirectRequestPolicy` 重建请求(换了主机就去掉登录头,不从 https 退回明文);转过去的那台
/// 主机拒绝、超时或断线时,从原来的地址重新要一次直链,只有这一次。会话不能自己跟着跳,代理要用
/// `HTTPMediaRedirectStoppingDelegate`。
enum HTTPMediaRedirectFollower {
    static func response<Payload: Sendable>(
        for request: URLRequest,
        discard: @Sendable (Payload) -> Void = { _ in },
        load: @Sendable (URLRequest) async throws -> (Payload, URLResponse)
    ) async throws -> (Payload, URLResponse) {
        let skipsPrompt = request.url.map { !StreamResolverHTTPTransport.requiresPlainHTTPTransport($0) } ?? false
        attempts: for attempt in 1...HTTPMediaRedirectRetryPolicy.maximumAttempts {
            let canAskAgain = attempt < HTTPMediaRedirectRetryPolicy.maximumAttempts
            var current = request
            for _ in 0...HTTPMediaRedirectRequestPolicy.maximumRedirects {
                try Task.checkCancellation()
                let result: (Payload, URLResponse)
                do {
                    result = try await StreamResolverHTTPTransport.$skipsCleartextPrompt.withValue(skipsPrompt) { [current] in
                        try await load(current)
                    }
                } catch where canAskAgain
                    && HTTPMediaRedirectRetryPolicy.isOutside(current.url, of: request)
                    && HTTPMediaRedirectRetryPolicy.isRetryable(error: error) {
                    continue attempts
                }
                guard let http = result.1 as? HTTPURLResponse else { return result }
                if let next = HTTPMediaRedirectRequestPolicy.redirectedRequest(from: current, response: http) {
                    discard(result.0)
                    current = next
                    continue
                }
                guard canAskAgain,
                      HTTPMediaRedirectRetryPolicy.wantsFreshRedirect(after: http, to: request) else { return result }
                discard(result.0)
                continue attempts
            }
            throw URLError(.httpTooManyRedirects)
        }
        throw URLError(.httpTooManyRedirects)
    }
}

extension StreamResolverHTTPTransport {
    /// 跟着跳转去公网明文地址时不另外弹明文许可。只给从局域网服务器转出来的那几跳用:它们已经不带登录信息,
    /// 电视播放器自己跟过去也不问。
    @TaskLocal static var skipsCleartextPrompt = false
}

/// 会话不自己跟跳转,每一跳都交给 `HTTPMediaRedirectFollower`。
final class HTTPMediaRedirectStoppingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

#if os(tvOS)
    // 证书和电视端其他取流会话走同一套信任规则。
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrustPolicy.disposition(for: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrustPolicy.disposition(for: challenge)
    }
#endif
}
