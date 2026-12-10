import Foundation

// Palveni Connect 线路:绑定存在源上(`MusicSource.palveniConnect`),候选和端口只在运行时出现。
// 顺序是内网地址 → 公网地址或厂商中转 → 另加的地址 → Palveni Connect:在家走内网,出门先用用户
// 自己配的公网线路,最后才走隧道。

public extension SourceConnectionCandidateKind {
    /// 能不能写进持久化的字段(`SourceConnectionConfiguration.selectedRoute`、
    /// `AddSourceDraft.AddressRow.savedRoute`)。旧版本对这个枚举严格解码,读到不认识的值会把整个音乐源
    /// 丢掉,iCloud 同步里也会被悄悄跳过;所以 Palveni Connect 只在运行时出现,也不能固定成唯一线路。
    var isPersistable: Bool {
        switch self {
        case .localAddress, .publicAddress, .vendorRemote, .alternative: return true
        case .palveniConnect: return false
        }
    }

    /// 写盘用的值:不能持久化的线路记成「自动」(nil)。
    var persistableRoute: SourceConnectionCandidateKind? {
        isPersistable ? self : nil
    }

    /// TCP 预探测说明不了这条线路通不通:厂商中转要先谈好中转;Palveni Connect 监听在本机回环上,
    /// 一连就通。这两种线路跳过预探测,由连接本身判断(Palveni Connect 先 `warmUp()`)。
    var skipsTCPReachabilityProbe: Bool {
        switch self {
        case .vendorRemote, .palveniConnect: return true
        case .localAddress, .publicAddress, .alternative: return false
        }
    }
}

public extension SourceConnectionConfiguration {
    /// 手动选定的线路。Palveni Connect 经独立的 `selectsPalveniConnect` 布尔键存盘，
    /// 旧字段 `selectedRoute` 始终只写旧版认识的枚举值，保证旧版本不会丢弃整个音乐源。
    var selectedRoute: SourceConnectionCandidateKind? {
        get { selectsPalveniConnect ? .palveniConnect : persistedSelectedRoute }
        set {
            if newValue == .palveniConnect {
                selectsPalveniConnect = true
                persistedSelectedRoute = nil
            } else {
                selectsPalveniConnect = false
                persistedSelectedRoute = newValue?.persistableRoute
            }
        }
    }
}

public extension MusicSource {
    /// 这个源能不能走 Palveni Connect。隧道只转发一个端口:FTP 的被动数据连接、NFSv3 的 portmapper
    /// 与 mountd 都要另开端口,第一期不支持;NFS 走隧道时固定用 v4(见 `resolvingPalveniConnect(port:)`)。
    var supportsPalveniConnectRoute: Bool {
        guard type.supportsAdaptiveConnections else { return false }
        switch type {
        case .ftp: return false
        case .nfs: return nfsVersion != .v3
        default: return true
        }
    }

    /// 能用来建线路的绑定:这种源走得了隧道,绑定本身也完整。
    var usablePalveniConnectBinding: PalveniConnectBinding? {
        guard let binding = palveniConnect, supportsPalveniConnectRoute, binding.isUsable else { return nil }
        return binding
    }

    /// 端口解析好之后连接用的副本:地址换成本机回环和这个端口,`useSsl` 跟着绑定的协议走,证书按绑定里的
    /// `originalHost` 校验(`alternateTLSValidationHostname`)。多线路配置、绑定和其余字段原样保留,
    /// 连接器和流解析不用改就能用。这份副本只在运行时用,不能存回去。
    ///
    /// 没有能用的绑定、这种源走不了隧道,或端口为 0 时返回 nil。
    func resolvingPalveniConnect(port: UInt16) -> MusicSource? {
        guard port > 0, let binding = usablePalveniConnectBinding else { return nil }
        let loopback = SourceConnectionEndpoint(
            host: PalveniConnectBinding.loopbackHost,
            port: Int(port),
            useSsl: binding.usesTLS,
            pathPrefix: palveniConnectPathPrefix
        )
        // 借直连线路那一套投影(主机、端口、协议、路径前缀,群晖与飞牛切回地址直连),不另抄一份。
        var resolved = applyingConnectionCandidate(
            SourceConnectionCandidate(kind: .localAddress, endpoint: loopback)
        )
        // 自动模式先试 v3,要经 portmapper(111)和 mountd;回环上的 111 是本机自己的服务,不是隧道。
        if type == .nfs { resolved.nfsVersion = .v4 }
        return resolved
    }

