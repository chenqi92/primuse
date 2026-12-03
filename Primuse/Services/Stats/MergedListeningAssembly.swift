import Foundation
import PrimuseKit

/// 「全部」数据来源要合并的一个服务端：它的（只含音乐的）统计快照，和这份快照准备好的紧凑播放列表。
struct MergedListeningServerInput: Sendable {
    let sourceID: String
    let payload: ServerListeningStatsPayload
    let prepared: MergedListeningPreparedServer
}

/// 一份快照准备一次、之后每次重算都复用的东西（见 `MergedListeningPreparedCache`）。
struct MergedListeningPreparedServer: Sendable {
    /// 逐次播放：按时间排好、去掉完全重复、歌曲键已认好。只有逐次记录的来源有。
    let plays: ServerListeningPlayIndex
    /// 累计次数列表（逐次来源是 `cumulativeTracks`，只有累计的来源是 `tracks`）每一项的歌曲键，按原顺序。
    let aggregateKeys: [String]
}

/// 累计次数的来源在「全部时间」里比本机多出来的次数。一首歌一条记录加一个次数，不逐次展开。
struct MergedListeningCountedEntry: Sendable, Equatable {
    let entry: PlayHistoryStore.Entry
    let count: Int
}

/// 累计次数里「多出来的」那几次，按统计页的汇总、常听、榜单要的样子摆好。
struct MergedListeningExtraPlays {
    /// 每首歌多出来的次数（第一次已经由 `undated` 里那条记录算了）。
    var events: [HomeListeningEvent] = []
    var byGroup: [String: Int] = [:]
    var total = 0

    func adding(to summary: PlayHistoryStore.Summary) -> PlayHistoryStore.Summary {
        PlayHistoryStore.Summary(
            totalPlays: summary.totalPlays + total, totalSec: summary.totalSec,
            activeDays: summary.activeDays, uniqueSongs: summary.uniqueSongs
        )
    }
}

/// 合并的结果：本机历史之外还要算进去的那部分。本机历史本身原样不动，这里不产生也不写回任何本机记录。
///
/// 这些 `Entry` 只活在一次统计计算里，不进 `PlayHistoryStore`，所以不会写进 `play_history.json`，
/// 也不会经 CloudKit 传到别的设备。
struct MergedListeningAssembly: Sendable, Equatable {
    /// 有时间的、没有对应本机记录的服务端播放（别的 App、别的设备、本机历史之前、本机没开历史时的播放）。
    var serverEntries: [PlayHistoryStore.Entry] = []
    /// 只有累计次数的来源在「全部时间」里比本机多出来的次数。日期取这首歌最近一次播放的时间，
    /// 只用来排名和计数；不进热力图和按天、按小时的图。
    var undated: [MergedListeningCountedEntry] = []
    /// 范围内没有听歌时长的服务端播放条数。大于零时总时长只覆盖有时长的播放，页面上要说明。
    var unknownDurationPlays = 0
    /// 有来源只给累计次数：时间相关的图和范围里没有它的播放。
    var includesCountOnlyServer = false

    var hasPlays: Bool { !serverEntries.isEmpty || !undated.isEmpty }

    /// 首页排行用的事件：累计次数每首歌一条，带次数。
    var undatedEvents: [HomeListeningEvent] {
        undated.map { $0.entry.listeningEvent.weighted($0.count) }
    }

    func undatedExtraPlays(songKeys: [String: String]) -> MergedListeningExtraPlays {
        var extra = MergedListeningExtraPlays()
        for item in undated where item.count > 1 {
            extra.events.append(item.entry.listeningEvent.weighted(item.count - 1))
            extra.byGroup[songKeys[item.entry.songID] ?? item.entry.songID, default: 0] += item.count - 1
            extra.total += item.count - 1
        }
        return extra
    }
}

