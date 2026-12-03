import Foundation

/// 流解析（电视播放、电视上的收藏与连接测试）在一条线路上登录之前先核对服务器身份，
/// 见 `ServerIdentityGate`。对不上时抛 `ServerIdentityMismatchError`，`routedAttempt`
/// 把它当成这条线路走不通、换下一条。
extension StreamResolverRegistry {
    /// 与流解析器同一种 TLS 策略的会话：身份读取和随后带凭据的请求认的是同一套证书。
    private static let serverIdentityFetcher: ServerIdentityHTTPFetcher = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = ServerIdentityProbe.requestTimeout
        configuration.timeoutIntervalForResource = ServerIdentityProbe.requestTimeout * 2
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return ServerIdentityHTTPFetcher(session: StreamResolverSessionFactory.make(configuration: configuration))
    }()

    func withVerifiedServerIdentity<T: Sendable>(
        _ routedSource: MusicSource,
        _ operation: @Sendable (MusicSource) async throws -> T
    ) async throws -> T {
        guard let target = Self.serverIdentityTarget(for: routedSource) else {
            return try await operation(routedSource)
        }
        let fetcher = Self.serverIdentityFetcher
        try await ServerIdentityGate.shared.verifyBeforeCredentials(target, fetcher: fetcher)
        let value = try await operation(routedSource)
        await ServerIdentityGate.shared.noteAuthenticated(target, fetcher: fetcher)
        return value
    }

    /// 已经投影到某条线路上的源（`applyingConnectionCandidate`）对应的核对目标；
    /// 协议没有免登录身份时为 nil。
    static func serverIdentityTarget(for source: MusicSource) -> ServerIdentityTarget? {
        guard ServerIdentityProbe.isCovered(source.type),
              let baseURL = MediaServerStreamResolver.baseURL(
                  host: source.host ?? "",
                  port: source.port,
                  useSsl: source.useSsl,
                  basePath: source.basePath
              ) else { return nil }
        return ServerIdentityTarget(
            sourceID: source.id,
            sourceType: source.type,
            baseURL: baseURL,
            transportAuthenticatesServer: resolverTransportAuthenticatesServer(baseURL)
        )
    }

    /// 流解析的会话在电视上对私网主机的证书一律放行（`TVServerTrustPolicy`），那时的 https
    /// 不算认证了服务器；其余平台按系统证书校验。
    static func resolverTransportAuthenticatesServer(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        #if os(tvOS)
        return !InsecureHTTPHostPolicy.isLocalNetworkHost(url.host(percentEncoded: false) ?? "")
        #else
        return true
        #endif
    }
}
