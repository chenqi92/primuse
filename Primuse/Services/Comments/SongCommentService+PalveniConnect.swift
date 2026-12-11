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
        guard let originalURL = request.url, let binding = server.usablePalveniConnectBinding else {
            return try await session.data(for: request)
        }
        for attempt in 0..<2 {
            guard let port = await tunnelPort(for: binding),
                  let tunneledURL = CommentAPIServerPolicy.tunneledRequestURL(originalURL, binding: binding, port: port)
            else {
                return try await session.data(for: request)
            }
            var routed = request
            routed.url = tunneledURL
            let tlsSession = tunnelTLSSession(originalURL: originalURL, tunneledURL: tunneledURL, binding: binding)
            defer { tlsSession?.finishTasksAndInvalidate() }
            do {
                return try await (tlsSession ?? session).data(for: routed)
            } catch {
                guard attempt == 0, PalveniConnectLoopbackFailurePolicy.isDeadLoopbackListener(error) else { throw error }
                plog("💬 [CommentsAPI] Palveni Connect loopback listener was gone; reopening")
                await PalveniConnectEndpointPool.shared.invalidateLoopbackPort(port, for: binding)
            }
        }
        return try await session.data(for: request)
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
