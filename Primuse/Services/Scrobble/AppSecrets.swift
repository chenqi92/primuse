import Foundation

/// Build-time defaults for third-party integrations.
///
/// Real values should be supplied through `Config/Secrets.local.xcconfig`,
/// which is ignored by git and expanded into Info.plist at build time. Empty
/// values keep the app in "user supplies their own key in Settings" mode.
enum AppSecrets {
    static var lastFmAPIKey: String {
        secretValue(for: "PrimuseLastFmAPIKey")
    }

    static var lastFmAPISecret: String {
        secretValue(for: "PrimuseLastFmAPISecret")
    }

    /// Fanart.tv 的项目 Key（认 App 的那一个）。有它时，用户在设置里填的 Fanart.tv Key 当个人 Key
    /// （`client-key`，新图从等 7 天缩到 48 小时）一起发；空着时用户填的就是项目 Key。
    static var fanartProjectKey: String {
        secretValue(for: "PrimuseFanartProjectKey")
    }

    static let scraperSecrets: [String: [String: String]] = [:]

    private static func secretValue(for key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            return ""
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("$(") ? "" : trimmed
    }
}
