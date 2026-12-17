import Foundation

/// 阿里云盘首次导入、连接器续期和独立播放解析器共用同一组授权字段。
public struct AliyunRefreshRequest: Equatable, Sendable {
    public let clientID: String
    public let clientSecret: String?
    public let refreshToken: String

    public init?(clientID: String, clientSecret: String? = nil, refreshToken: String) {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty, !token.isEmpty else { return nil }
        self.clientID = id
        self.clientSecret = secret.isEmpty ? nil : secret
        self.refreshToken = token
    }

    public func urlRequest() throws -> URLRequest {
        var body = ["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": clientID]
        body["client_secret"] = clientSecret
        var request = URLRequest(url: URL(string: "https://openapi.alipan.com/oauth/access_token")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try SafeJSONSerialization.data(withJSONObject: body)
        return request
    }
}

/// Token issuance shares a client quota across authorization and refresh.
public struct OAuthTokenRequests: Sendable {
    private let registry: RequestQuotaRegistry
    public init(registry: RequestQuotaRegistry = .shared) { self.registry = registry }

    public func data(for request: URLRequest, clientID: String,
                     session: URLSession = .shared) async throws -> (Data, URLResponse) {
        guard let url = request.url,
              let quota = Self.quota(for: url, clientID: clientID) else { throw URLError(.badURL) }
        // Before authorization no stable account is known. A client-wide quota
        // conservatively joins code exchange, refresh and rotating credentials.
        return try await registry.execute(for: quota, replay: .never, operation: {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let code = Self.providerErrorCode(in: data)
            if !(200...299).contains(http.statusCode) || code != nil {
                // Provider bodies can echo an authorization code or token. Keep
                // the recognized machine-readable error plus a redacted explanation.
                var fields: [String: String] = [:]
                fields["error"] = code
                fields["error_description"] = Self.providerMessage(in: data)
                let safeBody = fields.isEmpty ? Data() : (try? SafeJSONSerialization.data(withJSONObject: fields)) ?? Data()
                throw HTTPResponseFailure(statusCode: http.statusCode, body: safeBody,
                    retryAfter: HTTPResponseFailure.retryDelay(from: http),
                    isRateLimited: code == "slow_down" || code == "rate_limited" || code == "rate_limit_exceeded" || code == "too_many_requests")
            }
            return (data, response)
        })
    }

    public static func quota(for url: URL, clientID: String) -> RequestQuota? {
        // 115 refresh only carries a token. GuangYa enforces egress-IP limits across
        // device-code and token endpoints, so all GuangYa clients share one IP bucket.
        let host = url.host?.lowercased()
        let account: RequestQuota.Account = (host == "passportapi.115.com" || GuangYaAPIProtocol.isGuangYaHost(host))
            ? .anonymous : .init(stableID: clientID)
        return RequestQuota(service: .oauthToken, url: url, account: account)
    }

    public static func providerErrorCode(in data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = json["error"] as? String,
              ["invalid_grant", "invalid_client", "unauthorized_client", "access_denied",
               "invalid_request", "invalid_scope", "unsupported_grant_type", "temporarily_unavailable",
               "server_error", "slow_down", "rate_limited", "rate_limit_exceeded", "too_many_requests"].contains(code) else { return nil }
        return code
    }

    /// The provider's own explanation (`error_description` / `message`), redacted like log
    /// lines and truncated. Users register their own OAuth apps; a redirect URI or client
    /// mismatch is only explained here. An unrecognized `error` value stays out of
    /// classification but leads the text, e.g. `redirect_uri_mismatch: Bad Request`.
    public static func providerMessage(in data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let text = ["error_description", "message", "msg", "error_msg"].lazy
            .compactMap { (json[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        var parts: [String] = []
        if providerErrorCode(in: data) == nil, let raw = json["error"] as? String,
           raw.range(of: #"^[A-Za-z0-9_.-]{1,64}$"#, options: .regularExpression) != nil {
            parts.append(raw)
        }
        if let text { parts.append(text) }
        guard !parts.isEmpty else { return nil }
        let redacted = LogRedactionPolicy.redact(String(parts.joined(separator: ": ").prefix(2_000)))
        return String(redacted.prefix(300))
    }
}
