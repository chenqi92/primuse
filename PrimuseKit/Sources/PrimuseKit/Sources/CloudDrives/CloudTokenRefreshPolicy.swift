import Foundation

/// Distinguishes retryable OAuth token-endpoint failures from credentials that
/// are definitively unusable. Callers must not delete or merge account data
/// merely because a provider is temporarily unavailable.
public enum CloudTokenRefreshFailureDisposition: Sendable {
    case transient
    case permanent
}

public enum CloudTokenRefreshPolicy {
    public static func disposition(
        statusCode: Int?,
        providerErrorCode: String? = nil
    ) -> CloudTokenRefreshFailureDisposition {
        let normalizedError = providerErrorCode?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let transientErrors: Set<String> = [
            "temporarily_unavailable", "server_error", "slow_down",
            "rate_limited", "rate_limit_exceeded", "too_many_requests",
        ]
        if let normalizedError, transientErrors.contains(normalizedError) {
            return .transient
        }

        if let statusCode,
           statusCode == 408 || statusCode == 425 || statusCode == 429 || (500...599).contains(statusCode) {
            return .transient
        }

        return .permanent
    }
}

public enum CloudPlaybackCredentialRecoveryPolicy {
    /// OAuth 云盘源在解析器内部已经尝试过一次 token 刷新;外层只有在刚拉下来的同步凭据
    /// 确实带来了新的 token 或 refreshToken(缺凭据时补上了可用凭据)时,才值得清会话重来一次。
    /// 拿着同一份已失效凭据再跑一遍只会重复打刷新接口、触发服务商频控并盖住真正的授权失效错误。
    public static func shouldPullSyncedCredentials(
        for error: StreamResolveError,
        sourceType: MusicSourceType
    ) -> Bool {
        guard sourceType.requiresOAuth else { return false }
        return error == .authFailed || error == .missingCredential
    }

    public static func shouldRetryAfterCredentialPull(
        for error: StreamResolveError,
        previous: SourceCredential?,
        refreshed: SourceCredential
    ) -> Bool {
        func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }
        let newToken = nonEmpty(refreshed.token)
        let newRefresh = nonEmpty(refreshed.refreshToken)
        guard newToken != nil || newRefresh != nil else { return false }
        switch error {
        case .missingCredential:
            return true
        case .authFailed:
            return newToken != nonEmpty(previous?.token) || newRefresh != nonEmpty(previous?.refreshToken)
        default:
            return false
        }
    }
}
