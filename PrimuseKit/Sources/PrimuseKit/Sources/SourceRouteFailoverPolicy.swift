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
