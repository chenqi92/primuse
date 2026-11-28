import Foundation

/// 歌曲模型不在内存里时,被动的界面(首页「为你推荐」、主卡推荐、播放中的提示)问推荐用哪一份特征表(R2)。
///
/// 目录正一批批写着(扫描每 1.5–10 秒提交一批、补封面)时,特征表的键每批都动;被动的界面每次都要此刻的表,就会
/// 一次接一次地整库重建。所以:目录最后一次让表变了之后还不到 `quietInterval`(还在写),而手上的上一份表建好
/// (或映射回来)还不到 `maximumAge`,被动的问法先用上一份;写停下来 `quietInterval` 之后、或上一份用满
/// `maximumAge`,就用此刻的表。用户点的(电台、「相似歌曲」、Siri)一律用此刻的表,不走这里。
///
/// 两个时长与首页自己的刷新节奏相同(`LibraryDerivedRefreshPolicy`):首页在资料库变了之后至少等 `debounce`
/// 才重算,扫描进行中两次重算至少隔 `scanningMinimumInterval` —— 所以扫描停下之后首页那一次重算一定读到此刻的表,
/// 扫描途中首页的推荐落后于目录的时长也与装着模型时首页落后于内存数组的相同。
public enum DiscoveryTableFreshnessPolicy {
    public static let quietInterval: TimeInterval = LibraryDerivedRefreshPolicy.debounce
    public static let maximumAge: TimeInterval = LibraryDerivedRefreshPolicy.scanningMinimumInterval

    /// - Parameters:
    ///   - changedAt: 目录最后一次让表变了的时刻(`LibraryCatalogDiscoveryKey.changedAt`);不知道时 nil(用此刻的表)。
    ///   - previousAge: 手上那一份建好(或映射回来)之后过了多久。
    public static func mayUsePrevious(changedAt: Date?, now: Date, previousAge: TimeInterval) -> Bool {
        guard let changedAt else { return false }
        let sinceChange = now.timeIntervalSince(changedAt)
        return sinceChange >= 0 && sinceChange < quietInterval && previousAge >= 0 && previousAge < maximumAge
    }
}