    /// 路由器用的入口:Palveni Connect 候选先向 `ports` 要端口再投影,其余候选同
    /// `applyingConnectionCandidate(_:)`。可能遇到 `.palveniConnect` 的路由器都该改用它。
    /// - Throws: `PalveniConnectRouteError`,或 `ports` 自己的错误。
    func routedSource(
        for candidate: SourceConnectionCandidate,
        palveniConnectPorts ports: (any PalveniConnectPortProvider)?
    ) async throws -> MusicSource {
        guard candidate.kind == .palveniConnect else { return applyingConnectionCandidate(candidate) }
        guard let binding = usablePalveniConnectBinding else { throw PalveniConnectRouteError.routeUnavailable }
        guard let ports else { throw PalveniConnectRouteError.portProviderMissing }
        let port = try await ports.loopbackPort(for: binding)
        guard let resolved = resolvingPalveniConnect(port: port) else { throw PalveniConnectRouteError.invalidPort }
        return resolved
    }
}

public extension MusicSource {
    /// 连接要按线路走(各个路由器据此决定建不建多线路的那一套):存了多线路配置,或者只存了主机地址的
    /// 老格式源加了能用的隧道绑定 —— 它的线路是「那个地址 + 隧道」。
    var usesConnectionRoutes: Bool {
        connectionConfiguration != nil || usablePalveniConnectBinding != nil
    }

    /// 播放、转码要不要留在连接器里:有不止一条线路可走,或者有一条只能经连接器走的隧道。这时不能把
    /// 某一条线路的地址直接交给播放器 —— 换线路就断,隧道的地址还只在本进程里有效。
    /// 只存了主机地址的老格式源(没有多线路配置)加了绑定也算:它的线路是「那个地址 + 隧道」。
    var routesThroughConnector: Bool {
        guard usesConnectionRoutes else { return false }
        let candidates = connectionCandidates
        return candidates.count > 1 || candidates.contains { $0.kind == .palveniConnect }
    }

    /// 走这条线路时证书要不要借别的主机名校验。隧道按绑定的协议算:经隧道用 https 时总要借
    /// (连的是本机回环,证书是服务自己的)。
    func routeUsesAlternateTLSIdentity(_ candidate: SourceConnectionCandidate) -> Bool {
        guard candidate.kind == .palveniConnect else {
            return applyingConnectionCandidate(candidate).alternateTLSValidationHostname != nil
        }
        return usablePalveniConnectBinding?.usesTLS ?? false
    }
}

extension MusicSource {
    /// 运行时的 Palveni Connect 候选,排在所有已存线路之后。它没有端点:端口要等
    /// `PalveniConnectPortProvider` 给出,所以和厂商中转一样不做 TCP 探测,也不能拿来证明源连不上。
    var palveniConnectCandidate: SourceConnectionCandidate? {
        usablePalveniConnectBinding == nil ? nil : SourceConnectionCandidate(kind: .palveniConnect)
    }

    /// `applyingConnectionCandidate(_:)` 遇到 Palveni Connect 候选时走这里。候选带着已解析的本机回环端点时
    /// 与 `resolvingPalveniConnect(port:)` 相同;否则清空主机,哪儿也连不上 —— 不能悄悄落到源的其他地址上,
    /// 更不能连到本机回环上随便哪个端口。
    func projectingPalveniConnect(_ candidate: SourceConnectionCandidate) -> MusicSource {
        if let endpoint = candidate.endpoint?.normalized,
           endpoint.host == PalveniConnectBinding.loopbackHost,
           let port = UInt16(exactly: endpoint.port),
           let resolved = resolvingPalveniConnect(port: port) {
            return resolved
        }
        var unresolved = self
        unresolved.host = nil
        if type.usesSynologyConnectionMode { unresolved.synologyConnectionMode = .address }
        if type == .fnMusic { unresolved.fnMusicConnectionMode = .address }
        return unresolved
    }

    /// 解析到本机回环的副本按绑定里的原主机名校验证书:隧道那头还是服务自己的那张证书。
    var palveniConnectTLSValidationHostname: String? {
        guard useSsl,
              let binding = usablePalveniConnectBinding,
              binding.usesTLS,
              host.flatMap(InsecureHTTPHostPolicy.normalizedHost) == PalveniConnectBinding.loopbackHost else {
            return nil
        }
        return binding.tlsValidationHostname
    }

    /// `connectionSummary` 里这条线路的写法:「Palveni Connect 节点/服务」。
    var palveniConnectSummary: String? {
        guard let binding = palveniConnect else { return nil }
        return "\(PMString("source_connection_palveni_connect")) \(binding.displayDescription)"
    }

    /// 隧道在节点那一侧连服务,和内网访问一样:路径前缀取内网地址的;没有内网地址时依次退到公网地址、
    /// 另加的第一条(与 `MusicSourceScopeFingerprint` 取内容根的顺序相同)。
    private var palveniConnectPathPrefix: String? {
        guard type.supportsEndpointPathPrefix,
              let configuration = effectiveConnectionConfiguration else { return nil }
        let endpoint = configuration.localEndpoint ?? configuration.publicEndpoint
            ?? configuration.additionalEndpoints.first?.endpoint
        return endpoint?.normalized.pathPrefix
    }
}
