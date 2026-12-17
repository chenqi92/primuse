import Foundation

/// Apple TV 上已有网盘源「重新登录」走哪条路。
public enum CloudSignInAgainMethod: Equatable, Sendable {
    /// 由手机上的 Primuse 代为登录(Google Drive)。
    case companion
    /// 115 网盘:可选填 Refresh Token 直接换发,或用(内置 / 已存 / 手填的)App ID 扫码登录。
    case pan115
    /// 阿里云盘即使已有客户端凭据，也保留手动导入的选择。
    case aliyunDrive
    /// 扫码 / 设备码,client 现成(内置的,或这个源已有的)。
    case deviceCode
    /// 没有内置 client 也没存过的:先填开放平台的 client,再扫码。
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
        if type == .aliyunDrive { return .aliyunDrive }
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

/// iOS 与 macOS 上已有云盘源主动「重新登录」及认证失败恢复的统一策略。
public enum CloudReauthorizationPolicy {
    public enum PostAuthorizationAction: Equatable, Sendable {
        /// 首次连接或管理目录时进入目录浏览器。
        case browseDirectories
        /// 已有源主动重新授权后直接关闭，不再强行回到目录选择器。
        case dismiss
    }

    public enum AuthAlertRecoveryTarget: Equatable, Sendable {
        case synologyRecovery
        case cloudReauthorization
        case editSource
    }

    /// 所有使用 OAuth / 令牌鉴权的云盘源（含 115、Drime）在 iOS/macOS 上都支持原地重新授权。
    public static func supportsManualReauthorization(for type: MusicSourceType) -> Bool {
        type.requiresOAuth
    }

    /// OAuth 授权界面何时同时展示「使用已登录账号」与「登录其他账号」双按钮：
    /// 已有同平台多源，或正在对已有源主动重新授权（便于在单源场景下换号或摆脱浏览器缓存会话）。
    public static func showsAccountChoice(
        hasAnotherSourceOfSameProvider: Bool,
        isReauthorizing: Bool
    ) -> Bool {
        hasAnotherSourceOfSameProvider || isReauthorizing
    }

    /// 授权落盘并刷新连接器后的下一步动作。
    public static func postAuthorizationAction(
        isReauthorizing: Bool,
        usesExternalFilePicker: Bool
    ) -> PostAuthorizationAction {
        if usesExternalFilePicker || isReauthorizing {
            return .dismiss
        }
        return .browseDirectories
    }

    /// 全局认证失败弹窗点击「重新输入 / 重新登录」后应该打开的恢复页面。
    public static func authAlertRecoveryTarget(for type: MusicSourceType) -> AuthAlertRecoveryTarget {
        if type.usesSynologyConnectionMode { return .synologyRecovery }
        if type.requiresOAuth { return .cloudReauthorization }
        return .editSource
    }
}

/// 编辑自定义开放平台 OAuth 凭据（如无内置密钥的阿里云盘）时的保存决策：
/// 留空 `client_secret` 时保留同 `client_id` 已保存的密钥，避免改名等无关编辑误清空 Keychain。
public enum CloudAppCredentialsEditPolicy {
    public enum ExistingCredentials: Equatable, Sendable {
        case found(clientID: String, clientSecret: String?)
        case notFound
        case unavailable
    }

    public enum Resolution: Equatable, Sendable {
        case keepExisting
        case save(clientID: String, clientSecret: String?)
        case delete
        case abortUnavailable
    }

    public static func needsExistingLookup(
        isEditing: Bool,
        enteredClientID: String,
        enteredClientSecret: String
    ) -> Bool {
        guard isEditing else { return false }
        let clientID = enteredClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = enteredClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        return !clientID.isEmpty && secret.isEmpty
    }

    public static func hasUnsavedChanges(
        savedClientID: String?,
        enteredClientID: String,
        enteredClientSecret: String
    ) -> Bool {
        let saved = (savedClientID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let entered = enteredClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = enteredClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        return entered != saved || !secret.isEmpty
    }

    public static func resolve(
        isEditing: Bool,
        enteredClientID: String,
        enteredClientSecret: String,
        existing: ExistingCredentials
    ) -> Resolution {
        let clientID = enteredClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = enteredClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else { return .delete }
        if !secret.isEmpty {
            return .save(clientID: clientID, clientSecret: secret)
        }
        guard isEditing else {
            return .save(clientID: clientID, clientSecret: nil)
        }
        switch existing {
        case .found(let existingID, _):
            if existingID.trimmingCharacters(in: .whitespacesAndNewlines) == clientID {
                return .keepExisting
            }
            return .save(clientID: clientID, clientSecret: nil)
        case .notFound:
            return .save(clientID: clientID, clientSecret: nil)
        case .unavailable:
            return .abortUnavailable
        }
    }
}
