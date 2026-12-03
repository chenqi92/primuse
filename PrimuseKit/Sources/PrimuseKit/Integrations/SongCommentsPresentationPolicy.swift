import Foundation

/// 播放页「评论」入口在不在,以及评论页怎么排。
///
/// 评论页上面是自己写的评论(资料库「评分与评论」,默认关),下面是用户配置的评论 API 服务返回的评论。
/// 两样有一样就有入口:只开了「评分与评论」、没配评论服务时,评论页照样打开,只有自己那一块,
/// 再提示可以添加评论服务。
public enum SongCommentsPresentationPolicy {
    /// 有没有可看的评论:配了评论 API 服务,或者开着「评分与评论」。
    public static func offersComments(hasEnabledServers: Bool, ownCommentsEnabled: Bool) -> Bool {
        hasEnabledServers || ownCommentsEnabled
    }

    /// 正在播的这一首能不能看评论:有声内容(有自己的书签与文稿)和电台没有评论。
    public static func isAvailable(
        hasEnabledServers: Bool,
        ownCommentsEnabled: Bool,
        isSpokenWord: Bool,
        isLiveRadio: Bool
    ) -> Bool {
        offersComments(hasEnabledServers: hasEnabledServers, ownCommentsEnabled: ownCommentsEnabled)
            && !isSpokenWord && !isLiveRadio
    }

    /// 评论页至少这么宽(而且不是横握手机那种矮画布)才排成两栏:iPhone Duo 内屏单窗口、iPad 上整页大小的弹框。
    /// 普通 iPhone 竖握不到 440,横握是紧凑高度,都保持一栏。
    public static let twoColumnMinimumWidth: Double = 700
    /// 两栏时左栏(歌曲、我的评论、热评)占整幅的这个比例,夹在下面的范围里;右栏是全部评论。
    public static let leadingColumnFraction: Double = 0.44
    public static let leadingColumnMinimum: Double = 320
    public static let leadingColumnMaximum: Double = 420

    public static func usesTwoColumns(width: Double, isCompactHeight: Bool) -> Bool {
        guard width.isFinite else { return false }
        return !isCompactHeight && width >= twoColumnMinimumWidth
    }

    public static func leadingColumnWidth(totalWidth: Double) -> Double {
        guard totalWidth.isFinite, totalWidth > 0 else { return 0 }
        return min(max(totalWidth * leadingColumnFraction, leadingColumnMinimum), leadingColumnMaximum)
    }
}
