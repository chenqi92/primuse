import Foundation

/// 生成一台歌曲电台时，服务器的推荐等多久。
public struct SongRadioWaits: Equatable, Sendable {
    /// 自动、服务器优先：等这么久还没答复，先用别的推荐开始，服务器的到了再换进来。
    public var standIn: TimeInterval
    /// 没有别的推荐可用时一共等多久；nil 是等到服务器有结果，或者几次都没等到。
    public var total: TimeInterval?
    /// 等不到先走时，请求照样走完，答案留给下一次。
    public var leavesRequestRunning: Bool

    public init(standIn: TimeInterval = 4, total: TimeInterval? = nil, leavesRequestRunning: Bool = false) {
        self.standIn = max(0, standIn)
        self.total = total.map { max(0, $0) }
        self.leavesRequestRunning = leavesRequestRunning
    }

    /// 人在 App 里或车上点的：看得见在等，随时能取消。
    public static let listener = SongRadioWaits()
    /// Siri 几秒内就要答复，等不了服务器慢慢找；请求走完，再问一次就有。
    public static let siri = SongRadioWaits(standIn: 4, total: 5, leavesRequestRunning: true)
}

/// 电台准备好的时候从哪里接上。等服务器可能要几十秒，起始歌曲也许已经放完，人也许已经另外点了别的。
public enum SongRadioPlacement: Equatable, Sendable {
    /// 从起始歌曲开始；它正在放就接着放。
    case fromSeed
    /// 起始歌曲放完了，队列已经走到后面那首：那首不打断，电台接在它后面。
    case afterCurrentSong
    /// 正在放（或停着）的这首留在原处，从列表里点的起始歌曲还没放过：整台电台连同它接在后面。
    case behindCurrentSong
    /// 起始歌曲放完、队列也到头停下了：直接从第一首推荐开始。
    case fromFirstRecommendation
    /// 等的时候人已经另外放了别的：不再抢过来。
    case superseded

    /// - Parameters:
    ///   - seedWasCurrent: 点的时候正在放（或停在）起始歌曲上。
    ///   - queueWasReplaced: 点了以后队列被别的请求换掉了。
    ///   - seedIsCurrent: 现在还在起始歌曲上。
    ///   - queueRanOut: 点了以后队列放到头停下了。
    ///   - staysPut: 点了以后人让它停下了，或者说好放完这首就停。这一首留在原处，电台只排在后面、不自己出声，
    ///     所以比 `queueRanOut` 先看：说好放完就停的那首放完了，不是队列到头。
    public static func decide(
        seedWasCurrent: Bool, queueWasReplaced: Bool, seedIsCurrent: Bool, queueRanOut: Bool, staysPut: Bool
    ) -> Self {
        if queueWasReplaced { return .superseded }
        if staysPut {
            if seedIsCurrent { return .fromSeed }
            return seedWasCurrent ? .afterCurrentSong : .behindCurrentSong
        }
        guard seedWasCurrent else { return .fromSeed }
        if queueRanOut { return .fromFirstRecommendation }
        return seedIsCurrent ? .fromSeed : .afterCurrentSong
    }
}

/// 先用别的推荐开始的电台，服务器的推荐晚到时怎么换进队列。
public enum SongRadioReplacement {
    /// `queue` 里顶着的（`isStandIn`）按先后一个换一个地换成 `arrivals`，别的歌还是排在第几首就是第几首。
    /// 来得多，多出来的接在最后一个换掉的后面；来得少，剩下的位置去掉。没有可换的就整段放到 `index`。
    public static func filling<Element>(
        _ queue: [Element], with arrivals: [Element], at index: Int, where isStandIn: (Element) -> Bool
    ) -> [Element] {
        var result: [Element] = []
        result.reserveCapacity(queue.count + arrivals.count)
        guard let last = queue.lastIndex(where: isStandIn) else {
            result = queue
            result.insert(contentsOf: arrivals, at: min(max(0, index), queue.count))
            return result
        }
        var waiting = arrivals[...]
        for (position, element) in queue.enumerated() {
            if !isStandIn(element) {
                result.append(element)
            } else if let next = waiting.popFirst() {
                result.append(next)
            }
            if position == last {
                result.append(contentsOf: waiting)
                waiting = []
            }
        }
        return result
    }
}
