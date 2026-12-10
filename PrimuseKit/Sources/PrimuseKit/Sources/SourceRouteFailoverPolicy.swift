import Foundation

/// 多线路连接时的故障转移与竞速后排序策略。
///
/// 解决多条公网线路并存时 Palveni Connect 隧道被卡死在公网路由后面的两类问题：
/// 1. 并发 TCP 探测全部直连地址都不可达时，把免探测线路（如 Palveni Connect、厂商中转）提到前面，避免逐条等待完整握手超时。
/// 2. 反向代理、CDN 或 TUN 接通 TCP 后在握手期报超时、TLS 失败、网关 502/503/504/52x 或无效响应时，只要还有备选线路就继续切换，
///    认证错误、用户取消与证书信任决策仍立刻终止。
public enum SourceRouteFailoverPolicy {
    /// 反向代理 / CDN / 隧道源站不可达常见的 HTTP 状态码。
    public static func isGatewayOrOriginFailure(statusCode: Int) -> Bool {
        switch statusCode {
        case 502, 503, 504, 520...526:
            return true
        default:
            return false
        }
    }

    /// 握手阶段出错且存在备选线路时，是否允许切到下一条线路继续尝试。
    public static func isHandshakeFailoverError(
        isCancelled: Bool,
        isTransportFailure: Bool,
        isStalledHandshake: Bool,
        httpStatusCode: Int? = nil,
        isConnectionFailed: Bool = false
    ) -> Bool {
        guard !isCancelled else { return false }
        if isTransportFailure || isStalledHandshake || isConnectionFailed { return true }
        if let httpStatusCode, isGatewayOrOriginFailure(statusCode: httpStatusCode) { return true }
        return false
    }

    /// 尚未确认身份的私网候选（`.localAddress`）在握手或首次解析阶段撞上外部同网段其他设备、
    /// 路由器管理页、Captive Portal 或代理拦截页时，若存在备选远程线路（如 Palveni Connect / 公网），
    /// 允许把该私网线路记入握手退避并继续尝试下一条线路。
    ///
    /// 当源同时绑定了由节点公钥锚定的隧道（`hasAnchoredTunnelRoute == true`）且私网线路尚未证实时，
    /// 外部同网段其他设备返回的 401/403 或认证拒绝也允许切到隧道核验一次真身；仅配普通公网地址的源仍立即终止以避免重复撞库锁号。
    /// 显式代理鉴权（407）、限流（429）、两步验证、证书信任决策与用户取消始终立即终止。
    public static func isUnverifiedLocalServiceMismatch(
        _ error: any Error,
        httpStatusCode: Int? = nil,
        hasAnchoredTunnelRoute: Bool = false
    ) -> Bool {
        if error is CancellationError { return false }
        if let httpFailure = error as? HTTPResponseFailure, httpFailure.isRateLimitFailure { return false }
        let status = httpStatusCode ?? (error as? HTTPResponseFailure)?.statusCode
        if let status {
            if (200...299).contains(status) || [407, 429].contains(status) { return false }
            if [401, 403].contains(status) { return hasAnchoredTunnelRoute }
            return true
        }
        if let resolveError = error as? StreamResolveError {
            switch resolveError {
            case .authFailed:
                return hasAnchoredTunnelRoute
            case .badServerResponse(let code):
                if (200...299).contains(code) || [407, 429].contains(code) { return false }
                if [401, 403].contains(code) { return hasAnchoredTunnelRoute }
                return true
            default:
                return false
            }
        }
        if error is DecodingError { return true }
        return containsLocalMismatchURLError(error, hasAnchoredTunnelRoute: hasAnchoredTunnelRoute, depth: 0)
    }

    private static func containsLocalMismatchURLError(
        _ error: any Error,
        hasAnchoredTunnelRoute: Bool,
        depth: Int
    ) -> Bool {
        guard depth < 8, !(error is CancellationError) else { return false }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: nsError.code) {
            case .userAuthenticationRequired:
                return hasAnchoredTunnelRoute
            case .cancelled,
                 .serverCertificateUntrusted,
                 .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .clientCertificateRejected,
                 .clientCertificateRequired,
                 .secureConnectionFailed,
                 .userCancelledAuthentication:
                return false
            case .cannotParseResponse,
                 .badServerResponse,
                 .cannotDecodeRawData,
                 .cannotDecodeContentData,
                 .zeroByteResource,
                 .resourceUnavailable,
                 .redirectToNonExistentLocation,
                 .httpTooManyRedirects:
                return true
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return containsLocalMismatchURLError(
                underlying,
                hasAnchoredTunnelRoute: hasAnchoredTunnelRoute,
                depth: depth + 1
            )
        }
        return false
    }

    /// 并发 TCP 探测结束后的最终尝试顺序：
    /// - 某条直连线路抢先连通时，优先尝试它；
    /// - 参与探测的直连线路全部不可达时，把免 TCP 探测的线路（Palveni Connect / 厂商中转）排在失败直连之前，
    ///   避免在死掉的多条公网地址上逐条消耗完整握手超时。
    public static func orderAfterDirectProbeRace(
        baseline: [Int],
        skipsProbe: (Int) -> Bool,
        winner: Int?,
        probedIndices: Set<Int>
    ) -> [Int] {
        if let winner, baseline.contains(winner) {
            return [winner] + baseline.filter { $0 != winner }
        }
        guard !probedIndices.isEmpty else { return baseline }
        let unprobedSkippable = baseline.filter { !probedIndices.contains($0) && skipsProbe($0) }
        guard !unprobedSkippable.isEmpty else { return baseline }
        let remaining = baseline.filter { !unprobedSkippable.contains($0) }
        let failedProbed = remaining.filter { probedIndices.contains($0) }
        let other = remaining.filter { !probedIndices.contains($0) }
        return unprobedSkippable + other + failedProbed
    }
}
