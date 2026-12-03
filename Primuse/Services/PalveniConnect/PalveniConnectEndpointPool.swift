import Foundation
import Network
import PalveniConnect
import PrimuseKit

/// 各个源经 Palveni Connect 用的本机回环端点。
///
/// 每个「节点 + 服务」一个 `ServiceEndpoint`:第一次要端口时 `serve`,接着 `warmUp()` 确认隧道通、服务答话,
/// 之后一直复用,端口在进程里不变。退到后台久了隧道会被关掉(`closeTunnels()`),端点还在,下一次连接自己
/// 重开隧道。登出、换控制端时整池作废,端点全部停掉。端口只给本进程用,不写盘。
actor PalveniConnectEndpointPool: PalveniConnectPortProvider {
    static let shared = PalveniConnectEndpointPool()

    private struct Key: Hashable {
        let nodeID: String
        let serviceID: String

        init(_ binding: PalveniConnectBinding) {
            nodeID = binding.nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
            serviceID = binding.serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private var client: ConnectClient?
    private var controlURL: String?
    private var generation: UInt64 = 0
    private var endpoints: [Key: ServiceEndpoint] = [:]
    private var warmedUp: Set<Key> = []
    private var opening: [Key: Task<ServiceEndpoint, any Error>] = [:]
    private var warming: [Key: Task<Void, any Error>] = [:]
    /// 控制端说会话失效了:交给账号那边改状态。
    private var onUnauthorized: (@Sendable () -> Void)?
    /// 登录着时看网络换没换(Wi-Fi ↔ 蜂窝、换了网络):换了就告诉 SDK,让开着的隧道重新找路。
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?

    /// 换上(或拿掉)登录好的客户端。旧的端点都停掉,正在开的作废。
    func attach(client: ConnectClient?, controlURL: String?, onUnauthorized: (@Sendable () -> Void)?) {
        generation &+= 1
        for task in opening.values { task.cancel() }
        for task in warming.values { task.cancel() }
        let retired = Array(endpoints.values)
        opening = [:]
        warming = [:]
        endpoints = [:]
        warmedUp = []
        self.client = client
        self.controlURL = controlURL
        self.onUnauthorized = onUnauthorized
        for endpoint in retired { endpoint.stop() }
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
        guard client != nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.signature(of: path)
            Task { await self?.pathDidChange(signature) }
        }
        monitor.start(queue: DispatchQueue(label: "com.welape.primuse.palveni-connect.path"))
        pathMonitor = monitor
    }

    /// 网络换了(回到前台时也调一次):开着的隧道重新找直连、换中转。
    func networkChanged() async {
        guard let client else { return }
        await client.networkChanged()
    }

    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 {
        guard let client, let controlURL,
              PalveniConnectServerAddress.isSameServer(binding.controlURL, controlURL) else {
            throw PalveniConnectRouteError.notSignedIn
        }
        let key = Key(binding)
        let currentGeneration = self.generation
        let endpoint = try await openEndpoint(for: key, client: client, generation: currentGeneration)
        if !warmedUp.contains(key) {
            try await warmUp(endpoint, key: key, generation: currentGeneration)
        }
        let port = endpoint.port()
        guard port > 0 else { throw PalveniConnectRouteError.invalidPort }
        return port
    }

    /// 端点开着时隧道走的是哪条路;还没开过端点或隧道没开时为 nil。
    func pathStatus(for binding: PalveniConnectBinding) async -> PalveniConnectPathStatus? {
        guard let endpoint = endpoints[Key(binding)] else { return nil }
        let path = await endpoint.path()
        let relayAllowed = await endpoint.relayAllowed()
        let isRelay: Bool?
        switch path?.kind {
        case .direct?: isRelay = false
        case .relay?: isRelay = true
        case .unknown?, nil: isRelay = nil
        }
        return PalveniConnectPathStatus.resolve(tunnelOpen: path != nil, isRelay: isRelay, relayAllowed: relayAllowed)
    }

    /// 关掉所有隧道;端点留着,下一次连接自己重开。
    func closeTunnels() async {
        guard let client else { return }
        await client.closeTunnels()
    }

    private func openEndpoint(for key: Key, client: ConnectClient, generation: UInt64) async throws -> ServiceEndpoint {
        if let existing = endpoints[key] { return existing }
        let task: Task<ServiceEndpoint, any Error>
        if let pending = opening[key] {
            task = pending
        } else {
            task = Task { try await client.serve(nodeId: key.nodeID, service: key.serviceID) }
            opening[key] = task
        }
        let endpoint: ServiceEndpoint
        do {
            endpoint = try await task.value
        } catch {
            if self.generation == generation { opening[key] = nil }
            throw translated(error)
        }
        guard self.generation == generation else {
            endpoint.stop()
            throw PalveniConnectRouteError.notSignedIn
        }
        opening[key] = nil
        if let existing = endpoints[key] { return existing }
        endpoints[key] = endpoint
        return endpoint
    }

    private func warmUp(_ endpoint: ServiceEndpoint, key: Key, generation: UInt64) async throws {
        let task: Task<Void, any Error>
        if let pending = warming[key] {
            task = pending
        } else {
            task = Task { try await endpoint.warmUp() }
            warming[key] = task
        }
        do {
            try await task.value
        } catch {
            if self.generation == generation { warming[key] = nil }
            throw translated(error)
        }
        guard self.generation == generation else { throw PalveniConnectRouteError.notSignedIn }
        warming[key] = nil
        warmedUp.insert(key)
    }

    private func pathDidChange(_ signature: String) async {
        let previous = lastPathSignature
        lastPathSignature = signature
        guard let previous, previous != signature else { return }
        await networkChanged()
    }

    private nonisolated static func signature(of path: NWPath) -> String {
        let interfaces = path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
        return "\(path.status)|\(interfaces)"
    }

    private func translated(_ error: any Error) -> any Error {
        guard let connectError = error as? ConnectError else { return error }
        if case .Unauthorized = connectError {
            onUnauthorized?()
            return PalveniConnectRouteError.notSignedIn
        }
        return Self.routeError(for: connectError)
    }
}

extension PalveniConnectEndpointPool {
    nonisolated static func failure(for error: ConnectError) -> PalveniConnectFailure {
        switch error {
        case .Unauthorized: .signedOut
        case .NotFound: .notFound
        case .Forbidden: .forbidden
        case .Refused(let code, _): .refused(code: code)
        case .Timeout: .timeout
        case .Invalid: .invalid
        case .Server(let status, _): .server(status: Int(status))
        // 网络错误,以及以后的 SDK 新加的(端口被占等)都按连不上算。
        default: .network
        }
    }

    /// 路由器看到的样子:网络错误的错误码,配一句能给用户看的说明,原来的错误挂在下面。
    nonisolated static func routeError(for error: ConnectError) -> URLError {
        let failure = failure(for: error)
        return URLError(failure.urlErrorCode, userInfo: [
            NSLocalizedDescriptionKey: String(localized: String.LocalizationValue(failure.messageKey)),
            NSUnderlyingErrorKey: error as NSError,
        ])
    }

    /// 设置页、诊断里写的一句话。
    nonisolated static func message(for error: any Error) -> String {
        if let connectError = error as? ConnectError {
            return String(localized: String.LocalizationValue(failure(for: connectError).messageKey))
        }
        if let routeError = error as? PalveniConnectRouteError {
            switch routeError {
            case .notSignedIn, .portProviderMissing: return String(localized: "palveni_connect_error_signed_out")
            case .routeUnavailable, .invalidPort: return String(localized: "palveni_connect_error_invalid")
            }
        }
        return error.localizedDescription
    }
}
