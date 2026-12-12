import Foundation
import PrimuseKit

/// 随机播放时按存下的过渡往下接(#519 第三步)。
///
/// 随机顺序排好(加权、防扎堆都做完)之后再过一遍 `SavedTransitionShuffleChain`:放到存过过渡的歌,
/// 就把它接的那首挪到后面,有几首可接时随机挑一首。只在设置里开着、存的过渡这时真会用上
/// (音效输出、淡入淡出开着)时才接;存档空着时什么也不做。完全随机也接:存下过渡就是要这两首挨着放,
/// 而完全随机是默认档,不接的话多数人在随机里永远听不到存的过渡;不想接的在过渡列表里关。
extension AudioPlayerService {
    /// 这次随机要照着接的那份索引;不接时 nil。
    func savedTransitionShuffleLinks() -> SavedTransitionLinks? {
        let settings = playbackSettings
        guard settings.shuffleFollowsSavedTransitions,
              settings.outputMode == .effects,
              settings.crossfadeEnabled else { return nil }
        let links = savedTransitionStore.shuffleLinks
        return links.isEmpty ? nil : links
    }

    /// 各入口「随机播放」自己排好的整张列表。
    func chainingSavedTransitions(_ songs: [Song]) -> [Song] {
        guard let links = savedTransitionShuffleLinks() else { return songs }
        let graph = shuffleLinkGraph()
        var generator = SystemRandomNumberGenerator()
        return SavedTransitionShuffleChain.chained(
            songs,
            links: links,
            song: { SavedSongTransitionStore.reference($0) },
            linked: { graph.isLinked($0.id, to: $1.id) },
            using: &generator
        )
    }

    /// 队列里排好的一段随机顺序(队列位置)。打头 `preservingLeadingCount` 项不动,从其中最后一项接起;
    /// 一项都不留时从 `previousContext`(上一轮最后放的)接起。
    func chainingSavedTransitions(_ order: [Int], preservingLeadingCount: Int, previousContext: Song?) -> [Int] {
        guard let links = savedTransitionShuffleLinks() else { return order }
        let entries = queueEntries
        let graph = shuffleLinkGraph()
        func song(_ index: Int) -> Song? {
            entries.indices.contains(index) ? entries[index].song : nil
        }
        var generator = SystemRandomNumberGenerator()
        return SavedTransitionShuffleChain.chained(
            order,
            preservingLeadingCount: preservingLeadingCount,
            after: previousContext.map { SavedSongTransitionStore.reference($0) },
            links: links,
            song: { song($0).map { SavedSongTransitionStore.reference($0) } },
            linked: { lhs, rhs in
                guard let from = song(lhs), let to = song(rhs) else { return false }
                return graph.isLinked(from.id, to: to.id)
            },
            using: &generator
        )
    }
}
