import PrimuseKit

/// 队列列表这一次要画的内容(`AudioPlayerService.queueList(historyLimit:)`)。`rowsBeforeCurrent` 是排在
/// 正在播放前面、画出来的那一段,一共多少首在 `layout.playedCount`;`upcoming` 是接下来(分段时含下一轮)。
struct QueueListContent {
    let order: QueueListOrder
    let rowsBeforeCurrent: [QueuePresentationEntry]
    let upcoming: [QueuePresentationEntry]
    let layout: QueueHistoryLayout
}
