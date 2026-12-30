import Foundation

/// 本机播放历史和服务端播放记录合在一起看时，「同一次收听只算一次」的规则。纯函数，不碰任何存储。
///
/// 服务端逐次记录（Navidrome 等）和本机历史里的同一次收听要认出来：客户端在「算作听过」的那一刻
/// 向服务端报告，所以服务端记下的时间落在本机这次播放的时间段里。认出来的服务端那条不再算，
/// 其余的（别的 App、别的设备、本机历史之前的、本机没开历史时的播放）照算。
public enum MergedListeningHistory {
    /// 服务端时间可以比本机开始时间早这么多秒。有的服务端（Plex）用自己的时钟盖时间，
    /// 和手机差一两分钟是常事。
    public static let earlyTolerance: TimeInterval = 120
    /// 服务端时间可以比「本机听了多久、歌有多长」两者中较长的那个再晚这么多秒。
    /// 报告在「算作听过」那一刻发出，中途暂停会把它往后推，五分钟盖得住平常的暂停。
    public static let lateTolerance: TimeInterval = 300

    public struct LocalPlay: Sendable, Equatable {
        public let songKey: String
        /// 这次播放的开始时间（秒，参考点任意，和服务端时间一致即可）。
        public let start: TimeInterval
        public let listenedSeconds: TimeInterval
        /// 歌的长度，不知道就是 nil。
        public let trackLength: TimeInterval?

        public init(songKey: String, start: TimeInterval, listenedSeconds: TimeInterval, trackLength: TimeInterval?) {
            self.songKey = songKey
            self.start = start
            self.listenedSeconds = listenedSeconds
            self.trackLength = trackLength
        }
    }

    public struct ServerPlay: Sendable, Equatable {
        /// 调用方自己的编号，结果里按它指回原来的那条。
        public let ref: Int
        public let songKey: String
        public let time: TimeInterval

        public init(ref: Int, songKey: String, time: TimeInterval) {
            self.ref = ref
            self.songKey = songKey
            self.time = time
        }
    }

    public struct Result: Sendable, Equatable {
        /// 要留下来单独算的服务端播放的编号，升序。
        public let keptRefs: [Int]
        /// 和本机某次播放认成同一次、因此不再算的条数。
        public let matchedCount: Int
        /// 与另一条完全一样（同一首、同一时刻）而丢掉的条数：超时重发的报告可能被服务端存两次。
        public let repeatCount: Int
    }

    /// 要留下的服务端播放。
    ///
    /// 同一首歌内按时间排好，两个指针一遍扫完，一对一：本机每次最多认走一条服务端的，反过来也是。
    /// 本机这次对应的服务端时间要落在
    /// `start - earlyTolerance ... start + max(听了多久, 歌长) + lateTolerance`，
    /// 并且早于同一首歌的下一次本机播放的开始。多条都在窗口里时本机这次认最早的那条，
    /// 所以连着听两遍时各认各的。
    public static func serverPlaysToKeep(local: [LocalPlay], server: [ServerPlay]) throws -> Result {
        var keptRefs: [Int] = []
        keptRefs.reserveCapacity(server.count)
        var matched = 0
        var repeats = 0
        var step = 0

        try Task.checkCancellation()
        var serverBySong: [String: [ServerPlay]] = [:]
        for (index, play) in server.enumerated() {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            guard play.time.isFinite else {
                keptRefs.append(play.ref)
                continue
            }
            serverBySong[play.songKey, default: []].append(play)
        }
        var localBySong: [String: [LocalPlay]] = [:]
        for (index, play) in local.enumerated() {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            guard play.start.isFinite, serverBySong[play.songKey] != nil else { continue }
            localBySong[play.songKey, default: []].append(play)
        }

        for (songKey, plays) in serverBySong {
            let ordered = plays.sorted { ($0.time, $0.ref) < ($1.time, $1.ref) }
            var distinct: [ServerPlay] = []
            distinct.reserveCapacity(ordered.count)
            for play in ordered {
                step += 1
                if step.isMultiple(of: 4096) { try Task.checkCancellation() }
                if let last = distinct.last, last.time == play.time {
                    repeats += 1
                } else {
                    distinct.append(play)
                }
            }

            let locals = (localBySong[songKey] ?? []).sorted { $0.start < $1.start }
            var next = 0
            for (index, mine) in locals.enumerated() {
                step += 1
                if step.isMultiple(of: 4096) { try Task.checkCancellation() }
                let earliest = mine.start - earlyTolerance
                let length = max(mine.listenedSeconds.isFinite ? max(0, mine.listenedSeconds) : 0,
                                 mine.trackLength.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0)
                let latest = mine.start + length + lateTolerance
                let nextStart = index + 1 < locals.count ? locals[index + 1].start : Double.infinity
                // 比这次的窗口还早的，之后的本机播放窗口只会更靠后，不会再认走它们。
                while next < distinct.count, distinct[next].time < earliest {
                    if next.isMultiple(of: 4096) { try Task.checkCancellation() }
                    keptRefs.append(distinct[next].ref)
                    next += 1
                }
                if next < distinct.count, distinct[next].time <= latest, distinct[next].time < nextStart {
                    next += 1
                    matched += 1
                }
            }
            while next < distinct.count {
                if next.isMultiple(of: 4096) { try Task.checkCancellation() }
                keptRefs.append(distinct[next].ref)
                next += 1
            }
        }
        try Task.checkCancellation()
        keptRefs.sort()
        try Task.checkCancellation()
        return Result(keptRefs: keptRefs, matchedCount: matched, repeatCount: repeats)
    }

    /// 只有累计次数、没有时间的来源（Jellyfin、Emby 等），以及逐次记录之外还给累计次数的来源：
    /// 一首歌在全部时间的次数取「合并后的次数」和「服务端累计次数」中大的那个，不相加。
    /// 返回每首歌要在合并次数之外补上的次数。
    public static func allTimeExcess(
        serverCounts: [String: Int], mergedCounts: [String: Int]
    ) -> [String: Int] {
        var excess: [String: Int] = [:]
        for (songKey, count) in serverCounts {
            let missing = max(count, 0) - max(mergedCounts[songKey, default: 0], 0)
            if missing > 0 { excess[songKey] = missing }
        }
        return excess
    }
}
