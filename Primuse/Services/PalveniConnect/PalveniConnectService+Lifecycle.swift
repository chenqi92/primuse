import Foundation
import PrimuseKit

extension PalveniConnectService {
    /// 设置里的「刷新」:重读节点,也忘掉「这个网络下直连不通」的记录,下一次连接马上再试
    /// (例如刚在后台给账号开了数据中转)。
    func refreshNodesRetryingDirectPaths() async {
        await endpoints.forgetDirectPathFailures()
        await refreshNodes()
    }
}

/// 退到后台久了关掉隧道(`PalveniConnectTunnelIdlePolicy`)。放着歌、扫描着的时候不关;端点留着,
/// 回到前台后下一次连接自己重开隧道。
extension PalveniConnectService {
    /// iOS、tvOS 退到后台没多久就会挂起进程,只能在那一小段后台时间里关;macOS 不挂起,多等一会儿。
    static var tunnelIdleGrace: TimeInterval {
        #if os(macOS)
        PalveniConnectTunnelIdlePolicy.desktopGrace
        #else
        PalveniConnectTunnelIdlePolicy.suspendingPlatformGrace
        #endif
    }

    /// - Parameter keepsTunnels: 到点时再问一次:还在放歌或扫描就不关。
    func sceneDidEnterBackground(keepsTunnels: @escaping @MainActor () -> Bool) {
        cancelIdleClose()
        let backgroundedAt = Date()
        self.backgroundedAt = backgroundedAt
        let endpoints = endpoints
        Task { await endpoints.setActive(false) }
        guard client != nil else { return }
        let grace = Self.tunnelIdleGrace
        let assertion = BackgroundTimeAssertion("primuse.palveni-connect.idle") { [weak self] in
            self?.idleCloseTask?.cancel()
        }
        idleCloseAssertion = assertion
        idleCloseTask = Task { @MainActor [weak self] in
            defer {
                assertion.end()
                if self?.idleCloseAssertion === assertion { self?.idleCloseAssertion = nil }
            }
            try? await Task.sleep(for: .seconds(grace))
            guard let self, self.backgroundedAt == backgroundedAt else { return }
            if Task.isCancelled {
                guard assertion.isExpired, !keepsTunnels() else { return }
            } else {
                guard PalveniConnectTunnelIdlePolicy.shouldCloseTunnels(
                    backgroundedAt: backgroundedAt,
                    now: Date(),
                    grace: grace,
                    isPlaybackActive: keepsTunnels()
                ) else { return }
            }
            await self.endpoints.closeTunnels()
            plog("🔗 Palveni Connect: closed tunnels after \(assertion.isExpired ? "background expiration" : "\(Int(grace))s in the background")")
        }
    }

    func sceneDidBecomeActive() {
        backgroundedAt = nil
        cancelIdleClose()
        let endpoints = endpoints
        let hasClient = client != nil
        if hasClient {
            refreshCertificatesIfNeeded()
        }
        // Run `networkChanged()` BEFORE `setActive(true)` in a single ordered task
        // so prewarm runs on refreshed tunnels instead of racing stale sockets.
        Task {
            if hasClient { await endpoints.networkChanged() }
            await endpoints.setActive(true)
        }
    }

    private func cancelIdleClose() {
        idleCloseTask?.cancel()
        idleCloseTask = nil
        endIdleCloseAssertion()
    }

    private func endIdleCloseAssertion() {
        idleCloseAssertion?.end()
        idleCloseAssertion = nil
    }
}
