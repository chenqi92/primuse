import Foundation

/// Apple TV 上已有网盘源「重新登录」走哪条路。
public enum CloudSignInAgainMethod: Equatable, Sendable {
    /// 由手机上的 Primuse 代为登录(Google Drive)。
    case companion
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
        if type == .drime { return .apiToken }
        if usesDeviceCode {
            return hasBuiltInClient || hasStoredClient ? .deviceCode : .clientThenDeviceCode
        }
        if type == .pan123 { return hasBuiltInClient ? nil : .clientCredentials }
        return nil
    }
}
