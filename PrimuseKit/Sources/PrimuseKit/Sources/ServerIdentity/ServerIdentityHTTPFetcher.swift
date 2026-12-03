import Foundation

/// 媒体服务器（Jellyfin / Emby / Plex）的免登录身份读取：一个不带凭据、不带 cookie 的 GET。
///
/// 走哪个会话由调用方给：同一个 https 地址，App 的连接器严格校验证书，电视的流解析对私网
/// 自签证书放行，身份读取要和随后发凭据的那次请求走同一种 TLS 策略。
public struct ServerIdentityHTTPFetcher: ServerIdentityFetching {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let load: DataLoader

    public init(load: @escaping DataLoader) {
        self.load = load
    }

    public init(session: URLSession) {
        self.load = { request in
            try await StreamResolverHTTPTransport.data(
                for: request,
                session: session,
                maximumBytes: ServerIdentityProbe.maximumBodyBytes
            )
        }
    }

    public func fetchIdentity(for target: ServerIdentityTarget) async throws -> ServerIdentityPinPolicy.Observation {
        guard let url = ServerIdentityProbe.requestURL(baseURL: target.baseURL, sourceType: target.sourceType) else {
            return .absent
        }
        let request = Self.request(url: url)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await load(request)
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            // 之前那台回的是几百字节的 JSON；回一个大页面的不是它。
            return .absent
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch ServerIdentityProbe.read(
            statusCode: http.statusCode,
            body: data.prefix(ServerIdentityProbe.maximumBodyBytes),
            sourceType: target.sourceType
        ) {
        case .observation(let observation):
            return observation
        case .unavailable:
            // 服务器还在启动、网关报错：和连不上一样换线路或稍后再试，不算对不上。
            throw URLError(.cannotConnectToHost)
        }
    }

    static func request(url: URL) -> URLRequest {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: ServerIdentityProbe.requestTimeout
        )
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}
