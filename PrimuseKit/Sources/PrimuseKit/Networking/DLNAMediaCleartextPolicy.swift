import Foundation

/// DLNA 接收端无凭据外部媒体流的明文 HTTP 放行与重定向安全策略，以及明文 HTTP 授权弹窗的瞬态取消防抖规则。
public enum DLNAMediaCleartextPolicy {
    private static let forbiddenCredentialHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "cookie2",
    ]

    /// 判断 DLNA 接收端拉取投送媒体流时是否可免除交互式明文 HTTP 警告弹窗。
    ///
    /// 仅当满足以下全部条件时放行：
    /// 1. URL 不含 `user` / `password` 嵌入式凭据；
    /// 2. 请求头不携带任何认证或会话凭据（`Authorization` / `Cookie` 等）；
    /// 3. 若初始地址为公网地址，则当前请求（含重定向跳）不得落入本地网络、回环或私有/隧道网段，防止公网流通过 302 探测内网。
    public static func allowsUnpromptedCleartextMediaRequest(
        url: URL,
        headerNames: [String],
        initialWasPublicHost: Bool
    ) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host,
              !host.isEmpty else {
            return false
        }

        for header in headerNames where forbiddenCredentialHeaderNames.contains(header.lowercased()) {
            return false
        }

        if initialWasPublicHost {
            if InsecureHTTPHostPolicy.isLocalNetworkHost(host)
                || PrivateOverlayHostPolicy.isPrivateOrOverlayHost(host) {
                return false
            }
        }

        return true
    }
}

/// 明文 HTTP 确认弹窗在底层请求被取消（如控制点超时重试）时的防抖保留策略。
public enum InsecureHTTPPromptGracePolicy {
    /// 最后一个等待任务被取消后，已展示弹窗继续保留的默认宽限秒数。
    public static let defaultGraceDuration: TimeInterval = 15

    public enum CancellationDisposition: Equatable, Sendable {
        /// 仍有其他并发等待者，保持当前弹窗不变。
        case keepActiveWithRemainingWaiters
        /// 最后一个等待者已被取消，但弹窗已在前台展示：进入宽限期保留同一 `requestID`，供紧随其后的重试复用或等待用户点击。
        case holdPresentedForGracePeriod(TimeInterval)
        /// 未处于展示态或宽限期为 0：立即关闭。
        case dismissImmediately
    }

    public static func dispositionOnWaiterCancelled(
        remainingWaiterCount: Int,
        isCurrentlyPresented: Bool,
        graceDuration: TimeInterval = defaultGraceDuration
    ) -> CancellationDisposition {
        if remainingWaiterCount > 0 {
            return .keepActiveWithRemainingWaiters
        }
        if isCurrentlyPresented, graceDuration > 0 {
            return .holdPresentedForGracePeriod(graceDuration)
        }
        return .dismissImmediately
    }
}
