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
            return HTTPRedirectRequestPolicy.redirectedRequest(
                from: original,
                response: response
            )
        }

        let destinationURL = upgradedPublicMediaURL(rawDestinationURL)
        guard let destinationEndpoint = NetworkEndpointIdentity(url: destinationURL),
              sourceEndpoint.scheme != "https" || destinationEndpoint.scheme == "https" else {
            return nil
        }
        var redirected = original
        redirected.url = destinationURL
        redirected.setValue(nil, forHTTPHeaderField: "Host")
        redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        redirected.setValue(nil, forHTTPHeaderField: "Referer")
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
