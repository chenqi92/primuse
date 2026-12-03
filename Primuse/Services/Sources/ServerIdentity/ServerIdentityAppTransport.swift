import Foundation
import PrimuseKit

/// App 连接器读服务器身份用的会话：不带 cookie、不存凭据、不跟随跳转，也不回应任何
/// HTTP 认证质询。证书只认系统信任的和用户在 `SSLTrustStore` 里固定过的，不弹任何确认。
enum ServerIdentityAppTransport {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = ServerIdentityProbe.requestTimeout
        configuration.timeoutIntervalForResource = ServerIdentityProbe.requestTimeout * 2
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0"]
        return URLSession(
            configuration: configuration,
            delegate: ServerIdentitySessionDelegate(),
            delegateQueue: nil
        )
    }()

    /// 登录成功后在后台读身份用的：走这个专用会话。
    static let fetcher = ServerIdentityHTTPFetcher { request in
        try await boundedData(for: request, session: session)
    }

    /// 登录前核对用的：连接器注入了请求加载器（单测）就走它，和随后的登录看到同一个服务端。
    static func checkFetcher(loader: (@Sendable (URLRequest) async throws -> (Data, URLResponse))?) -> ServerIdentityHTTPFetcher {
        guard let loader else { return fetcher }
        return ServerIdentityHTTPFetcher(load: loader)
    }

    /// 读到 `ServerIdentityProbe.maximumBodyBytes` 为止；对面回一个大页面时不会整个收下来。
    static func boundedData(for request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < ServerIdentityProbe.maximumBodyBytes else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }
        return (data, response)
    }
}

/// 只做证书判断与拒绝跳转。不认识的证书直接放弃，不为一次身份读取打扰用户。
final class ServerIdentitySessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.disposition(for: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.disposition(for: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    static func disposition(
        for challenge: URLAuthenticationChallenge
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        // 用户名密码之类的质询一律不答：这次请求本来就不该带任何凭据。
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let host = challenge.protectionSpace.host
        let trustTarget = NetworkEndpointIdentity(
            scheme: challenge.protectionSpace.protocol ?? "https",
            host: host,
            port: challenge.protectionSpace.port > 0 ? challenge.protectionSpace.port : nil
        )?.key ?? host
        var trustError: CFError?
        let action = ServerCertificateTrustPolicy.action(
            systemTrustSucceeded: SecTrustEvaluateWithError(trust, &trustError),
            endpointWasTrusted: SSLTrustStore.isTrustedSync(domain: trustTarget),
            currentFingerprint: SSLTrustStore.certificateInfo(domain: trustTarget, trust: trust)?.fingerprintSHA256,
            pinnedFingerprint: SSLTrustStore.pinnedFingerprintSync(domain: trustTarget)
        )
        switch action {
        case .useSystemTrust:
            return (.performDefaultHandling, nil)
        case .usePinnedCertificate:
            return (.useCredential, URLCredential(trust: trust))
        default:
            return (.cancelAuthenticationChallenge, nil)
        }
    }
}
