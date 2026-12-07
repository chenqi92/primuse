import Foundation

/// 刷新令牌被服务端判定作废、本机钥匙串里也没有别处换过的那一对时,去「同步来的那一份」里取:
/// iPhone / Mac 读 iCloud 凭据包里这个源的条目,Apple TV 读本机的凭据包副本。
public enum CloudTokenSyncedFallbackPolicy {
    public enum Action: Equatable, Sendable {
        /// 没有可用的(没有、或就是刚被拒的那个 refresh_token),照旧报失效。
        case none
        /// 同步来的 access token 和被拒的不同:直接用这一对,不再消耗一次 refresh_token,
        /// 免得把另一台设备手里的那份也作废。过期了下一次请求会被拒,再按这一对的 refresh_token 刷新。
        case adopt
        /// 只有不同的 refresh_token:拿它再换一次。
        case refresh
    }

    public static func action(
        rejectedAccessToken: String?,
        rejectedRefreshToken: String?,
        syncedAccessToken: String?,
        syncedRefreshToken: String?
    ) -> Action {
        func clean(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }
        guard let syncedRefresh = clean(syncedRefreshToken),
              syncedRefresh != clean(rejectedRefreshToken) else { return .none }
        if let syncedAccess = clean(syncedAccessToken), syncedAccess != clean(rejectedAccessToken) {
            return .adopt
        }
        return .refresh
    }
}
