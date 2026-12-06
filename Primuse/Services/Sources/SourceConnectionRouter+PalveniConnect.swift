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

    /// 握手:要按需建的先建一个新的(上一个断开),再连。回环监听若在挂起期间失效则作废后重绑一次。
    func establish(at index: Int) async throws {
        try await resolveConnectorIfNeeded(at: index)
        do {
            try await connector(at: index).connect()
        } catch {
            guard await candidates[index].invalidateDeadEndpoint?(error) == true else { throw error }
            try await resolveConnectorIfNeeded(at: index)
            try await connector(at: index).connect()
        }
    }

    /// 已选中的隧道候选若端口已被后台回收或换新,在发起请求前先换上新端口的连接器。
    func refreshActiveConnectorIfNeeded(at index: Int) async throws {
        guard let needsRefresh = candidates[index].needsRefresh, await needsRefresh() else { return }
        try await establish(at: index)
    }

    /// 读操作撞上已失效的本机回环监听时,作废旧端口并重绑连接器后重试一次。
    func recoverDeadEndpointIfNeeded(at index: Int, after error: any Error) async throws -> Bool {
        guard await candidates[index].invalidateDeadEndpoint?(error) == true else { return false }
        try await establish(at: index)
        return true
    }

    private func resolveConnectorIfNeeded(at index: Int) async throws {
        guard let resolve = candidates[index].resolve else { return }
        let resolved = try await resolve()
        if let stale = resolvedConnectors.updateValue(resolved, forKey: index) {
            await stale.disconnect()
        }
    }
}
