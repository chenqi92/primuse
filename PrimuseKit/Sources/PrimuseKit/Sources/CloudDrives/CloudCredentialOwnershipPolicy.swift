import Foundation

/// Apple TV 上一个网盘源的 OAuth 凭据从哪条链来。凭据包里是手机同步来的「共用链」;电视上登录过的源
/// 另有一条只属于这台电视的「自有链」,存在本机钥匙串里。
public enum CloudCredentialOwnershipPolicy {
    /// 把钥匙串里读到的 OAuth 字段叠到从凭据包得来的那份上:自有链以钥匙串为准(非空字段一律盖过去);
    /// 共用链维持原来的「凭据包优先、钥匙串只补空缺」。
    public static func overlaying(
        keychain: SourceCredential,
        onto base: SourceCredential,
        ownsChain: Bool
    ) -> SourceCredential {
        var result = base
        func apply(_ target: inout String?, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            if ownsChain || target?.isEmpty != false { target = value }
        }
        apply(&result.token, keychain.token)
        apply(&result.refreshToken, keychain.refreshToken)
        if ownsChain, let id = keychain.clientID, !id.isEmpty, id != base.clientID {
            // 电视用另一个客户端登录时，不能把同步来的应用密钥拼到新的 Client ID 上。
            result.clientID = id
            result.clientSecret = keychain.clientSecret
        } else {
            apply(&result.clientID, keychain.clientID)
            apply(&result.clientSecret, keychain.clientSecret)
        }
        for (key, value) in keychain.extra where !value.isEmpty && (ownsChain || result.extra[key] == nil) {
            result.extra[key] = value
        }
        return result
    }

    /// 自有链被拒之后,共用链值不值得再试:它得有令牌,而且和自有链不是同一对。
    public static func isDifferentChain(_ shared: SourceCredential, from owned: SourceCredential) -> Bool {
        func clean(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }
        let sharedToken = clean(shared.token)
        let sharedRefresh = clean(shared.refreshToken)
        guard sharedToken != nil || sharedRefresh != nil else { return false }
        return sharedRefresh != clean(owned.refreshToken) || sharedToken != clean(owned.token)
    }
}
