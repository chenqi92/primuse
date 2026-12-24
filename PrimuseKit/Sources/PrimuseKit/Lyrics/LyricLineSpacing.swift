import Foundation

/// 歌词页里一句和下一句之间留多宽(设置 › 歌词 ›「歌词行距」),iPhone、iPad、Mac 与 Apple TV 同一份。
///
/// 只管句与句之间:一句太长折成几行时折行之间不变,译文、注音照旧贴着自己那一句。标准档就是各端原来的距离。
public enum LyricLineSpacing: String, CaseIterable, Sendable {
    case compact
    case standard
    case relaxed

    /// 随 iCloud、设置备份与扫码直传走。键名不带点号(见 #344)。
    public static let preferenceKey = "playerLyricsLineSpacing"
    public static let defaultValue = LyricLineSpacing.standard

    /// 没存过,或者存着以后版本才有的值时按标准。
    public static func resolved(rawValue: String?) -> LyricLineSpacing {
        rawValue.flatMap(LyricLineSpacing.init(rawValue:)) ?? defaultValue
    }

    /// 相对标准档的倍数。
    private var scale: Double {
        switch self {
        case .compact: 0.4
        case .standard: 1
        case .relaxed: 2.2
        }
    }

    /// 各端把自己标准档的距离(手机 12、Mac 窗口 14 与全屏 18、电视 30)传进来,得到这一档的。
    /// `atLeast` 给紧凑档兜底:Mac 的一行不留上下边距,正在唱的那一行还要放大,只按倍数收紧会和下一行贴住。
    public func distance(standard: Double, atLeast minimum: Double = 0) -> Double {
        self == .standard ? standard : max(minimum, (standard * scale).rounded())
    }

    /// Mac 歌词页的行距:窗口里标准 14,全屏 18。
    public func macDistance(isFullScreen: Bool) -> Double {
        isFullScreen ? distance(standard: 18, atLeast: 12) : distance(standard: 14, atLeast: 10)
    }

    /// 设置里这一档的名字(本地化键),和文字稿阅读页的行距共用。
    public var titleKey: String {
        switch self {
        case .compact: "transcript_spacing_compact"
        case .standard: "transcript_spacing_standard"
        case .relaxed: "transcript_spacing_relaxed"
        }
    }
}
