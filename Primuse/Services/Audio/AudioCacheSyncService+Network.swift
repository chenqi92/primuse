#if os(iOS) || os(macOS)
import CryptoKit
import Darwin
import Foundation
import Network
import Observation

struct AudioCacheSyncInterfaceCandidate: Equatable, Sendable {
    let name: String
    let address: String
    let flags: UInt32
}

enum AudioCacheSyncNetworkPolicy {
    static let requiredInterfaceFlags: UInt32 = UInt32(IFF_UP | IFF_RUNNING)

    static func isRFC1918IPv4(_ host: String) -> Bool {
        guard let address = IPv4Address(host) else { return false }
        let bytes = Array(address.rawValue)
        return bytes[0] == 10
            || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
    }

    static func isLinkLocalIPv4(_ host: String) -> Bool {
        guard let address = IPv4Address(host) else { return false }
        let bytes = Array(address.rawValue)
        return bytes[0] == 169 && bytes[1] == 254
    }

    /// 优先返回处于 `IFF_UP | IFF_RUNNING` 状态的 `en*` RFC1918 私网地址，
    /// 避免在雷雳网桥或闲置有线口上误选 `169.254.x.x` 链路本地地址；
    /// 仅当不存在任何私网地址时回退到运行中的链路本地地址。
    static func preferredLocalAddress(from candidates: [AudioCacheSyncInterfaceCandidate]) -> String? {
        var fallbackLinkLocal: String?
        for candidate in candidates {
            guard candidate.name.hasPrefix("en"),
                  (candidate.flags & requiredInterfaceFlags) == requiredInterfaceFlags,
                  (candidate.flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            if isRFC1918IPv4(candidate.address) {
                return candidate.address
            }
            if fallbackLinkLocal == nil, isLinkLocalIPv4(candidate.address) {
                fallbackLinkLocal = candidate.address
            }
        }
        return fallbackLinkLocal
    }
}

extension AudioCacheSyncPolicy {
    /// Large manifests (up to 25,000 items) require SQLite catalog lookups and
    /// disk cache existence checks on the peer before it replies with a plan.
    static let planFrameTimeout: TimeInterval = 120

    static func shouldAbortReceiveLoop(
        for error: Error,
        isTaskCancelled: Bool = Task.isCancelled
    ) -> Bool {
        isTaskCancelled
            || error is CancellationError
            || error is NWError
            || error is AudioCacheSyncSocketError
    }
}

extension AudioCacheSyncService {
    /// Enables peer-to-peer AWDL on macOS only while the Cache Sync sheet is
    /// presented, avoiding 24/7 AWDL radio wakeups during normal idle use.
    func setSyncInterfacePresented(_ presented: Bool) {
        #if os(macOS)
        guard syncInterfacePresented != presented else { return }
        syncInterfacePresented = presented
        if !presented {
            restartListenerWithoutPeerToPeerIfNeeded()
        }
        #endif
    }

    #if os(macOS)
    var shouldRestartListenerWithoutPeerToPeer: Bool {
        !syncInterfacePresented
            && listenerIncludesPeerToPeer
            && activeIncomingConnectionCount == 0
            && operation != .transferring
            && listener != nil
    }

    func restartListenerWithoutPeerToPeerIfNeeded() {
        guard shouldRestartListenerWithoutPeerToPeer else { return }
        stopReceiving()
        if receiverShouldRun {
            startReceiving()
        }
    }
    #endif

    func finishIncomingConnection(_ connectionID: ObjectIdentifier) {
        incomingConnections.removeValue(forKey: connectionID)
        activeIncomingConnectionCount = max(0, activeIncomingConnectionCount - 1)
        guard activeIncomingConnectionCount == 0 else { return }
        guard receiverShouldRun else {
            stopReceiving()
            return
        }
        #if os(macOS)
        restartListenerWithoutPeerToPeerIfNeeded()
        #endif
        // 收着的时候换过网络,监听当时没有动;收完了再补上。
        if listener == nil || receiverState == .failed { handleNetworkPathChange() }
    }

