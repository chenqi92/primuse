import Foundation

/// 首次信任加之后每次核对的判定表。纯函数，不读存储、不发请求。
///
/// | 线路 | 钉住的身份 | 这次读到的 | 结果 |
/// | --- | --- | --- | --- |
/// | 公网、回环、覆盖网，或传输本身认证服务器 | 任意 | 不读 | 不核对 |
/// | 私网明文（或不认证服务器的 TLS） | 没有 | 任意 | 首次：放行，登录成功后记下 |
/// | 同上 | X | X | 一致：放行 |
/// | 同上 | X | Y | 对不上：不发凭据，换下一条线路 |
/// | 同上 | X | 应答了但给不出身份 | 对不上（之前那台一定给得出） |
/// | 同上 | 任意 | 连不上、超时、5xx | 不下结论：按传输失败处理 |
public enum ServerIdentityPinPolicy {
    /// 一次免登录读取的结果。连不上不在这里：那是传输失败，由调用方按原样抛出。
    public enum Observation: Sendable, Equatable {
        case identity(String)
        /// 对面应答了，但没有这个接口或这个字段：不是会给出身份的那种服务。
        case absent
    }

    public enum Verdict: Sendable, Equatable {
        /// 还没钉过：放行；登录成功后把 `learnable` 记下来（读不到时为 nil，下次再学）。
        case firstUse(learnable: String?)
        case match
        case mismatch(observed: String?, pinned: String)
    }

    /// 这条线路发凭据之前要不要先核对。
    public static func requiresCheck(
        scope: ServerIdentityAddressPolicy.Scope,
        transportAuthenticatesServer: Bool
    ) -> Bool {
        scope == .privateNetwork && !transportAuthenticatesServer
    }

    /// 在这条线路上登录成功后，能以多大把握记下身份。
    public static func learningStrength(
        scope: ServerIdentityAddressPolicy.Scope,
        transportAuthenticatesServer: Bool
    ) -> ServerIdentityPin.Strength {
        if transportAuthenticatesServer || scope == .overlay { return .authenticatedTransport }
        return .firstUse
    }

    public static func verdict(pinned: ServerIdentityPin?, observation: Observation) -> Verdict {
        guard let pinned else {
            if case .identity(let value) = observation { return .firstUse(learnable: value) }
            return .firstUse(learnable: nil)
        }
        switch observation {
        case .identity(let value) where value == pinned.identity:
            return .match
        case .identity(let value):
            return .mismatch(observed: value, pinned: pinned.identity)
        case .absent:
            return .mismatch(observed: nil, pinned: pinned.identity)
        }
    }

    /// 新学到的身份要不要替换现有的钉。返回 nil 表示保持不变。
    ///
    /// - 同一个身份：把握只升不降。
    /// - 不同的身份：更强的替换更弱的；两次都在认证服务器的线路上看到时，后一次替换前一次
    ///   （服务器重装后在 HTTPS 线路上看到的新身份）。用户明确信任过的只被下一次明确信任替换。
    public static func pinAfterLearning(existing: ServerIdentityPin?, learned: ServerIdentityPin) -> ServerIdentityPin? {
        guard let existing, existing.family == learned.family else { return learned }
        if existing.identity == learned.identity {
            return learned.strength > existing.strength ? learned : nil
        }
        if learned.strength > existing.strength { return learned }
        if learned.strength == existing.strength, learned.strength != .firstUse { return learned }
        return nil
    }

    /// 同一个地址又读到同一个冒充者时，沿用上次的记录（包括用户选过的「保持不连接」）；
    /// 换了一个身份就是新的一条。
    public static func isSameEncounter(_ notice: ServerIdentityNotice, address: String, observed: String?) -> Bool {
        notice.address == address && notice.observedIdentity == observed
    }

    /// 只把用户需要处理的摆出来：选过「保持不连接」的不再提示。
    public static func shouldSurface(_ notice: ServerIdentityNotice) -> Bool {
        !notice.keepsNotConnecting
    }

    /// 一个源最多留几条记录。冒充者换来换去时只留最近的。
    public static let maximumNoticesPerSource = 8
}
