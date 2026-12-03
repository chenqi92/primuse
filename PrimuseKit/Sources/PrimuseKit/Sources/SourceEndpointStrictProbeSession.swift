import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif

/// 添加源时带着自定义请求头的地址探测。
///
/// 普通探测会话接受任何服务器证书,因为它不发任何秘密。自定义头是秘密,所以这个会话
/// 只在**通过正常证书校验**的 HTTPS 连接上发它:系统信任,或用户已经在 App 的信任
/// 库里信任过的那张证书(`pinnedTrust` 由 App 提供)。明文 HTTP 的候选、证书不过的
/// 候选一律不发请求、也不发头,探测结果就是"没确定",表单沿用用户写下的协议和端口。
public final class SourceEndpointStrictProbeSession: @unchecked Sendable {
    /// 参数是 `NetworkEndpointIdentity.key` 与本次握手的信任对象。
    public typealias PinnedTrust = @Sendable (String, SecTrust) -> Bool

    private let session: URLSession
    private let headers: [SourceCustomHeader]

    public init(headers: [SourceCustomHeader], pinnedTrust: PinnedTrust? = nil) {
        self.headers = headers
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        // 头逐请求添加,不放进会话配置:会话级的头会跟着每一次跳转重发。
        configuration.httpAdditionalHeaders = [:]
        configuration.waitsForConnectivity = false
        session = URLSession(
            configuration: configuration,
            delegate: SourceEndpointStrictProbeDelegate(pinnedTrust: pinnedTrust),
            delegateQueue: nil
        )
    }

    deinit { session.finishTasksAndInvalidate() }

    /// 只有 HTTPS 候选才有请求;其余返回 nil,调用方不得发出任何请求。
    public static func request(
        for probe: SourceEndpointResolver.Probe,
        headers: [SourceCustomHeader]
    ) -> URLRequest? {
        guard probe.url.scheme?.lowercased() == "https" else { return nil }
        var request = URLRequest(url: probe.url)
        request.httpMethod = probe.method
        request.timeoutInterval = probe.timeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        for header in headers {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        return request
    }

    public func loader() -> SourceEndpointResolver.Loader {
        { [self] probe in try await run(probe) }
    }

    private func run(_ probe: SourceEndpointResolver.Probe) async throws -> SourceServiceFingerprint.ProbeResponse {
        guard let request = Self.request(for: probe, headers: headers) else {
            throw SourceServiceProbeFailure(.connectionFailed)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw SourceServiceProbeFailure(.connectionFailed)
            }
            return SourceServiceFingerprint.ProbeResponse(
                statusCode: http.statusCode,
                headerFields: SourceEndpointProbeSession.headerFields(of: http),
                bodyPrefix: SourceEndpointProbeSession.bodyPrefix(of: data, limit: probe.maximumBodyBytes)
            )
        } catch let probeFailure as SourceServiceProbeFailure {
            throw probeFailure
        } catch {
            throw SourceEndpointProbeSession.probeFailure(for: error)
        }
    }
}

private final class SourceEndpointStrictProbeDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let pinnedTrust: SourceEndpointStrictProbeSession.PinnedTrust?

    init(pinnedTrust: SourceEndpointStrictProbeSession.PinnedTrust?) {
        self.pinnedTrust = pinnedTrust
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        disposition(for: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        disposition(for: challenge)
    }

    private func disposition(
        for challenge: URLAuthenticationChallenge
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        #if canImport(Security)
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            // HTTP Basic 之类的挑战不应答:秘密只给通过校验的服务器,而且不是这种。
            return (.cancelAuthenticationChallenge, nil)
        }
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) {
            return (.performDefaultHandling, nil)
        }
        let space = challenge.protectionSpace
        if let identity = NetworkEndpointIdentity(
            scheme: space.protocol ?? "https",
            host: space.host,
            port: space.port > 0 ? space.port : nil
        ), pinnedTrust?(identity.key, trust) == true {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.cancelAuthenticationChallenge, nil)
        #else
        return (.performDefaultHandling, nil)
        #endif
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // 只跟随同源跳转;换协议、主机或端口都停下,头不会离开用户填的那个源站。
        guard let original = task.originalRequest?.url,
              let target = request.url,
              SourceEndpointProbeDelegate.isSameOrigin(original, target) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
