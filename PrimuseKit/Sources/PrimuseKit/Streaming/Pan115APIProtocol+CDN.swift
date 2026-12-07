import Foundation

public extension Pan115APIProtocol {
    /// 同账号并发读取 115 CDN 直链(扫描读 CUE、回填读标签、封面与播放预读共用)的节奏:
    /// 多路无间隔打 `*.115cdn.net` 会触发边缘节点连续回 HTTP 403。
    static let cdnMinimumRequestInterval: TimeInterval = 0.15
    static let cdnMaximumConcurrentRequests = 2

    static func isCDNHost(_ host: String?) -> Bool {
        guard let lower = host?.lowercased(), !lower.isEmpty else { return false }
        return lower == "115cdn.net"
            || lower.hasSuffix(".115cdn.net")
            || lower == "115cdn.com"
            || lower.hasSuffix(".115cdn.com")
    }
}
