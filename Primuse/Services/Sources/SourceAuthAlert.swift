import Foundation

/// 节流后台 connect() 的失败上报 — 多个并发预取/解码同时挂时, 不要让用户
/// 收到 N 个相同弹窗。每个 sourceID 默认 60s 内只发一次。
@MainActor
enum SourceAuthAlert {
    @TaskLocal nonisolated static var suppressesAlerts = false

    private static var lastReport: [String: Date] = [:]
    private static let throttle: TimeInterval = 60

    static func report(sourceID: String, message: String) {
        guard !suppressesAlerts else { return }
        let now = Date()
        if let last = lastReport[sourceID], now.timeIntervalSince(last) < throttle {
            return
        }
        lastReport[sourceID] = now
        NotificationCenter.default.post(
            name: .primuseSourceAuthFailed,
            object: nil,
            userInfo: ["sourceID": sourceID, "message": message]
        )
    }

    /// 用户成功重连后调用,解除节流让下次失败立刻能弹。
    static func clear(sourceID: String) {
        lastReport[sourceID] = nil
    }
}
