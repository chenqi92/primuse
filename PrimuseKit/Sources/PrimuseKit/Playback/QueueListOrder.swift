import Foundation

/// 队列列表的两种排法。「播放列表保持」(设置 › 播放,队列页右上角「⋯」里是同一个开关)打开时是 `.kept`。
///
/// 两种排法看的是同一份「这一轮按什么先后放」,区别只在怎么画:
/// - 不随机:就是队列本来的先后。「随机播放全部」排出来的队列本身就是乱序的,随机键关着,也是这一种。
/// - 随机(这边自己排的):这一轮洗好的先后(`shuffledIndices`)。打开随机那一刻正在放的排第一,其余洗开;
///   队列本身的先后不动,关掉随机就回到原来的先后。列表循环时一轮放完再洗一轮。
/// - Apple Music 自己排随机:这边不知道它的先后,按队列本来的先后。
///
/// `.playbackSections`(默认,和 Apple Music 一样):已播放 → 正在播放 → 接下来 三段各有标题,已播放压暗;
/// 列表循环 + 随机时接下来的末尾先接上下一轮洗好的先后,一首放完会在末尾又出现一次。
///
/// `.kept`:一整列不分段,正在播放那一行原地高亮,排在前面的不压暗,一首放完不挪位置;列表循环时末尾不接下一轮
/// (下一轮就是这张列表从头再来;随机时进入下一轮才换成新洗的先后)。点一首直接跳到它那一行(见 `traversalAfterTap`)。
///
/// 两种排法里排在正在播放前面的都只画最近一段(`QueueHistoryLayout`):整库队列从中间开播时前面的上万首不一次
/// 转成条目,打开时定位到正在播放也不从顶上一格一格建过来。
public enum QueueListOrder: String, Sendable, CaseIterable {
    case playbackSections
    case kept

    public init(keepsOrder: Bool) {
        self = keepsOrder ? .kept : .playbackSections
    }

    /// 已播放 / 正在播放 / 接下来 这几个段标题。保持时整张一列,不分段(自动续播的相似歌曲照样单独标出来)。
    public var showsSectionHeaders: Bool { self == .playbackSections }

    /// 排在正在播放前面的行压暗。保持时只高亮正在播放那一行。
    public var dimsRowsBeforeCurrent: Bool { self == .playbackSections }

    /// 列表循环 + 随机时,接下来的末尾先接上下一轮。保持时不接。
    public var previewsNextRound: Bool { self == .playbackSections }

    /// 打开时把正在播放放在中间(前后几首都看得到);分段时让「正在播放」一段停在顶上,上面是已播放。
    public var centersCurrentOnReveal: Bool { self == .kept }

    /// 这一次要画的:排在正在播放前面、画出来的那一段(最多 `historyLimit` 首,最近的在最后),接下来的全部,
    /// 序号与「显示更早的」用的排布。`nextRound` 只在要接下一轮时才调,保持时不去洗下一轮。
    public func arrangement(
        queueCount: Int,
        currentIndex: Int,
        shuffledIndices: [Int]?,
        shufflePosition: Int,
        repeatsAll: Bool,
        historyLimit: Int,
        nextRound: () -> [Int]
    ) -> QueueListArrangement {
        let queueCount = max(0, queueCount)
        let currentIndex = min(max(-1, currentIndex), min(queueCount, Int.max - 1))
        // 恢复队列时歌曲可能已经挪位。两段必须按同一个游标切开，找不到当前歌曲时按原队列展示。
        let cursor = shuffledIndices.flatMap { indices -> Int? in
            guard (0..<queueCount).contains(currentIndex) else { return nil }
            if indices.indices.contains(shufflePosition), indices[shufflePosition] == currentIndex {
                return shufflePosition
            }
            return indices.firstIndex(of: currentIndex)
        }
        let shuffled = cursor == nil ? nil : shuffledIndices
        let resolvedPosition = cursor ?? 0
        let before = QueuePresentationPolicy.recentPlayedOccurrences(
            queueCount: queueCount,
            currentIndex: currentIndex,
            shuffledIndices: shuffled,
            shufflePosition: resolvedPosition,
            limit: historyLimit
        )
        let upcoming = QueuePresentationPolicy.upcomingOccurrences(
            queueCount: queueCount,
            currentIndex: currentIndex,
            shuffledIndices: shuffled,
            shufflePosition: resolvedPosition,
            nextRoundIndices: previewsNextRound && repeatsAll && shuffled != nil ? nextRound() : nil
        )
        return QueueListArrangement(
            order: self,
            rowsBeforeCurrent: before.occurrences,
            upcoming: upcoming,
            layout: QueueHistoryLayout(
                playedCount: before.totalCount,
                upcomingCount: upcoming.count,
                historyLimit: historyLimit
            )
        )
    }

    /// 随机(这边自己排的)时点了这一轮第 `tappedPosition` 个位置上的歌,之后这一轮的先后和正在放的位置。
    ///
    /// 分段时把点的那首换到正在放的位置上,原来正在放的那首换到点的位置,其余先后不变:这一轮里别的歌照样都放到。
    /// 保持时列表里谁也不挪,直接跳到点的那一行,和不随机时点一首一样:跳过的那几首这一轮算放过了,往回点就再放一遍。
    public func traversalAfterTap(
        indices: [Int],
        anchorPosition: Int,
        tappedPosition: Int
    ) -> (indices: [Int], position: Int) {
        guard indices.indices.contains(tappedPosition) else {
            return (indices, anchorPosition)
        }
        guard self == .playbackSections, indices.indices.contains(anchorPosition) else {
            return (indices, tappedPosition)
        }
        var swapped = indices
        swapped.swapAt(anchorPosition, tappedPosition)
        return (swapped, anchorPosition)
    }
}

/// `QueueListOrder.arrangement` 的结果。`rowsBeforeCurrent` 是画出来的那一段,一共多少首在 `layout.playedCount`。
public struct QueueListArrangement: Equatable, Sendable {
    public let order: QueueListOrder
    public let rowsBeforeCurrent: [QueuePresentationOccurrence]
    public let upcoming: [QueuePresentationOccurrence]
    public let layout: QueueHistoryLayout

    public init(
        order: QueueListOrder,
        rowsBeforeCurrent: [QueuePresentationOccurrence],
        upcoming: [QueuePresentationOccurrence],
        layout: QueueHistoryLayout
    ) {
        self.order = order
        self.rowsBeforeCurrent = rowsBeforeCurrent
        self.upcoming = upcoming
        self.layout = layout
    }
}
