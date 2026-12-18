import Foundation

/// iPhone Duo 内屏横握分栏时,右栏顶上那排页签:「歌词」「接下来播放」,有评论可看时再加一页「评论」。
/// 有声内容的右栏是自己的「目录 / 书签 / 文字」,不走这里。
public enum NowPlayingSidePaneTab: String, CaseIterable, Sendable {
    case lyrics
    case queue
    case comments

    /// 这一首有评论可看(`SongCommentsPresentationPolicy.isAvailable`)时多一页「评论」。
    public static func tabs(offersComments: Bool) -> [Self] {
        offersComments ? [.lyrics, .queue, .comments] : [.lyrics, .queue]
    }

    /// 收起期间有可能换歌或关闭评论源。
    public func restored(offersComments: Bool) -> Self {
        self == .comments && !offersComments ? .queue : self
    }

    /// 右栏此刻是哪一页。歌词开着就是歌词(别处直接打开歌词时也一样);选着评论、但换到的这一首
    /// 没有评论可看(电台、有声内容,或评论服务和「评分与评论」都关了)时,照原来的样子退回「接下来播放」。
    public static func selected(showsLyrics: Bool, showsComments: Bool, offersComments: Bool) -> Self {
        if showsLyrics { return .lyrics }
        return showsComments ? Self.comments.restored(offersComments: offersComments) : .queue
    }
}
