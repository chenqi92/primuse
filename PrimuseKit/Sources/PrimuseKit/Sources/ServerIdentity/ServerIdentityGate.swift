import Foundation

/// 要核对的一条线路：哪个源、什么类型、服务根地址，以及这条线路的传输是否已经认证了服务器。
public struct ServerIdentityTarget: Sendable, Hashable {
    public let sourceID: String
    public let sourceType: MusicSourceType
    /// 服务根（含反代前缀）。主机按它算，免登录读取也打到它上面。
    public let baseURL: URL
    /// 传输本身已经认证了服务器：系统或用户信任过的 HTTPS、SFTP 主机密钥。由调用方按
    /// 自己的 TLS 策略填：同一个 https 地址，有的会话严格校验证书，有的对私网自签证书放行。
    public let transportAuthenticatesServer: Bool

    public init(sourceID: String, sourceType: MusicSourceType, baseURL: URL, transportAuthenticatesServer: Bool) {
        self.sourceID = sourceID
        self.sourceType = sourceType
        self.baseURL = baseURL
        self.transportAuthenticatesServer = transportAuthenticatesServer
    }

    public var scope: ServerIdentityAddressPolicy.Scope { ServerIdentityAddressPolicy.scope(of: baseURL) }

    /// 展示与记录用的 `主机:端口`。
    public var address: String {
        let host = baseURL.host(percentEncoded: false) ?? ""
        let port = baseURL.port ?? (baseURL.scheme?.lowercased() == "https" ? 443 : 80)
        return NetworkHostAuthority.authority(host: host, port: port) ?? "\(host):\(port)"
    }
}

/// 免登录读一次服务器身份。不带任何凭据、cookie 或令牌。
public protocol ServerIdentityFetching: Sendable {
    /// 对面应答了但给不出身份时返回 `.absent`；连不上、超时、服务端暂时答不了时抛错，
    /// 按传输失败处理，不算对不上。
    func fetchIdentity(for target: ServerIdentityTarget) async throws -> ServerIdentityPinPolicy.Observation
}

/// 这个地址上的不是之前那台服务器。凭据一个都没发；线路选择把它当成这条线路走不通，
/// 换下一条。
public struct ServerIdentityMismatchError: LocalizedError, Sendable, Equatable {
    public let sourceID: String
    public let address: String

    public init(sourceID: String, address: String) {
        self.sourceID = sourceID
        self.address = address
    }

    public var errorDescription: String? {
        PMString("server_identity_mismatch_error", address)
    }
}

/// 发凭据之前核对服务器身份、登录成功之后记住它。
///
/// 每条线路每个网络代次（`SourceConnectionRuntime.routeGeneration`）只读一次：结论按
/// 「源 + 地址 + 代次」缓存，同一代次里的后续连接直接用，不给每次读取加一次往返。
/// 换了网络，代次一变，下一次连接重新核对。
public actor ServerIdentityGate {
    public static let shared = ServerIdentityGate()

    public enum CheckResult: Sendable, Equatable {
        /// 这条线路不用核对：公网、回环、覆盖网、传输已认证服务器，或协议没有身份。
        case notRequired
        /// 还没钉过，放行；登录成功后记下。
        case firstUse
        case match
    }

    private struct VerdictKey: Hashable, Sendable {
        let sourceID: String
        let endpoint: String
        let generation: UInt64
    }

    private enum CachedVerdict: Sendable {
        case firstUse(learnable: String?)
        case match
        case mismatch(ServerIdentityMismatchError)
    }

    private let store: ServerIdentityPinStore
    private let routeGeneration: @Sendable () async -> UInt64
    private let now: @Sendable () -> Date
    private var verdicts: [VerdictKey: CachedVerdict] = [:]
    private var inFlight: [VerdictKey: (id: UUID, task: Task<ServerIdentityPinPolicy.Observation, Error>)] = [:]
    private var learningAttempted: Set<VerdictKey> = []
    private var learningTasks: [UUID: Task<Void, Never>] = [:]
    private var cachedGeneration: UInt64?

    public init(
        store: ServerIdentityPinStore = .shared,
        routeGeneration: @escaping @Sendable () async -> UInt64 = ServerIdentityGate.currentRouteGeneration,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.routeGeneration = routeGeneration
        self.now = now
    }
}

public extension ServerIdentityGate {
    /// 发凭据之前调。私网上不认证服务器的线路先免登录读一次身份：与钉住的对不上就记下来、
    /// 抛 `ServerIdentityMismatchError`，调用方一个凭据都不发。连不上时原样抛传输错误。
    ///
    /// - Parameter refresh: 连接检查要现读，不用这一代次的缓存。
    @discardableResult
    func verifyBeforeCredentials(
        _ target: ServerIdentityTarget,
        fetcher: any ServerIdentityFetching,
        refresh: Bool = false
    ) async throws -> CheckResult {
        guard let family = ServerIdentityProbe.family(for: target.sourceType),
              ServerIdentityPinPolicy.requiresCheck(
                  scope: target.scope,
                  transportAuthenticatesServer: target.transportAuthenticatesServer
              ) else { return .notRequired }
        let key = await verdictKey(for: target)
        if !refresh, let cached = verdicts[key] { return try result(of: cached) }

        let observation = try await observe(target, key: key, fetcher: fetcher, shared: !refresh)
        try Task.checkCancellation()
        let pinned = store.pin(for: target.sourceID).flatMap { $0.family == family ? $0 : nil }
        switch ServerIdentityPinPolicy.verdict(pinned: pinned, observation: observation) {
        case .firstUse(let learnable):
            verdicts[key] = .firstUse(learnable: learnable)
            return .firstUse
        case .match:
            verdicts[key] = .match
            store.clearNotices(sourceID: target.sourceID, address: target.address)
            return .match
        case .mismatch(let observed, let pinnedIdentity):
            store.recordMismatch(
                sourceID: target.sourceID,
                address: target.address,
                family: family,
                observed: observed,
                pinned: pinnedIdentity,
                at: now()
            )
            let error = ServerIdentityMismatchError(sourceID: target.sourceID, address: target.address)
            verdicts[key] = .mismatch(error)
            throw error
        }
    }

