import Foundation

/// Google Drive 用自己的 Google Cloud 凭据连接(#585)。
///
/// 标准接入用 Primuse 自己的 OAuth 应用,只有 `drive.file`:在 Google 选择器里一个个挑文件,
/// 不能选文件夹。能读整个云端硬盘的权限属于 Google 的受限权限,要付费做年度安全评估,Primuse 的应用
/// 不申请。用户可以在自己的 Google Cloud 项目里建 OAuth 客户端,把它填进来:授权的是用户自己的应用、
/// 只给他自己的账号用,和别的网盘一样按文件夹选、递归扫描、分页取全。
///
/// 权限二选一:`drive` 能看也能改,歌词、封面、标签照常写回文件;`drive.readonly` 只读,写回被拒后
/// 只存在本机。两种都能列文件夹,选目录的方式不受影响。
///
/// 客户端分两类,按登录的设备选:
/// - iPhone、iPad 用 iOS 类型:没有密钥,授权码换令牌走 PKCE;回跳地址是客户端 ID 的反转写法,系统登录页
///   按这个 scheme 接住回跳,不需要预先登记。
/// - Mac 用「桌面应用」类型:回跳到本机回环地址上临时开的端口(Google 给桌面应用的做法,Mac 版登录走默认
///   浏览器,收不到没登记过的 scheme)。这类客户端换令牌、刷新都要带客户端密钥。
/// 令牌、客户端 ID 和密钥一起经钥匙串同步,哪台设备拿到都能刷新。
public enum GoogleDrivePersonalClientPolicy {
    /// 能看也能改整个云端硬盘:歌词、封面、标签可以写回文件。
    public static let readWriteScope = GoogleDrivePickerPolicy.legacyFullDriveScope
    /// 整个云端硬盘只读:写回会被拒,照常只存在本机。
    public static let readOnlyScope = GoogleDrivePickerPolicy.legacyReadOnlyDriveScope
    public static let clientIDSuffix = ".apps.googleusercontent.com"
    /// Google 控制台 iOS 客户端页面上「iOS 网址架构」的前缀,也就是客户端 ID 的反转写法。
    public static let reversedClientIDPrefix = "com.googleusercontent.apps."
    public static let redirectPath = ":/oauth2redirect"
    /// iOS 客户端要填的软件包 ID(指南里照抄给用户)。
    public static let iOSBundleID = "com.welape.yuanyin"

    public static func scopes(allowsWriting: Bool) -> [String] {
        [allowsWriting ? readWriteScope : readOnlyScope]
    }

    /// 用户粘贴进来的客户端 ID:去掉首尾空白,也认反转写法。不像 Google 的 OAuth 客户端 ID 时为 nil。
    public static func normalizedClientID(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix(reversedClientIDPrefix) {
            value = String(value.dropFirst(reversedClientIDPrefix.count)) + clientIDSuffix
        }
        guard value.lowercased().hasSuffix(clientIDSuffix) else { return nil }
        let head = String(value.dropLast(clientIDSuffix.count))
        let parts = head.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty, parts[0].unicodeScalars.allSatisfy(isASCIIDigit),
              !parts[1].isEmpty, parts[1].unicodeScalars.allSatisfy(isASCIIAlphanumeric) else { return nil }
        return head + clientIDSuffix
    }

    /// 桌面应用客户端的密钥:去掉首尾空白;空的、中间夹着空白或太长的都不收。
    public static func normalizedClientSecret(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 256,
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) else { return nil }
        return value
    }

    /// 客户端 ID 的反转写法,当作回跳地址的 scheme。
    public static func reversedClientID(for clientID: String) -> String? {
        normalizedClientID(clientID).map { reversedClientIDPrefix + $0.dropLast(clientIDSuffix.count) }
    }

    /// iOS 类型客户端的回跳地址。
    public static func redirectURI(for clientID: String) -> String? {
        reversedClientID(for: clientID).map { $0 + redirectPath }
    }

    /// 桌面应用客户端的回跳地址:本机回环地址加这次临时开的端口。
    public static func loopbackRedirectURI(port: UInt16) -> String {
        "http://127.0.0.1:\(port)"
    }

    /// 源上存的客户端 ID 是用户自己的(不是 App 内置的那个)。
    public static func isPersonalClient(_ clientID: String?, builtInClientID: String?) -> Bool {
        guard let clientID, let normalized = normalizedClientID(clientID) else { return false }
        let builtIn = builtInClientID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized != builtIn
    }

    /// 存着的客户端能不能在这类设备上登录:有密钥的是桌面应用客户端,只能 Mac 用;没有的是 iOS 客户端。
    /// 对不上时说明页留空,请用户填这类设备用的那个客户端。
    public static func canSignIn(withClientSecret secret: String?, onMac: Bool) -> Bool {
        let hasSecret = secret.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        return hasSecret == onMac
    }

    /// 授权回来、存下之前核对:令牌拿到了读整个云端硬盘的权限。授权页上可以取消勾选权限,
    /// 没勾就只是个读不到文件夹的令牌,不能当成连好了。
    public static func grantsFolderAccess(tokenExtra: [String: String]?) -> Bool {
        GoogleDrivePickerPolicy.grantedScope(forTokenExtra: tokenExtra) == .fullDrive
    }

    /// 令牌能改文件(授权时勾了写回)。说明页重新登录时按它预选开关。
    public static func grantsWriting(tokenExtra: [String: String]?) -> Bool {
        GoogleDrivePickerPolicy.scopeTokens(from: tokenExtra?[GoogleDrivePickerPolicy.oauthScopeExtraKey])
            .contains(readWriteScope)
    }

    /// Whether a Google Drive token is known to be read-only before attempting
    /// any upload, replacement, or deletion. Personal clients without the
    /// read-write `drive` scope, or any token explicitly carrying only
    /// `drive.readonly` (without `drive` or `drive.file`), must fail fast as
    /// read-only without downloading or uploading audio bytes.
    public static func isReadOnlyScope(
        storedAccessMode: GoogleDrivePickerPolicy.AccessMode?,
        tokenExtra: [String: String]?
    ) -> Bool {
        if storedAccessMode == .personalClient {
            return !grantsWriting(tokenExtra: tokenExtra)
        }
        let scopes = GoogleDrivePickerPolicy.scopeTokens(
            from: tokenExtra?[GoogleDrivePickerPolicy.oauthScopeExtraKey]
        )
        return scopes.contains(readOnlyScope)
            && !scopes.contains(readWriteScope)
            && !scopes.contains(GoogleDrivePickerPolicy.fileScope)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar)
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        isASCIIDigit(scalar) || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }
}

public extension MusicSource {
    /// 用自己的 Google Cloud 凭据连接的 Google Drive 源:按文件夹浏览、选目录。
    var usesGoogleDrivePersonalClient: Bool {
        type == .googleDrive && googleDriveAccessMode == .personalClient
    }

    /// 授权就是在 Google 选择器里挑文件。用自己的凭据的 Google Drive 源和别的网盘一样在站内选文件夹。
    var usesExternalFilePicker: Bool {
        type.usesExternalFilePicker && !usesGoogleDrivePersonalClient
    }
}
