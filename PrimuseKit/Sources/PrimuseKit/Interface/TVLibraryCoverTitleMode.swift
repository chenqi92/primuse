import Foundation

/// Apple TV 资料库专辑墙(含年份墙)上专辑名与艺人怎么显示。
///
/// 默认 `onFocus`:平时一面墙只有封面,焦点落在哪张,就在那张封面底部浮出专辑名与艺人。
/// `always`:照旧写在封面下面(标题一行)。只存在这台电视上,不经 iCloud 同步。
public enum TVLibraryCoverTitleMode: String, CaseIterable, Sendable {
    case onFocus
    case always

    public static let storageKey = "primuse.tv.libraryCoverTitles.v1"
    public static let `default` = TVLibraryCoverTitleMode.onFocus

    /// 存的值认不出来(空串、手改过、以后删掉的项)时按默认。
    public static func resolved(_ rawValue: String) -> TVLibraryCoverTitleMode {
        TVLibraryCoverTitleMode(rawValue: rawValue) ?? .default
    }
}
