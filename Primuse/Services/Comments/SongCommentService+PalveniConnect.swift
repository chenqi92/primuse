import Foundation
import PrimuseKit

// 评论服务选了 Palveni Connect 节点上的服务时,请求经本机隧道端口发过去;没登录、绑定属于别的控制端、
// 节点不在线或隧道开不了时,照评论地址直接发。端口只在本进程内有效,不写回服务配置。

extension SongCommentService {
    /// 发一次评论请求:能走隧道就走隧道。隧道的本机监听在挂起后失效时作废旧端口、换新端口重试一次。
    static func data(
        for request: URLRequest,
        server: CommentAPIServer,
        session: URLSession
    ) async throws -> (Data, URLResponse) {
        let delegate = server.hasCredentials ? CommentRedirectDelegate(server: server) : nil
        guard let originalURL = request.url, let binding = server.usablePalveniConnectBinding else {
            return try await session.data(for: request, delegate: delegate)
        }
        for attempt in 0..<2 {
            guard let port = await tunnelPort(for: binding),
                  let tunneledURL = CommentAPIServerPolicy.tunneledRequestURL(originalURL, binding: binding, port: port)
            else {
                return try await session.data(for: request, delegate: delegate)
            }
            var routed = request
            routed.url = tunneledURL
            let tlsSession = tunnelTLSSession(originalURL: originalURL, tunneledURL: tunneledURL, binding: binding)
            defer { tlsSession?.finishTasksAndInvalidate() }
            do {
                return try await (tlsSession ?? session).data(for: routed, delegate: delegate)
            } catch {
                guard attempt == 0, PalveniConnectLoopbackFailurePolicy.isDeadLoopbackListener(error) else { throw error }
                plog("💬 [CommentsAPI] Palveni Connect loopback listener was gone; reopening")
                await PalveniConnectEndpointPool.shared.invalidateLoopbackPort(port, for: binding)
            }
        }
        return try await session.data(for: request, delegate: delegate)
    }

    /// 此刻登录着绑定所在的控制端、节点没说不在线时开隧道(或复用已开的),拿本机回环端口。
    private static func tunnelPort(for binding: PalveniConnectBinding) async -> UInt16? {
        guard await MainActor.run(body: { PalveniConnectService.shared.mayReach(binding) }) else { return nil }
        do {
            return try await PalveniConnectEndpointPool.shared.loopbackPort(for: binding)
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                plog("💬 [CommentsAPI] Palveni Connect unavailable, using the server address: \(error.localizedDescription)")
            }
            return nil
        }
    }

    /// 经隧道用 HTTPS 时,证书按原主机名校验,要单独一个会话;用 HTTP 时为 nil,用服务自己的会话。
    private static func tunnelTLSSession(
        originalURL: URL,
        tunneledURL: URL,
        binding: PalveniConnectBinding
    ) -> URLSession? {
        guard let hostname = CommentAPIServerPolicy.tunnelTLSValidationHostname(originalURL: originalURL, binding: binding)
        else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        return URLSession(
            configuration: configuration,
            delegate: SmartSSLDelegate(
                alternateServerTrustHostname: hostname,
                alternateServerTrustEndpoint: NetworkEndpointIdentity(url: tunneledURL)
            ),
            delegateQueue: nil
        )
    }
}

/// 以实际发出请求的端点为准（可能是隧道端口），跨站跳转不携带评论凭据。
final class CommentRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let fields: [String]

    init(server: CommentAPIServer) {
        fields = ["Authorization"] + server.customHeaders.map(\.name)
    }

    func redirected(_ request: URLRequest, from previous: URLRequest?) -> URLRequest {
        var next = request
        let allowed = previous?.url.map { HTTPRedirectSecurityPolicy.allows(from: $0, to: request.url) } ?? false
        for field in fields {
            next.setValue(allowed ? previous?.value(forHTTPHeaderField: field) : nil, forHTTPHeaderField: field)
        }
        return next
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(redirected(request, from: task.currentRequest))
    }
}