    /// 登录成功之后调，不等网络。核对过的私网线路直接记下登录前读到的身份；没核对的线路
    /// （公网、HTTPS、覆盖网）在后台读一次再记，每条线路每个代次至多一次。
    func noteAuthenticated(_ target: ServerIdentityTarget, fetcher: any ServerIdentityFetching) async {
        guard let family = ServerIdentityProbe.family(for: target.sourceType) else { return }
        let key = await verdictKey(for: target)
        let strength = ServerIdentityPinPolicy.learningStrength(
            scope: target.scope,
            transportAuthenticatesServer: target.transportAuthenticatesServer
        )
        switch verdicts[key] {
        case .firstUse(let learnable)?:
            verdicts[key] = .match
            if let learnable { learn(learnable, family: family, strength: strength, target: target) }
            return
        case .match?, .mismatch?:
            return
        case nil:
            break
        }
        guard learningAttempted.insert(key).inserted else { return }
        let id = UUID()
        learningTasks[id] = Task { [weak self] in
            let observation = try? await fetcher.fetchIdentity(for: target)
            await self?.finishBackgroundLearning(id: id, observation: observation, family: family, strength: strength, target: target)
        }
    }

    /// 「信任这台服务器」。丢掉这个源的缓存结论，下次连接按新钉重新核对。
    func trust(_ notice: ServerIdentityNotice) {
        store.trust(notice, at: now())
        forgetVerdicts(sourceID: notice.sourceID)
    }

    /// 「保持不连接」：不再提示，照旧不连。
    func keepNotConnecting(_ notice: ServerIdentityNotice) {
        store.keepNotConnecting(notice)
    }

    /// 源删掉、或者要从头认识这台服务器时。
    func forget(sourceID: String) {
        store.removeAll(for: sourceID)
        forgetVerdicts(sourceID: sourceID)
    }
}

extension ServerIdentityGate {
    /// 结论按这个网络代次缓存：换了网络（`SourceConnectionRuntime` 观察到路径变化）就重新核对。
    public static func currentRouteGeneration() async -> UInt64 {
        await SourceConnectionRuntime.shared.routeGeneration()
    }

    /// 测试用：等后台学习做完。
    func waitForBackgroundLearning() async {
        while let task = learningTasks.values.first {
            await task.value
        }
    }

    private func verdictKey(for target: ServerIdentityTarget) async -> VerdictKey {
        let generation = await routeGeneration()
        if cachedGeneration != generation {
            // 换了网络：上一代次的结论全部作废，表的大小与源的线路数同阶。
            verdicts.removeAll()
            learningAttempted.removeAll()
            cachedGeneration = generation
        }
        return VerdictKey(
            sourceID: target.sourceID,
            endpoint: target.baseURL.absoluteString.lowercased(),
            generation: generation
        )
    }

    private func result(of verdict: CachedVerdict) throws -> CheckResult {
        switch verdict {
        case .firstUse: return .firstUse
        case .match: return .match
        case .mismatch(let error): throw error
        }
    }

    /// 同一代次里同时来的几次连接共用一次读取。
    private func observe(
        _ target: ServerIdentityTarget,
        key: VerdictKey,
        fetcher: any ServerIdentityFetching,
        shared: Bool
    ) async throws -> ServerIdentityPinPolicy.Observation {
        if shared, let running = inFlight[key] { return try await running.task.value }
        let id = UUID()
        let task = Task { try await fetcher.fetchIdentity(for: target) }
        if shared { inFlight[key] = (id, task) }
        defer { if inFlight[key]?.id == id { inFlight[key] = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            if !shared { task.cancel() }
        }
    }

    private func learn(
        _ identity: String,
        family: String,
        strength: ServerIdentityPin.Strength,
        target: ServerIdentityTarget
    ) {
        store.learn(
            ServerIdentityPin(
                family: family,
                identity: identity,
                strength: strength,
                learnedAt: now(),
                learnedAddress: target.address
            ),
            for: target.sourceID
        )
    }

    private func finishBackgroundLearning(
        id: UUID,
        observation: ServerIdentityPinPolicy.Observation?,
        family: String,
        strength: ServerIdentityPin.Strength,
        target: ServerIdentityTarget
    ) {
        learningTasks[id] = nil
        guard case .identity(let identity)? = observation else { return }
        learn(identity, family: family, strength: strength, target: target)
    }

    private func forgetVerdicts(sourceID: String) {
        verdicts = verdicts.filter { $0.key.sourceID != sourceID }
        learningAttempted = learningAttempted.filter { $0.sourceID != sourceID }
    }
}
