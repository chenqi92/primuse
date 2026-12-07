import Foundation
import PrimuseKit

// 各个路由器(iPhone / Mac 的连接器、Apple TV 的读取器与解析)共用的几个 Palveni Connect 小工具。

extension MusicSource {
    /// 连这条线路用的副本。隧道先向端点池要端口;拿不到(没登录、节点不在线)时给一份哪儿也连不上的,
    /// 交给调用处原有的失败处理去换下一条线路。nil 表示不分线路,用源本身。
    func connectionSource(for candidate: SourceConnectionCandidate?) async -> MusicSource {
        guard let candidate else { return self }
        guard candidate.kind == .palveniConnect else { return applyingConnectionCandidate(candidate) }
        return (try? await routedSource(for: candidate, palveniConnectPorts: PalveniConnectEndpointPool.shared))
            ?? applyingConnectionCandidate(candidate)
    }
}

extension MusicSource {
    /// 同上,但隧道开不了时返回 nil,调用处直接跳到下一条线路。
    func reachableConnectionSource(for candidate: SourceConnectionCandidate?) async -> MusicSource? {
        guard let candidate else { return self }
        guard candidate.kind == .palveniConnect else { return applyingConnectionCandidate(candidate) }
        return try? await routedSource(for: candidate, palveniConnectPorts: PalveniConnectEndpointPool.shared)
    }

    /// 同上,但隧道开不了时抛错:`PalveniConnectRouteError`(这条线路此刻走不了)或连不上的网络错误。
    func routedSource(for candidate: SourceConnectionCandidate) async throws -> MusicSource {
        try await routedSource(for: candidate, palveniConnectPorts: PalveniConnectEndpointPool.shared)
    }
}

extension PalveniConnectService {
    /// 这份绑定此刻可能走得通:登录着同一个控制端,节点列表里没说它不在线(还没问到节点时算可能)。
    func mayReach(_ binding: PalveniConnectBinding?) -> Bool {
        guard let binding, isSignedIn, let controlURL,
              PalveniConnectServerAddress.isSameServer(binding.controlURL, controlURL) else { return false }
        return node(id: binding.nodeID)?.online != false
    }
}
