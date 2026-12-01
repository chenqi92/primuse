import Foundation

/// 一个服务端快照里的逐次播放，压成按时间排好的紧凑数组：歌曲键（去重后的下标）、时间、在原快照里的位置。
/// 一次准备，之后按时间取窗口只需二分查找；完全一样的重复（同一首、同一时刻：超时重发的报告被存了两次）
/// 在准备时就丢掉。一百万次播放约占 16 MB 加上去重后的歌曲键表。
public struct ServerListeningPlayIndex: Sendable, Equatable {
    /// 出现过的歌曲键（去重）。
    public let songKeys: [String]
    private let keyIndex: [Int32]
    /// 升序。
    public let times: [TimeInterval]
    /// 这一次播放在快照 `events` 里的位置。
    public let eventPositions: [Int32]

    public var count: Int { times.count }

    /// 估算的内存占用（字节），不含歌曲键字符串本身。
    public var arrayByteCount: Int { count * (MemoryLayout<Int32>.stride * 2 + MemoryLayout<TimeInterval>.stride) }

    private struct Row {
        let time: TimeInterval
        let key: Int32
        let event: Int32
    }

    /// - Parameter songKey: 一次播放属于哪首歌（见 `ServerListeningSongResolver`）。
    /// 可被取消；取消时抛 `CancellationError`。
    public init(events: [ServerListeningEvent], songKey: (ServerListeningEvent) -> String) throws {
        precondition(events.count <= Int(Int32.max), "ServerListeningPlayIndex: event count exceeds Int32 positions")
        var table: [String: Int32] = [:]
        var keys: [String] = []
        var rows: [Row] = []
        rows.reserveCapacity(events.count)
        for (position, event) in events.enumerated() {
            if position.isMultiple(of: 4096) { try Task.checkCancellation() }
            let key = songKey(event)
            let index: Int32
            if let known = table[key] {
                index = known
            } else {
                index = Int32(keys.count)
                table[key] = index
                keys.append(key)
            }
            rows.append(Row(time: event.playedAt.timeIntervalSince1970, key: index, event: Int32(position)))
        }
        try Task.checkCancellation()
        rows.sort { ($0.time, $0.key, $0.event) < ($1.time, $1.key, $1.event) }
        var kept = [Row]()
        kept.reserveCapacity(rows.count)
        for row in rows {
            if let last = kept.last, last.time == row.time, last.key == row.key { continue }
            kept.append(row)
        }
        songKeys = keys
        keyIndex = kept.map(\.key)
        times = kept.map(\.time)
        eventPositions = kept.map(\.event)
    }

    /// 第一条时间不早于 `time` 的播放的位置（二分）；都早于它时是 `count`。
    public func firstPosition(atOrAfter time: TimeInterval) -> Int {
        var low = 0
        var high = times.count
        while low < high {
            let mid = (low + high) / 2
            if times[mid] < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    public func songKey(at position: Int) -> String { songKeys[Int(keyIndex[position])] }

    /// 从 `start` 位置起的播放，编号就是位置。
    public func plays(from start: Int) throws -> [MergedListeningHistory.ServerPlay] {
        var result: [MergedListeningHistory.ServerPlay] = []
        guard start < count else { return result }
        result.reserveCapacity(count - start)
        for position in start..<count {
            if position.isMultiple(of: 4096) { try Task.checkCancellation() }
            result.append(.init(ref: position, songKey: songKeys[Int(keyIndex[position])], time: times[position]))
        }
        return result
    }
}

/// 合并统计「全部」什么时候可以在后台刷新服务端快照。一次刷新要把整份历史重新下载一遍
///（十万次播放约两百个请求），首页卡片的「全部」是用户没有主动选的默认，所以只在不计流量的网络上刷，
/// 一直失败的服务端按次数拉长间隔，不再每五分钟重试一回。
public enum MergedListeningRefreshPolicy {
    public enum Surface: Sendable { case homeCard, statisticsPage }

    /// 失败之后到下次允许自动重试的间隔：30 分钟起，每多失败一次翻倍，最长一天。
    public static func backoff(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(86_400, 1_800 * pow(2, Double(min(failures, 10) - 1)))
    }

    /// - Parameters:
    ///   - choice: 现在选的数据来源。只有「全部」归这里管，明确选了某个服务端或本机时返回 true（行为不变，不由这里限制）。
    ///   - surface: 首页卡片还是统计页。统计页是用户主动打开的，不要求不计流量的网络。
    ///   - consecutiveFailures: 这个来源从首页「全部」或统计页「全部」起的刷新已经连续失败几次。
    ///   - sinceLastAttempt: 距上次尝试多久。
    public static func allowsBackgroundRefresh(
        choice: ListeningStatsSourceChoice, surface: Surface, isOnUnmeteredNetwork: Bool,
        consecutiveFailures: Int = 0, sinceLastAttempt: TimeInterval = .infinity
    ) -> Bool {
        guard choice == .all else { return true }
        if surface == .homeCard, !isOnUnmeteredNetwork { return false }
        return sinceLastAttempt >= backoff(afterFailures: consecutiveFailures)
    }
}
