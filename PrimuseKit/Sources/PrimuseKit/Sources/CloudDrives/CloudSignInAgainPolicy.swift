import Foundation

/// Apple TV 上已有网盘源「重新登录」走哪条路。
public enum CloudSignInAgainMethod: Equatable, Sendable {
    /// 由手机上的 Primuse 代为登录(Google Drive)。
    case companion
    /// 115 网盘:可选填 Refresh Token 直接换发,或用(内置 / 已存 / 手填的)App ID 扫码登录。
    case pan115
    /// 扫码 / 设备码,client 现成(内置的,或这个源已有的)。
    case deviceCode
    /// 没有内置 client 也没存过的(阿里云盘):先填开放平台的 client,再扫码。
    case clientThenDeviceCode
    /// Drime:填 API 令牌。
    case apiToken
    /// 123 云盘(没有内置 client 时):填 client 凭据直接换令牌。
    case clientCredentials
}

public enum CloudSignInAgainPolicy {
    /// 返回 nil 表示这种源在电视上不需要、也没法重新登录(例如用内置 client 换令牌的 123 云盘)。
    public static func method(
        for type: MusicSourceType,
        usesCompanion: Bool,
        usesDeviceCode: Bool,
        hasBuiltInClient: Bool,
        hasStoredClient: Bool
    ) -> CloudSignInAgainMethod? {
        if usesCompanion { return .companion }
        if type == .pan115 { return .pan115 }
        if type == .drime { return .apiToken }
        if usesDeviceCode {
            return hasBuiltInClient || hasStoredClient ? .deviceCode : .clientThenDeviceCode
        }
        if type == .pan123 { return hasBuiltInClient ? nil : .clientCredentials }
        return nil
    }
}

/// Apple TV 上判定一个云盘源当前手里有没有可用来取访问令牌的凭据。
///
/// 115 用 `refresh_token` 刷新不需要 `client_id` / `client_secret`(手机端用 Refresh Token
/// 登录时也不会存 `client_id`);内置开发者密钥的云盘同样不必在凭据包里逐源重复存 `client_id`。
public enum TVCloudCredentialUsabilityPolicy {
    public static func isUsable(
        type: MusicSourceType,
        credential: SourceCredential,
        hasBuiltInClient: Bool,
        hasBuiltInSecret: Bool = false
    ) -> Bool {
        func hasText(_ value: String?) -> Bool {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !trimmed.isEmpty
        }

        if hasText(credential.token) { return true }
        switch type {
        case .drime:
            return false
        case .pan123:
            let hasID = hasText(credential.clientID) || hasBuiltInClient
            let hasSecret = hasText(credential.clientSecret) || hasBuiltInSecret
            return hasID && hasSecret
        case .pan115:
            return hasText(credential.refreshToken)
        default:
            guard type.requiresOAuth else { return false }
            return hasText(credential.refreshToken) && (hasText(credential.clientID) || hasBuiltInClient)
        }
    }
}

/// Apple TV 云盘表单与重新登录页的字段校验规则(与手机端 `CloudDriveConnectionView` 对齐)。
public enum TVPan115AuthFormPolicy {
    public enum Method: Hashable, Sendable {
        case refreshToken
        case qrCode
    }

    /// 编辑已有 115 源时默认停在 Refresh Token 页签:留空可直接保存源名和 iCloud 同步开关,不强迫重扫二维码;
    /// 新增源或重新登录时,若有内置 / 已存 App ID 则默认扫码,否则默认填 Refresh Token。
    public static func preferredMethod(
        chosen: Method?,
        isEditingSource: Bool,
        hasClientID: Bool
    ) -> Method {
        if let chosen { return chosen }
        if isEditingSource { return .refreshToken }
        return hasClientID ? .qrCode : .refreshToken
    }

    public static func canSubmit(
        method: Method,
        isEditingSource: Bool,
        refreshToken: String,
        appID: String,
        hasBuiltInClient: Bool
    ) -> Bool {
        switch method {
        case .refreshToken:
            if isEditingSource { return true }
            return !refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .qrCode:
            return hasBuiltInClient || !appID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 自定义开放平台 client 表单是否必须填 `client_secret`。123 云盘直换令牌需要;
    /// 设备码/扫码云盘沿用 `CloudDeviceAuthSupport.requiresClientSecret`(115、pCloud、OneDrive 等不需要)。
    public static func requiresClientSecret(for type: MusicSourceType) -> Bool {
        type == .pan123 || CloudDeviceAuthSupport.requiresClientSecret(type)
    }
}
