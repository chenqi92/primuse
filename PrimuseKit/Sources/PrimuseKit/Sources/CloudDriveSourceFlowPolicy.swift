import Foundation

/// 网盘（连接页是 `CloudDriveConnectionView` 的那十种）的添加与编辑走法：添加时点类型直接进连接页，
/// 草稿选完目录（Google Drive 选完文件）才落库；编辑时用和连接页同一个外壳的管理页。
public enum CloudDriveSourceFlowPolicy {
    public static func usesConnectionPage(for sourceType: MusicSourceType) -> Bool {
        sourceType.requiresOAuth
    }

    /// 新建时的默认名：服务名；同名已有就接「 2」「 3」……取第一个空着的。
    /// 和所有未删除的源比（不只同类），忽略大小写与首尾空白。
    public static func defaultName(base: String, existingNames: [String]) -> String {
        let name = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let taken = Set(existingNames.map(comparisonKey))
        guard !name.isEmpty, taken.contains(comparisonKey(name)) else { return name }
        var number = 2
        while taken.contains(comparisonKey("\(name) \(number)")) {
            number += 1
        }
        return "\(name) \(number)"
    }

    private static func comparisonKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 新建网盘源的草稿。和原来表单原样保存时 `saveSource()` 造出来的那份逐字段一样，只是自动连接一律开着。
    public static func draftSource(
        type: MusicSourceType,
        id: String = UUID().uuidString,
        name: String
    ) -> MusicSource {
        MusicSource(
            id: id,
            name: name,
            type: type,
            useSsl: type.defaultSSL,
            authType: type == .drime ? .apiKey : .oauth,
            autoConnect: true
        )
    }

    /// 管理页顶部的登录状态。只看钥匙串里有没有令牌，不联网核实。
    public enum SignInState: Equatable, Sendable {
        case signedIn(account: String?)
        case signedOut
    }

    /// `tokensPresent` 为 nil 表示钥匙串此刻读不出来：返回 nil，界面上什么都不写，不说「未登录」。
    public static func signInState(tokensPresent: Bool?, accountEmail: String?) -> SignInState? {
        guard let tokensPresent else { return nil }
        guard tokensPresent else { return .signedOut }
        let account = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .signedIn(account: account.isEmpty ? nil : account)
    }

    /// 管理页顶部名称下面那一行：类型名（和源名一样时省掉）· 登录状态。
    public static func headerDetail(sourceName: String, typeName: String, statusText: String?) -> String {
        var parts: [String] = []
        if comparisonKey(sourceName) != comparisonKey(typeName) {
            parts.append(typeName)
        }
        if let statusText, !statusText.isEmpty {
            parts.append(statusText)
        }
        return parts.joined(separator: " · ")
    }
}