    /// 挂上的观察拆不掉,只能等下一次变化时自己停:`isObservingNetworkPath` 说的是「还挂着一个」。
    /// 退到后台不清它,不然每切换一次前后台就多挂一个。
    func observeNetworkPathChangesIfNeeded() {
        guard receiverShouldRun else { return }
        lastObservedNetworkGeneration = NetworkMonitor.shared.pathGeneration
        guard !isObservingNetworkPath else { return }
        isObservingNetworkPath = true
        trackNextNetworkPathChange()
    }

    private func trackNextNetworkPathChange() {
        withObservationTracking {
            _ = NetworkMonitor.shared.pathGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.receiverShouldRun else {
                    self.isObservingNetworkPath = false
                    return
                }
                let generation = NetworkMonitor.shared.pathGeneration
                if generation != self.lastObservedNetworkGeneration {
                    self.lastObservedNetworkGeneration = generation
                    self.handleNetworkPathChange()
                }
                self.trackNextNetworkPathChange()
            }
        }
    }

    /// 网络路径切换或恢复时刷新连接码，并在后台接收端曾因无网失败或监听已空时自动重建。
    func handleNetworkPathChange() {
        guard receiverShouldRun else { return }
        if listener == nil || receiverState == .failed || receiverState == .stopped {
            guard activeIncomingConnectionCount == 0 else { return }
            if listener != nil {
                stopReceiving()
            }
            clearTransientNetworkIssueIfNeeded()
            startReceiving()
            return
        }

        guard let port = listener?.port else { return }
        updateConnectionCode(port: port)
        if connectionCode == nil {
            setReceiverNetworkState(.failed, issue: .networkUnavailable)
            closeListenerNobodyCanReach()
        } else {
            clearTransientNetworkIssueIfNeeded()
        }
    }

    /// 没有局域网地址就给不出连接码。没在广播的监听这时谁也连不进来,关掉等网络回来再开;用 Bonjour
    /// 广播着的留着:附近的设备走点对点(AWDL)不需要局域网地址,照样找得到它。
    func closeListenerNobodyCanReach() {
        guard connectionCode == nil, activeIncomingConnectionCount == 0,
              let unreachable = listener, unreachable.service == nil else { return }
        listener = nil
        listenerIncludesPeerToPeer = false
        unreachable.cancel()
    }

    func updateConnectionCode(port: NWEndpoint.Port?) {
        guard let port, let host = localAddressProvider() else {
            setConnectionCode(nil)
            return
        }
        let code = AudioCacheSyncInvitation(
            version: AudioCacheSyncPolicy.protocolVersion,
            host: host,
            port: port.rawValue,
            id: deviceID,
            name: localDeviceName,
            platform: platform,
            publicKey: receiverPrivateKey.publicKey.rawRepresentation
        ).code
        setConnectionCode(code)
    }

    nonisolated static func localAddress() -> String? {
        AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: currentInterfaceCandidates())
    }

    private nonisolated static func currentInterfaceCandidates() -> [AudioCacheSyncInterfaceCandidate] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var candidates: [AudioCacheSyncInterfaceCandidate] = []
        var cursor = interfaces
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let entry = current.pointee
            guard let address = entry.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else { continue }
            let value = String(
                decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            candidates.append(AudioCacheSyncInterfaceCandidate(
                name: String(cString: entry.ifa_name),
                address: value,
                flags: entry.ifa_flags
            ))
        }
        return candidates
    }
}

#if DEBUG
extension AudioCacheSyncService {
    func simulateIncomingConnectionStartForTesting() -> ObjectIdentifier {
        let token = NSObject()
        let id = ObjectIdentifier(token)
        activeIncomingConnectionCount += 1
        return id
    }

    func shutdownForTesting() {
        receiverShouldRun = false
        stopDiscovery()
        stopReceiving()
    }
}
#endif
#endif
