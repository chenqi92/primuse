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
}
