import Foundation

/// 播放页「喜欢 / 不喜欢」合成的那一颗(`NowPlayingControlAction.likeDislike`)的三种状态。
///
/// 喜欢记在「我喜欢」里,不喜欢记在「不喜欢」那份记录里;曲库保证标不喜欢时先取消喜欢,两份都有时
/// (两台设备离线时一边喜欢、一边不喜欢)按喜欢算。这里只决定点一下、选一项之后要写什么,不碰曲库。
public enum SongLikeState: String, CaseIterable, Sendable {
    case neither
    case liked
    case disliked

    /// 喜欢优先:两份记录都有时是喜欢,和曲库的 `dislikedSongIDs` 一致。
    public init(isLiked: Bool, isDisliked: Bool) {
        if isLiked {
            self = .liked
        } else if isDisliked {
            self = .disliked
        } else {
            self = .neither
        }
    }

    /// 长按菜单里列的三项,按这个顺序。这首标不了不喜欢时「不喜欢」照样列出来,点了说明原因。
    public static let menuChoices: [SongLikeState] = [.neither, .liked, .disliked]

    /// 点一下换到的状态:都不选 → 喜欢 → 不喜欢 → 都不选。这首标不了不喜欢(电台、播客单集、
    /// 不在资料库里的歌)时在都不选与喜欢之间来回。
    public func next(dislikeAvailable: Bool) -> SongLikeState {
        switch self {
        case .neither: .liked
        case .liked: dislikeAvailable ? .disliked : .neither
        case .disliked: .neither
        }
    }

    /// 从现在改到 `target` 要写的几步,按顺序做:先撤掉要去掉的那份,再写上要的那份,
    /// 任何一步做完都不会既喜欢又不喜欢。已经是 `target` 时什么都不写。
    public func writes(to target: SongLikeState) -> [SongLikeWrite] {
        guard target != self else { return [] }
        switch target {
        case .liked:
            return self == .disliked ? [.setDisliked(false), .setLiked(true)] : [.setLiked(true)]
        case .disliked:
            return self == .liked ? [.setLiked(false), .setDisliked(true)] : [.setDisliked(true)]
        case .neither:
            // 从喜欢退回时把「不喜欢」那份也清掉:合并来的旧记录被喜欢盖着,不清的话取消喜欢后它又露出来。
            return self == .liked ? [.setLiked(false), .setDisliked(false)] : [.setDisliked(false)]
        }
    }

    /// 菜单与读屏里这一档的名字(本地化键)。
    public var titleKey: String {
        switch self {
        case .neither: "like_state_neither"
        case .liked: "like_state_liked"
        case .disliked: "like_state_disliked"
        }
    }

    /// 这一档的图标,跟「喜欢的图标」走:都不选空心,喜欢实心,不喜欢是同一种图形带斜线的实心。
    public func symbol(style: LikeSymbolStyle) -> String {
        switch self {
        case .neither: style.outline
        case .liked: style.filled
        case .disliked: style.slashFilled
        }
    }
}

/// 改「喜欢 / 不喜欢」时要做的一步。
public enum SongLikeWrite: Equatable, Sendable {
    case setLiked(Bool)
    case setDisliked(Bool)
}
