import Foundation
import Network

/// 开着的隧道走的是哪条路:线路标签、设置页里写「直连」还是「中转」。
public enum PalveniConnectPathStatus: Equatable, Sendable {
    case direct
    case relayed
    /// 只打通了中转、账号又没有数据中转额度:节点不肯经中转传数据(`direct_path_required`),
    /// 正在等直连打通。这不是故障,写「正在尝试直连」。
    case waitingForDirect
    /// 隧道开着,还没定下走哪条路。
    case negotiating

    /// - Parameters:
    ///   - isRelay: 隧道当前的路:true 中转、false 直连、nil 还没定;
    ///   - relayAllowed: 这条隧道能不能经中转传数据(`ServiceEndpoint.relayAllowed()`)。
    ///   - tunnelOpen: 隧道开着没有;没开时没有可说的,返回 nil。
    public static func resolve(tunnelOpen: Bool, isRelay: Bool?, relayAllowed: Bool?) -> PalveniConnectPathStatus? {
        guard tunnelOpen else { return nil }
        switch isRelay {
        case false?: return .direct
        case true?: return relayAllowed == false ? .waitingForDirect : .relayed
        case nil: return .negotiating
        }
    }

    public var localizationKey: String {
        switch self {
        case .direct: "palveni_connect_path_direct"
        case .relayed: "palveni_connect_path_relayed"
        case .waitingForDirect: "palveni_connect_path_waiting_direct"
        case .negotiating: "palveni_connect_path_negotiating"
        }
    }

    public var systemImage: String {
        switch self {
        case .direct: "arrow.left.arrow.right"
        case .relayed: "arrow.triangle.branch"
        case .waitingForDirect, .negotiating: "hourglass"
        }
    }
}

/// Palveni Connect 报的错,按路由器要的样子归类(App 层把 `ConnectError` 逐个对应过来)。
public enum PalveniConnectFailure: Equatable, Sendable {
    /// 没登录或者会话过期。
    case signedOut
    /// 节点或服务不在了(被删、取消了共享)。
    case notFound
    case forbidden
    /// 节点拒绝:`code` 是协议里的拒绝码,例如 `direct_path_required`、`service_not_granted`、`not_certified`。
    case refused(code: String)
    case network
    case timeout
    case invalid
    case server(status: Int)

    public static let directPathRequiredCode = "direct_path_required"
    public static let targetUnreachableCode = "target_unreachable"
    public static let unknownServiceCode = "unknown_service"
    public static let refusalCodeUserInfoKey = "PalveniConnectRefusalCode"
    public static let tunnelErrorUserInfoKey = "PalveniConnectTunnelError"

    /// 节点已经连上,是节点那一侧连目标音乐源服务时被拒或没响应:应该检查服务本身、目标地址和 HTTPS,
    /// 而不是让用户去检查手机登没登录、节点在不在线。
    public var isTargetServiceUnreachable: Bool {
        if case .refused(let code) = self {
            return code == Self.targetUnreachableCode
        }
        return false
    }

    /// 路由器看到的错误码。开隧道失败都算网络错误:能换下一条线路,也能算进「源连不上」。
    /// 没登录不在这里(路由器当作没有这条线路,见 `PalveniConnectRouteError.notSignedIn`)。
    public var urlErrorCode: URLError.Code {
        switch self {
        case .timeout: .timedOut
        case .refused(let code) where code == Self.directPathRequiredCode: .timedOut
        default: .cannotConnectToHost
        }
    }

    /// 给用户看的说明(App 的 Localizable.strings)。
    public var messageKey: String {
        switch self {
        case .signedOut: "palveni_connect_error_signed_out"
        case .notFound: "palveni_connect_error_not_found"
        case .forbidden: "palveni_connect_error_forbidden"
        case .refused(let code):
            switch code {
            // 等过直连还是没打通才会报到这里(正在等的那一段是线路状态 `waitingForDirect`)。
            case Self.directPathRequiredCode: "palveni_connect_error_direct_unavailable"
            case Self.targetUnreachableCode: "palveni_connect_error_target_unreachable"
            case Self.unknownServiceCode: "palveni_connect_error_not_found"
            case "service_not_granted": "palveni_connect_error_service_not_granted"
            case "not_certified": "palveni_connect_error_not_certified"
            default: "palveni_connect_error_refused"
            }
        case .network: "palveni_connect_error_network"
        case .timeout: "palveni_connect_error_timeout"
        case .invalid: "palveni_connect_error_invalid"
        case .server: "palveni_connect_error_server"
        }
    }
}

