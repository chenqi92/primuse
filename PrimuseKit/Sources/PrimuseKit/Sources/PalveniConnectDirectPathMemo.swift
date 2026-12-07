import Foundation

/// 记下「在这个网络下打不通到某个节点的直连」。
///
/// 账号没有数据中转额度时,节点只经直连传数据。打洞失败之后,同一个网络里再开隧道多半还是失败,
/// 每次还要先等上十秒。记下之后,同一个网络里一段时间内不再为这个节点开隧道,直接换下一条线路;
/// 网络一变(换 Wi-Fi、Wi-Fi 与蜂窝之间切换)、换了登录、用户在设置里点刷新,就忘掉重新试。
public struct PalveniConnectDirectPathMemo: Equatable, Sendable {
    /// 同一个网络里多久之后再试一次。
    public static let retryInterval: TimeInterval = 10 * 60

    /// 记录所在的网络;换了网络,之前的记录都不算数。
    private var network: String?
    /// 节点 → 可以再试的时间。
    private var retryAt: [String: Date] = [:]

    public init() {}

    /// 这个节点在 `network` 下打不通直连(节点回了 `direct_path_required`)。
    public mutating func recordFailure(nodeID: String, network: String?, now: Date) {
        networkChanged(to: network)
        retryAt[nodeID] = now.addingTimeInterval(Self.retryInterval)
    }

    /// 现在要不要跳过这个节点:在同一个网络下记过失败,还没到再试的时间。
    public func shouldSkip(nodeID: String, network: String?, now: Date) -> Bool {
        guard network == self.network, let retryAt = retryAt[nodeID] else { return false }
        return now < retryAt
    }

    /// 网络变了:之前记下的都忘掉。
    public mutating func networkChanged(to network: String?) {
        guard network != self.network else { return }
        self.network = network
        retryAt = [:]
    }

    /// 这个节点后来打通了直连。
    public mutating func forget(nodeID: String) {
        retryAt[nodeID] = nil
    }

    /// 用户手动刷新、换了登录:全部重新试。
    public mutating func forgetAll() {
        retryAt = [:]
    }
}
