import Foundation

/// 换一张队列起播时,从哪一首开始。
///
/// 点了某一首(`startsAtChosenSong`,或者队列里只有这一首)而它此刻放不了(源离线、连不上又没有本机音频,
/// 系统音乐库里要订阅才能放):不换成别的歌,交给调用方说明原因,正在放的也不动。
/// 「播放全部」「随机全部」这类没点具体哪一首的请求,起点那首放不了时从后面第一首能放的开始(到末尾再绕回来);
/// 一首能放的都没有时照旧从请求的那一首起,由起播那一步报错。
public enum QueueStartSelectionPolicy {
    public enum Decision: Equatable, Sendable {
        case start(Int)
        case movedPastUnavailable(from: Int, to: Int)
        /// 点的那一首放不了,什么也不装。
        case refuseChosenSong(Int)
    }

    /// - Parameters:
    ///   - isBlocked: 这一首此刻起不了播(只问起点那一首)。
    ///   - isAvailable: 这一首可以拿来起播(往后找替补时逐首问)。
    public static func decide(
        requestedIndex: Int,
        count: Int,
        startsAtChosenSong: Bool,
        isBlocked: (Int) -> Bool,
        isAvailable: (Int) -> Bool
    ) -> Decision? {
        guard count > 0 else { return nil }
        let index = max(0, min(requestedIndex, count - 1))
        guard isBlocked(index) else { return .start(index) }
        if startsAtChosenSong || count == 1 { return .refuseChosenSong(index) }
        guard let next = QueueTraversalPolicy.nextAvailableIndex(
            queueCount: count, after: index, wraps: true, isAvailable: isAvailable
        ), next != index else { return .start(index) }
        return .movedPastUnavailable(from: index, to: next)
    }
}
