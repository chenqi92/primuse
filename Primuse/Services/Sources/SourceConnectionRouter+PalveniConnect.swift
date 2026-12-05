import Foundation
import PrimuseKit

// Palveni Connect 线路的连接器按需建:隧道的本机端口要等第一次握手前才拿得到
// (`RoutedConnectorCandidate.resolve`),拿到后建出真正的连接器存进 `resolvedConnectors`。
// 别的线路一直用候选自带的连接器。

extension SourceConnectionRouter {
    /// 这条线路现在用的连接器:按需建出的优先,否则是候选自带的(隧道线路上那个只是占位)。
    func connector(at index: Int) -> any MusicSourceConnector {
        resolvedConnectors[index] ?? candidates[index].connector
    }

    /// 握手:要按需建的先建一个新的(上一个断开),再连。拿不到端口时抛
    /// `PalveniConnectRouteError`,路由器当作没有这条线路。
    func establish(at index: Int) async throws {
        if let resolve = candidates[index].resolve {
            let resolved = try await resolve()
            if let stale = resolvedConnectors.updateValue(resolved, forKey: index) {
                await stale.disconnect()
            }
        }
        try await connector(at: index).connect()
    }
}
