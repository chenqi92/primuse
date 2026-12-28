import Foundation
import Network
import PalveniConnect
import PrimuseKit

protocol PalveniConnectDiagnosticEndpointOpening: PalveniConnectPortProvider {
    func loopbackPort(for binding: PalveniConnectBinding, retryingDirectPath: Bool) async throws -> UInt16
    func activeLoopbackPort(for binding: PalveniConnectBinding) async -> UInt16?
    func pathStatus(for binding: PalveniConnectBinding) async -> PalveniConnectPathStatus?
}

extension PalveniConnectDiagnosticEndpointOpening {
    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 {
        try await loopbackPort(for: binding, retryingDirectPath: false)
    }

    func activeLoopbackPort(for binding: PalveniConnectBinding) async -> UInt16? { nil }
}

/// 各个源经 Palveni Connect 用的本机回环端点。
///
/// 每个「节点 + 服务」一个 `ServiceEndpoint`:第一次要端口时 `serve`,接着 `warmUp()` 确认隧道通、服务答话,
/// 之后一直复用,端口在进程里不变。退到后台久了隧道会被关掉(`closeTunnels()`),端点还在,下一次连接自己
/// 重开隧道。登出、换控制端时整池作废,端点全部停掉。端口只给本进程用,不写盘。
///
/// 账号没有数据中转额度、这个网络下又打不通直连时,记下来(`PalveniConnectDirectPathMemo`):同一个网络里
/// 一段时间内不再为这个节点开隧道,路由器直接换下一条线路,不用每次都等。
///
/// 在外面真正用到过隧道的网络记下来(`PalveniConnectPrewarmLedger`):App 回到前台、或者在前台时换到这样的
/// 网络,先在后台把最近用过的隧道建好,点播放时不用再等连接。
actor PalveniConnectEndpointPool: PalveniConnectPortProvider, PalveniConnectDiagnosticEndpointOpening {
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
    private var warmUpEpoch: UInt64 = 0
    private var endpoints: [Key: ServiceEndpoint] = [:]
    private var warmedUp: Set<Key> = []
    private var opening: [Key: Task<ServiceEndpoint, any Error>] = [:]
    private var warming: [Key: Task<Void, any Error>] = [:]
    /// 控制端说会话失效了:交给账号那边改状态。
    private var onUnauthorized: (@Sendable () -> Void)?
    /// 登录着时看网络换没换(Wi-Fi ↔ 蜂窝、换了同网关的不同 Wi-Fi):换了就回收旧网络死隧道并重新找路。
    private var pathMonitor: NWPathMonitor?
    private var pathStabilizer = SourceNetworkPathStabilizer()
    private var pathCooldownTask: Task<Void, Never>?
    private var lastPathSignature: String?
    /// 哪些节点在当前网络下打不通直连。
    private var directPaths = PalveniConnectDirectPathMemo()
    /// 在哪些网络里用到过隧道;存在 UserDefaults 里,冷启动也能预热。
    private var prewarmLedger = PalveniConnectEndpointPool.loadPrewarmLedger()
    /// 同一个服务在同一个网络里一分钟内只记一次,免得每个连接都写盘。
    private var lastRecordedUse: [String: Date] = [:]
    /// App 在前台:只在前台预热。
    private var isActive = false
    /// 想预热但还没登录好、或者还不知道在哪个网络:等登录、等第一次网络回报。
    private var prewarmPending = false
    private var prewarmTask: Task<Void, Never>?
    private var networkChangedEventCount = 0

    /// 换上(或拿掉)登录好的客户端。旧的端点都停掉,正在开的作废。
    func attach(client: ConnectClient?, controlURL: String?, onUnauthorized: (@Sendable () -> Void)?) {
        generation &+= 1
        warmUpEpoch &+= 1
        for task in opening.values { task.cancel() }
        for task in warming.values { task.cancel() }
        let retired = Array(endpoints.values)
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmPending = isActive && client != nil
        if client == nil {
            // 退出登录、换了控制端:之前账号的节点服务不再预热。
            prewarmLedger.forgetAll()
            lastRecordedUse = [:]
            savePrewarmLedger()
        }
        opening = [:]
        warming = [:]
        endpoints = [:]
        warmedUp = []
        directPaths = PalveniConnectDirectPathMemo()
        self.client = client
        self.controlURL = controlURL
        self.onUnauthorized = onUnauthorized
        for endpoint in retired { endpoint.stop() }
        pathMonitor?.cancel()
        pathMonitor = nil
        pathCooldownTask?.cancel()
        pathCooldownTask = nil
        pathStabilizer = SourceNetworkPathStabilizer()
        lastPathSignature = nil
        guard client != nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let fingerprint = SourceNetworkPathFingerprint(path: path)
            Task { await self?.observeNetworkPath(fingerprint) }
        }
        monitor.start(queue: DispatchQueue(label: "com.welape.primuse.palveni-connect.path"))
        pathMonitor = monitor
    }

    /// 网络换了、回到前台或 macOS 休眠唤醒时调用：先清空陈旧的 `warmedUp` 标记与进行中的预热，
    /// 再让开着的隧道重新找直连、换中转，并在前台按需重新预热。
    func networkChanged() async {
        warmUpEpoch &+= 1
        for task in warming.values { task.cancel() }
        warming.removeAll()
        warmedUp.removeAll()
        prewarmTask?.cancel()
        prewarmTask = nil
        networkChangedEventCount &+= 1
        guard let client else { return }
        await client.networkChanged()
        prewarmIfUseful()
    }

    func markWarmedUpForTesting(_ binding: PalveniConnectBinding) {
        warmedUp.insert(Key(binding))
    }

    func isWarmedUpForTesting(_ binding: PalveniConnectBinding) -> Bool {
        warmedUp.contains(Key(binding))
    }

    func lifecycleSnapshotForTesting() -> (isActive: Bool, warmedUpCount: Int, networkChangedCount: Int) {
        (isActive, warmedUp.count, networkChangedEventCount)
    }

    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 {
        try await loopbackPort(for: binding, retryingDirectPath: false)
    }

    /// - Parameter retryingDirectPath: 用户自己发起的连接检查传 true:之前记过「这个网络下直连不通」也真去连一次。
    func loopbackPort(for binding: PalveniConnectBinding, retryingDirectPath: Bool) async throws -> UInt16 {
        guard let client, let controlURL,
              PalveniConnectServerAddress.isSameServer(binding.controlURL, controlURL) else {
            throw PalveniConnectRouteError.notSignedIn
        }
        let key = Key(binding)
        if !retryingDirectPath,
           directPaths.shouldSkip(nodeID: key.nodeID, network: lastPathSignature, now: Date()) {
            // 还开着的隧道后来自己打通了直连,就照常用。
            guard await pathStatus(for: binding) == .direct else { throw Self.directPathUnavailable() }
            directPaths.forget(nodeID: key.nodeID)
        }
        let currentGeneration = self.generation
        let endpoint = try await openEndpoint(for: key, client: client, generation: currentGeneration)
        if PalveniConnectEndpointWarmUpPolicy.shouldWarmUp(
            isWarmedUp: warmedUp.contains(key),
            retryingDirectPath: retryingDirectPath
        ) {
            try await warmUp(endpoint, key: key, generation: currentGeneration)
        }
        let port = endpoint.port()
        guard port > 0 else { throw PalveniConnectRouteError.invalidPort }
        if !retryingDirectPath, let network = lastPathSignature {
            recordTunnelUse(binding, network: network)
        }
        return port
    }

    /// App 到了前台(传 true)或者退到后台(传 false)。到前台时,这个网络之前用到过隧道就先预热。
    func setActive(_ active: Bool) {
        isActive = active
        if active {
            prewarmIfUseful()
        } else {
            prewarmTask?.cancel()
            prewarmTask = nil
            prewarmPending = false
        }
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

    /// 忘掉「这个网络下直连不通」的记录(用户在设置里点了刷新),下一次连接马上再试。
    func forgetDirectPathFailures() {
        directPaths.forgetAll()
    }

    /// 当前已打开端点的回环端口;还没开过或已被回收时返回 nil。
    func activeLoopbackPort(for binding: PalveniConnectBinding) -> UInt16? {
        guard let endpoint = endpoints[Key(binding)] else { return nil }
        let port = endpoint.port()
        return port > 0 ? port : nil
    }

    func invalidateLoopbackPort(_ port: UInt16, for binding: PalveniConnectBinding) {
        let key = Key(binding)
        guard let existing = endpoints[key], existing.port() == port else { return }
        endpoints.removeValue(forKey: key)
        warmedUp.remove(key)
        warming.removeValue(forKey: key)?.cancel()
        existing.stop()
    }

    /// 关掉所有隧道并停掉空闲的本机回环监听:iOS / tvOS 随后挂起进程时内核会 `sodefunct` 监听 socket,
    /// 提前停掉让下一次唤醒绑定全新的回环端口,不会撞上僵尸监听。
    func closeTunnels() async {
        generation &+= 1
        warmUpEpoch &+= 1
        prewarmTask?.cancel()
        prewarmTask = nil
        for task in opening.values { task.cancel() }
        for task in warming.values { task.cancel() }
        let retired = Array(endpoints.values)
        opening.removeAll()
        warming.removeAll()
        endpoints.removeAll()
        warmedUp.removeAll()
        for endpoint in retired { endpoint.stop() }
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
            if self.generation == generation, opening[key] == task { opening[key] = nil }
            throw translated(error)
        }
        guard self.generation == generation else {
            endpoint.stop()
            throw PalveniConnectRouteError.notSignedIn
        }
        if opening[key] == task { opening[key] = nil }
        if let existing = endpoints[key] {
            if existing !== endpoint { endpoint.stop() }
            return existing
        }
        endpoints[key] = endpoint
        return endpoint
    }

    private func warmUp(_ endpoint: ServiceEndpoint, key: Key, generation: UInt64) async throws {
        let epoch = self.warmUpEpoch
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
            if self.generation == generation, self.warmUpEpoch == epoch {
                if warming[key] == task { warming[key] = nil }
                warmedUp.remove(key)
                if Self.isDirectPathRefusal(error) {
                    directPaths.recordFailure(nodeID: key.nodeID, network: lastPathSignature, now: Date())
                }
            }
            throw translated(error)
        }
        guard self.generation == generation else { throw PalveniConnectRouteError.notSignedIn }
        if self.warmUpEpoch == epoch {
            if warming[key] == task { warming[key] = nil }
            warmedUp.insert(key)
        }
    }

    func observeNetworkPath(_ fingerprint: SourceNetworkPathFingerprint) async {
        switch pathStabilizer.observe(fingerprint) {
        case .none:
            break
        case .publishImmediately(_, let cooldownToken, let cooldownSeconds):
            pathCooldownTask?.cancel()
            pathCooldownTask = nil
            await pathDidChange(Self.signature(of: fingerprint))
            if let cooldownToken, cooldownSeconds > 0 {
                armPathCooldown(token: cooldownToken, seconds: cooldownSeconds)
            }
        }
    }

    private func armPathCooldown(token: UInt64, seconds: TimeInterval) {
        pathCooldownTask?.cancel()
        pathCooldownTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int((seconds * 1000).rounded())))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.handlePathCooldownExpiry(token: token)
        }
    }

    private func handlePathCooldownExpiry(token: UInt64) async {
        switch pathStabilizer.finishCooldown(token: token) {
        case .settled:
            pathCooldownTask = nil
        case .publishTrailing(let committed, let nextToken, let nextSeconds):
            await pathDidChange(Self.signature(of: committed))
            armPathCooldown(token: nextToken, seconds: nextSeconds)
        }
    }

    private func pathDidChange(_ signature: String) async {
        let previous = lastPathSignature
        lastPathSignature = signature
        directPaths.networkChanged(to: signature)
        if let previous, previous != signature {
            await networkChanged()
            return
        }
        if prewarmPending { prewarmIfUseful() }
    }

    // MARK: - 预热

    private static let prewarmLedgerKey = "palveniConnect.prewarmLedger"

    private func recordTunnelUse(_ binding: PalveniConnectBinding, network: String) {
        let key = Key(binding)
        let marker = "\(key.nodeID)|\(key.serviceID)|\(network)"
        let now = Date()
        if let last = lastRecordedUse[marker], now.timeIntervalSince(last) < 60 { return }
        lastRecordedUse[marker] = now
        prewarmLedger.recordUse(of: binding, network: network, now: now)
        savePrewarmLedger()
    }

    /// 前台、登录着、知道在哪个网络时,把这个网络里最近用过的隧道建好;不满足就等。
    private func prewarmIfUseful() {
        guard isActive, prewarmTask == nil else { return }
        guard client != nil, let controlURL, let network = lastPathSignature else {
            prewarmPending = isActive
            return
        }
        prewarmPending = false
        let now = Date()
        let bindings = prewarmLedger.bindings(toPrewarmOn: network, now: now).filter { binding in
            PalveniConnectServerAddress.isSameServer(binding.controlURL, controlURL)
                && !directPaths.shouldSkip(nodeID: Key(binding).nodeID, network: network, now: now)
        }
        guard !bindings.isEmpty else { return }
        let generation = self.generation
        prewarmTask = Task { [weak self] in
            for binding in bindings {
                guard !Task.isCancelled else { break }
                await self?.prewarm(binding, generation: generation)
            }
            await self?.prewarmFinished(generation: generation)
        }
    }

    private func prewarm(_ binding: PalveniConnectBinding, generation: UInt64) async {
        guard let client, self.generation == generation else { return }
        let key = Key(binding)
        do {
            let endpoint = try await openEndpoint(for: key, client: client, generation: generation)
            try await warmUp(endpoint, key: key, generation: generation)
            plog("🔗 Palveni Connect: prewarmed a tunnel for \(binding.nodeName) / \(binding.serviceName)")
        } catch {
            // 预热失败不打扰:真要连的时候,路由器照常处理这条线路。
        }
    }

    private func prewarmFinished(generation: UInt64) {
        if self.generation == generation { prewarmTask = nil }
    }

    private nonisolated static func loadPrewarmLedger() -> PalveniConnectPrewarmLedger {
        guard let data = UserDefaults.standard.data(forKey: prewarmLedgerKey),
              let ledger = try? JSONDecoder().decode(PalveniConnectPrewarmLedger.self, from: data) else {
            return PalveniConnectPrewarmLedger()
        }
        return ledger
    }

    private func savePrewarmLedger() {
        guard !prewarmLedger.isEmpty, let data = try? JSONEncoder().encode(prewarmLedger) else {
            UserDefaults.standard.removeObject(forKey: Self.prewarmLedgerKey)
            return
        }
        UserDefaults.standard.set(data, forKey: Self.prewarmLedgerKey)
    }

    /// 网络的标识:按活动路由指纹区分两个同网关(如 192.168.0.1 / 192.168.1.1)的不同 Wi-Fi,并屏蔽待机蜂窝抖动。
    nonisolated static func signature(of fingerprint: SourceNetworkPathFingerprint) -> String {
        fingerprint.routeSignature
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
    /// 节点不肯经中转传数据、等了一会儿也没打通直连。
    nonisolated static func isDirectPathRefusal(_ error: any Error) -> Bool {
        guard let connectError = error as? ConnectError, case .Refused(let code, _) = connectError else { return false }
        return code == PalveniConnectFailure.directPathRequiredCode
    }

    /// 这个网络下之前打不通直连、这次直接跳过时给路由器的错误,和真去连失败时一样。
    nonisolated static func directPathUnavailable() -> URLError {
        let failure = PalveniConnectFailure.refused(code: PalveniConnectFailure.directPathRequiredCode)
        return URLError(failure.urlErrorCode, userInfo: [
            NSLocalizedDescriptionKey: String(localized: String.LocalizationValue(failure.messageKey)),
        ])
    }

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
        var userInfo: [String: Any] = [
            NSLocalizedDescriptionKey: String(localized: String.LocalizationValue(failure.messageKey)),
            NSUnderlyingErrorKey: error as NSError,
            PalveniConnectFailure.tunnelErrorUserInfoKey: true,
        ]
        if case .refused(let code) = failure {
            userInfo[PalveniConnectFailure.refusalCodeUserInfoKey] = code
        }
        return URLError(failure.urlErrorCode, userInfo: userInfo)
    }

    nonisolated static func diagnosticSuggestion(for error: any Error) -> String {
        if let connectError = error as? ConnectError,
           failure(for: connectError).isTargetServiceUnreachable {
            return String(localized: "palveni_connect_diag_service_suggestion")
        }
        if let code = (error as NSError).userInfo[PalveniConnectFailure.refusalCodeUserInfoKey] as? String,
           PalveniConnectFailure.refused(code: code).isTargetServiceUnreachable {
            return String(localized: "palveni_connect_diag_service_suggestion")
        }
        return String(localized: "palveni_connect_diag_tunnel_suggestion")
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
