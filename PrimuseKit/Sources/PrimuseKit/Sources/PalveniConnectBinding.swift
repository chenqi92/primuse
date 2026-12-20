import Foundation

/// 经 Palveni Connect 访问一个音乐源:账号所在的控制端、节点,以及节点上的哪一个服务。
///
/// 它是源的一条额外线路,和 QuickConnect、FN Connect 一样不改源自己的地址。这里只存身份,不存端口:
/// 本机回环端口只在运行时存在,进程内稳定、跨启动可能变,由 `PalveniConnectPortProvider` 给出,再用
/// `MusicSource.resolvingPalveniConnect(port:)` 得到连接用的副本。`127.0.0.1:端口` 不写进任何持久化
/// 字段、缓存键、分享链接或投屏地址。
///
/// 编解码用合成的 `Codable`:以后的版本多出来的字段直接忽略;缺了必需的字段只丢掉这份绑定,音乐源照常
/// 读出来(`MusicSource.init(from:)` 用 `try?` 读它)。
public struct PalveniConnectBinding: Codable, Hashable, Sendable {
    /// 账号所在的控制端。
    public var controlURL: String
    public var nodeID: String
    /// 只用于展示。
    public var nodeName: String
    /// 节点上的服务,例如 "navidrome"。
    public var serviceID: String
    /// 只用于展示。
    public var serviceName: String
    /// 经隧道访问服务时用的协议:"http" 或 "https"。
    public var scheme: String
    /// https 服务校验证书用的原主机名(见 `MusicSource.alternateTLSValidationHostname`)。
    public var originalHost: String?

    public init(
        controlURL: String,
        nodeID: String,
        nodeName: String,
        serviceID: String,
        serviceName: String,
        scheme: String,
        originalHost: String? = nil
    ) {
        self.controlURL = controlURL
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.scheme = scheme
        self.originalHost = originalHost
    }
}

public extension PalveniConnectBinding {
    /// 解析好的副本连的地址:`ServiceEndpoint` 只监听 IPv4 回环。
    static let loopbackHost = "127.0.0.1"

    /// 这份绑定为什么建不了线路。
    enum ValidationIssue: Equatable, Sendable {
        case missingNodeID
        case missingServiceID
        /// 协议不是 http 或 https。
        case unsupportedScheme
    }

    var validationIssues: [ValidationIssue] {
        var issues: [ValidationIssue] = []
        if nodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.missingNodeID)
        }
        if serviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.missingServiceID)
        }
        if normalizedScheme == nil {
            issues.append(.unsupportedScheme)
        }
        return issues
    }

    /// 节点与服务的 ID 都不为空,协议是 http 或 https。
    var isUsable: Bool { validationIssues.isEmpty }

    /// 小写、去掉首尾空白的协议;不是 http 或 https 时为 nil。
    var normalizedScheme: String? {
        let value = scheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value == "http" || value == "https" ? value : nil
    }

    var usesTLS: Bool { normalizedScheme == "https" }

    /// 证书校验用的主机名:小写,不带协议、端口和末尾的点;写的不是主机名时为 nil。
    var tlsValidationHostname: String? {
        originalHost.flatMap(InsecureHTTPHostPolicy.normalizedHost)
    }

    /// 卡片与摘要里写的「节点/服务」;名字为空时退回 ID。
    var displayDescription: String {
        Self.displayText(nodeName, fallback: nodeID) + "/" + Self.displayText(serviceName, fallback: serviceID)
    }

    /// 计入 `MusicSourceScopeFingerprint` 的部分:换了控制端、节点、服务、协议或证书主机名,连到的就可能
    /// 是另一份内容。只用于展示的名字不算。
    var scopeIdentity: String {
        [
            controlURL.trimmingCharacters(in: .whitespacesAndNewlines),
            nodeID.trimmingCharacters(in: .whitespacesAndNewlines),
            serviceID.trimmingCharacters(in: .whitespacesAndNewlines),
            normalizedScheme ?? scheme,
            tlsValidationHostname ?? "",
        ].joined(separator: "\u{1F}")
    }

    private static func displayText(_ name: String, fallback: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }
}

/// 服务清单为 nil 时尚未取得节点列表。成功取得空列表则明确没有可用的隧道。
public struct PalveniConnectRouteAvailability: Equatable, Sendable {
    private let signedInServer: String?
    private let onlineServices: [String: Set<String>]?

    public init(signedInServer: String?, onlineServices: [String: Set<String>]?) {
        self.signedInServer = signedInServer
        self.onlineServices = onlineServices
    }

    public func mayReach(_ binding: PalveniConnectBinding?) -> Bool {
        guard let binding, let signedInServer,
              PalveniConnectServerAddress.isSameServer(binding.controlURL, signedInServer) else { return false }
        guard let onlineServices else { return true }
        let node = binding.nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let service = binding.serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        return onlineServices[node]?.contains(service) == true
    }
}

/// App 层实现:第一次请求某个绑定时开好本机回环端点,之后复用同一个。给出的端口只在本进程内有效,
/// 不能写盘。
public protocol PalveniConnectPortProvider: Sendable {
    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16
    /// 本机回环监听 socket 失效(例如 iOS 挂起后被内核 `sodefunct` 回收)时作废旧端口,下一次重绑新端口。
    func invalidateLoopbackPort(_ port: UInt16, for binding: PalveniConnectBinding) async
}

public extension PalveniConnectPortProvider {
    func invalidateLoopbackPort(_ port: UInt16, for binding: PalveniConnectBinding) async {}
}

/// 走 Palveni Connect 线路之前拿不到可用端口的原因。
public enum PalveniConnectRouteError: Error, Equatable, Sendable {
    /// 源没有能用的绑定,或者这种源走不了隧道(见 `MusicSource.supportsPalveniConnectRoute`)。
    case routeUnavailable
    /// 这个进程没有接上 `PalveniConnectPortProvider`。
    case portProviderMissing
    /// 给出的端口是 0。
    case invalidPort
    /// 这台设备没登录 Palveni Connect,或者绑定属于另一个控制端。
    case notSignedIn
}

public extension PalveniConnectRouteError {
    /// 隧道此刻根本走不了(见上面几种):路由器当作没有这条线路,不拿它的错误盖掉前面线路的错误。
    /// 隧道开了却连不上节点不算,那是这条线路自己的网络错误。
    static func isRouteUnavailable(_ error: any Error) -> Bool {
        error is PalveniConnectRouteError
    }
}
