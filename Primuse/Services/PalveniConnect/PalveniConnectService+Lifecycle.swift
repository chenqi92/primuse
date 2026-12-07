import Foundation
import PrimuseKit
#if os(iOS) || os(tvOS)
import UIKit
#endif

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
        let assertion = PalveniConnectBackgroundAssertion.begin { [weak self] in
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
        // 在外面用过隧道的网络里,先把最近用过的隧道建好(还没登录好时等登录)。
        Task { await endpoints.setActive(true) }
        // 在后台期间网络可能换过:让开着的隧道重新找路。
        guard client != nil else { return }
        Task { await endpoints.networkChanged() }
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

/// 关隧道那一小段要的后台时间。macOS 不挂起进程,不用申请。
@MainActor
final class PalveniConnectBackgroundAssertion {
    private(set) var isExpired = false
    #if os(iOS) || os(tvOS)
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    #endif

    static func begin(onExpiration: @escaping @MainActor () -> Void) -> PalveniConnectBackgroundAssertion {
        let assertion = PalveniConnectBackgroundAssertion()
        #if os(iOS) || os(tvOS)
        assertion.identifier = UIApplication.shared.beginBackgroundTask(withName: "primuse.palveni-connect.idle") {
            MainActor.assumeIsolated {
                assertion.isExpired = true
                onExpiration()
            }
        }
        #endif
        return assertion
    }

    func end() {
        #if os(iOS) || os(tvOS)
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
        #endif
    }
}
