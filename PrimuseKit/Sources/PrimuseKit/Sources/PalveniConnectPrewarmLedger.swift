import Foundation

/// 记下「在哪些网络里真正用到了隧道」,供回到前台时预热。
///
/// 路由器只在源自己的地址都连不上时才走 Palveni Connect,所以在家用内网时不会记;在外面(蜂窝、
/// 公司或咖啡店的 Wi-Fi)用过,就记下这个网络和用到的节点服务。回到前台、或者换到这样的网络时,
/// 先在后台把最近用过的隧道建好,点播放时不用再等连接。只留最近一周、最多几个网络和几个服务。
public struct PalveniConnectPrewarmLedger: Codable, Equatable, Sendable {
    /// 最多记几个网络;再多就丢掉最久没用的那个。
    public static let maximumNetworks = 8
    /// 每个网络最多预热几个服务。
    public static let maximumBindings = 3
    /// 多久没在这个网络用过就不再预热。
    public static let freshness: TimeInterval = 7 * 86_400

    struct Use: Codable, Equatable, Sendable {
        var binding: PalveniConnectBinding
        var network: String
        var at: Date
    }

    private var uses: [Use] = []

    public init() {}

    /// 隧道真正被用上了:源自己的地址都连不上,走了 Palveni Connect。
    public mutating func recordUse(of binding: PalveniConnectBinding, network: String, now: Date) {
        uses.removeAll { $0.network == network && Self.sameService($0.binding, binding) }
        uses.append(Use(binding: binding, network: network, at: now))
        trim(now: now)
    }

    /// 在这个网络值得预热的服务:在这里用过、不超过一周,最近用的在前。
    public func bindings(toPrewarmOn network: String, now: Date) -> [PalveniConnectBinding] {
        uses
            .filter { $0.network == network && now.timeIntervalSince($0.at) < Self.freshness }
            .sorted { $0.at > $1.at }
            .prefix(Self.maximumBindings)
            .map(\.binding)
    }

    /// 退出登录、换了账号:之前的节点服务都不算数。
    public mutating func forgetAll() {
        uses = []
    }

    public var isEmpty: Bool { uses.isEmpty }

    private mutating func trim(now: Date) {
        uses.removeAll { now.timeIntervalSince($0.at) >= Self.freshness }
        // 每个网络只留最近的几个服务。
        var kept: [Use] = []
        for use in uses.sorted(by: { $0.at > $1.at }) {
            let sameNetwork = kept.filter { $0.network == use.network }.count
            if sameNetwork < Self.maximumBindings { kept.append(use) }
        }
        // 网络太多时丢掉最久没用的。
        var networks: [String] = []
        for use in kept where !networks.contains(use.network) { networks.append(use.network) }
        let allowed = Set(networks.prefix(Self.maximumNetworks))
        uses = kept.filter { allowed.contains($0.network) }.sorted { $0.at < $1.at }
    }

    private static func sameService(_ a: PalveniConnectBinding, _ b: PalveniConnectBinding) -> Bool {
        a.nodeID == b.nodeID && a.serviceID == b.serviceID
            && PalveniConnectServerAddress.isSameServer(a.controlURL, b.controlURL)
    }
}