public enum PalveniConnectEndpointWarmUpPolicy {
    /// 手动发起的连接检查(`retryingDirectPath == true`)每次都要重跑 `warmUp`:进程里之前预热或连通过,
    /// 不能证明节点后面的音乐源服务此刻还活着。日常请求只在该端点还没验过时验一次。
    public static func shouldWarmUp(isWarmedUp: Bool, retryingDirectPath: Bool) -> Bool {
        retryingDirectPath || !isWarmedUp
    }
}

/// 识别本机回环转发端口自身的监听 socket 已死(`127.0.0.1:<port>` 在 `lo0` 握手阶段直接返回 `ECONNREFUSED`),
/// 例如 iOS / tvOS 后台挂起期间内核回收了监听 socket。
///
/// 节点或上游目标服务在 `accept()` 之后断开只会表现为 `networkConnectionLost` (`-1005`),不会在回环握手阶段报
/// `cannotConnectToHost` (`-1004` / `ECONNREFUSED`)。开隧道阶段包装出来的 `ConnectError` 以及重定向到外部主机的
/// 连接失败都排除在外,避免误杀正常监听。
public enum PalveniConnectLoopbackFailurePolicy {
    public static func isDeadLoopbackListener(_ error: any Error) -> Bool {
        guard !OperationCancellationPolicy.isCancellation(error) else { return false }
        return classify(error, depth: 0)
    }

    private static func classify(_ error: any Error, depth: Int) -> Bool {
        guard depth < 8 else { return false }
        if let networkError = error as? NWError {
            if case .posix(let code) = networkError { return code == .ECONNREFUSED }
            return false
        }
        let nsError = error as NSError
        if nsError.userInfo[PalveniConnectFailure.tunnelErrorUserInfoKey] as? Bool == true
            || nsError.userInfo[PalveniConnectFailure.refusalCodeUserInfoKey] != nil {
            return false
        }
        if let url = failingURL(from: nsError), let host = url.host, !host.isEmpty, !isLoopbackHost(host) {
            return false
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(ECONNREFUSED)
        }
        if nsError.domain == NSURLErrorDomain, nsError.code == URLError.Code.cannotConnectToHost.rawValue {
            if let streamDomain = nsError.userInfo["_kCFStreamErrorDomainKey"] as? Int,
               let streamCode = nsError.userInfo["_kCFStreamErrorCodeKey"] as? Int,
               streamDomain == 1 {
                return streamCode == Int(ECONNREFUSED)
            }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
                let underlyingNS = underlying as NSError
                if let streamDomain = underlyingNS.userInfo["_kCFStreamErrorDomainKey"] as? Int,
                   let streamCode = underlyingNS.userInfo["_kCFStreamErrorCodeKey"] as? Int,
                   streamDomain == 1 {
                    return streamCode == Int(ECONNREFUSED)
                }
                return classify(underlying, depth: depth + 1)
            }
            return true
        }
        if nsError.domain == "kCFErrorDomainCFNetwork", nsError.code == URLError.Code.cannotConnectToHost.rawValue {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return classify(underlying, depth: depth + 1)
        }
        return false
    }

    private static func failingURL(from nsError: NSError) -> URL? {
        if let url = nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL { return url }
        if let text = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String { return URL(string: text) }
        return nil
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        switch host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased() {
        case "127.0.0.1", "localhost", "::1": return true
        default: return false
        }
    }
}

/// 退到后台多久之后关掉隧道。端点留着,下一次连接自己重开隧道。
///
/// 放着歌的时候不关:歌可能正经隧道传过来。iOS 和 tvOS 退到后台没多久就会挂起进程,只能在后台
/// 那一小段时间里关;macOS 不挂起,多等一会儿再关。
public enum PalveniConnectTunnelIdlePolicy {
    public static let suspendingPlatformGrace: TimeInterval = 20
    public static let desktopGrace: TimeInterval = 5 * 60

    public static func shouldCloseTunnels(
        backgroundedAt: Date?,
        now: Date,
        grace: TimeInterval,
        isPlaybackActive: Bool
    ) -> Bool {
        guard let backgroundedAt, !isPlaybackActive else { return false }
        return now.timeIntervalSince(backgroundedAt) >= grace
    }
}