enum MergedListeningAssembler {
    /// - Parameters:
    ///   - localMusic: 本机历史里的音乐记录（已经按内容分类筛过）。
    ///   - windowStart: 只把这个时间之后的服务端播放转成统计记录（在准备好的列表里二分取窗口）；
    ///     nil 表示全部时间，这时才会补上累计次数比合并后多出来的次数。服务端快照可以有一百万条，
    ///     所以别的范围只转页面要画的那一段。
    ///   - unknownDurationFrom: 统计「没有时长的播放」的起点。
    /// 可被取消；取消时抛 `CancellationError`。
    nonisolated static func assemble(
        localMusic: [PlayHistoryStore.Entry],
        servers: [MergedListeningServerInput],
        windowStart: Date?,
        unknownDurationFrom: Date?
    ) throws -> MergedListeningAssembly {
        var result = MergedListeningAssembly()
        let countedFrom = (unknownDurationFrom ?? windowStart)?.timeIntervalSince1970
        var keptCountBySong: [String: Int] = [:]

        for server in servers {
            if server.payload.temporalDetail != .events {
                if server.payload.tracks.contains(where: { $0.playCount > 0 }) { result.includesCountOnlyServer = true }
                continue
            }
            let index = server.prepared.plays
            let start = windowStart.map { index.firstPosition(atOrAfter: $0.timeIntervalSince1970) } ?? 0
            let plays = try index.plays(from: start)
            var localPlays: [MergedListeningHistory.LocalPlay] = []
            if !plays.isEmpty {
                let songs = Set(plays.lazy.map(\.songKey))
                for entry in localMusic where songs.contains(entry.songID) {
                    localPlays.append(.init(
                        songKey: entry.songID, start: entry.playedAt.timeIntervalSince1970,
                        listenedSeconds: entry.listenedSec, trackLength: entry.content?.duration
                    ))
                }
            }
            let kept = try MergedListeningHistory.serverPlaysToKeep(local: localPlays, server: plays)
            result.serverEntries.reserveCapacity(result.serverEntries.count + kept.keptRefs.count)
            for (position, ref) in kept.keptRefs.enumerated() {
                if position.isMultiple(of: 4096) { try Task.checkCancellation() }
                let event = server.payload.events[Int(index.eventPositions[ref])]
                let songID = index.songKey(at: ref)
                result.serverEntries.append(Self.entry(
                    songID: songID, title: event.title, artist: event.artist, album: event.album,
                    playedAt: event.playedAt, listenedSeconds: event.listenedSeconds,
                    sourceID: server.sourceID, content: event.content
                ))
                if event.listenedSeconds == nil, event.playedAt.timeIntervalSince1970 >= countedFrom ?? -.infinity {
                    result.unknownDurationPlays += 1
                }
                if windowStart == nil { keptCountBySong[songID, default: 0] += 1 }
            }
        }
        guard windowStart == nil else { return result }

        // 全部时间：累计次数里有的，一首歌取「合并后的次数」和「服务端累计次数」中大的，不相加。
        var mergedCounts = keptCountBySong
        for entry in localMusic { mergedCounts[entry.songID, default: 0] += 1 }
        var serverCounts: [String: Int] = [:]
        var representative: [String: (item: ServerListeningTrackAggregate, sourceID: String)] = [:]
        for server in servers {
            let aggregates = server.payload.temporalDetail == .events
                ? (server.payload.cumulativeTracks ?? []) : server.payload.tracks
            for (position, item) in aggregates.enumerated() where item.playCount > 0 {
                if position.isMultiple(of: 4096) { try Task.checkCancellation() }
                let songID = server.prepared.aggregateKeys[position]
                serverCounts[songID, default: 0] += item.playCount
                if let current = representative[songID]?.item,
                   (current.lastPlayedAt ?? .distantPast).timeIntervalSinceReferenceDate >= (item.lastPlayedAt ?? .distantPast).timeIntervalSinceReferenceDate { continue }
                representative[songID] = (item, server.sourceID)
            }
        }
        for (songID, missing) in MergedListeningHistory.allTimeExcess(serverCounts: serverCounts, mergedCounts: mergedCounts) {
            try Task.checkCancellation()
            // 没有最近播放时间的放不进任何一天，也就不好排名次的先后，这样的不补。
            guard let pick = representative[songID], let lastPlayedAt = pick.item.lastPlayedAt else { continue }
            let item = pick.item
            result.undated.append(MergedListeningCountedEntry(
                entry: Self.entry(
                    songID: songID, title: item.title, artist: item.artist, album: item.album,
                    playedAt: lastPlayedAt, listenedSeconds: nil, sourceID: pick.sourceID, content: item.content
                ),
                count: missing
            ))
        }
        return result
    }

    /// 服务端的一次播放换成统计计算用的记录。服务端只给音乐（`musicPayload` 已经筛过），所以内容类别直接记音乐，
    /// 不再逐条去曲库查分类。
    nonisolated private static func entry(
        songID: String, title: String, artist: String?, album: String?, playedAt: Date,
        listenedSeconds: TimeInterval?, sourceID: String, content: ServerListeningContent?
    ) -> PlayHistoryStore.Entry {
        PlayHistoryStore.Entry(
            songID: songID, songTitle: title, artistName: artist ?? "", albumTitle: album ?? "",
            playedAt: playedAt, listenedSec: listenedSeconds ?? 0, sourceID: sourceID,
            content: PlayHistoryStore.Content(
                kind: .music, filePath: content?.filePath, genre: content?.genre,
                serverLibraryID: content?.serverLibraryID, sourceID: sourceID
            )
        )
    }
}
