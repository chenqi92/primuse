import Foundation
import PrimuseKit

/// 「全部」里每个服务端此刻的情况。读不到、还没回来的来源不等于「零次播放」：页面照常显示已知的部分，
/// 在这里标出这个来源没算进去或者是旧数据。
struct MergedListeningSourceStatus: Equatable, Sendable, Identifiable {
    enum Kind: Equatable, Sendable {
        /// 有快照，是新的。
        case ready
        /// 有快照，但过期了、或者刷新失败后留着旧的。
        case stale(Set<ServerListeningStatsStaleReason>)
        /// 还没有快照，正在读（或马上就读）。
        case loading
        /// 还没有快照，读取失败。
        case unavailable
    }

    let id: String
    let name: String
    let kind: Kind

    nonisolated static func classify(
        hasSnapshot: Bool, isRefreshing: Bool, hasError: Bool, staleReasons: Set<ServerListeningStatsStaleReason>
    ) -> Kind {
        if hasSnapshot { return staleReasons.isEmpty ? .ready : .stale(staleReasons) }
        if hasError && !isRefreshing { return .unavailable }
        return .loading
    }

    /// 要给用户看的一句话；一切正常的来源不出声。文字沿用服务端统计页已有的几条。
    var message: String? {
        switch kind {
        case .ready:
            return nil
        case .loading:
            return String(localized: "stats_server_loading")
        case .unavailable:
            return String(localized: "stats_server_unavailable_title")
        case .stale(let reasons):
            let order: [ServerListeningStatsStaleReason] = [.expired, .clockChanged, .recoveredBackup, .refreshFailed]
            return order.filter(reasons.contains).map { reason in
                switch reason {
                case .expired: String(localized: "stats_server_stale_expired")
                case .clockChanged: String(localized: "stats_server_stale_clock")
                case .recoveredBackup: String(localized: "stats_server_stale_backup")
                case .refreshFailed: String(localized: "stats_server_stale_refresh")
                }
            }.joined(separator: " · ")
        }
    }
}

/// 页面上「全部」下面要说明的几件事。
struct MergedListeningNotes: Equatable, Sendable {
    var statuses: [MergedListeningSourceStatus] = []
    /// 有来源只给累计次数。
    var includesCountOnlyServer = false
    /// 有没有听歌时长的服务端播放算在次数里。
    var hasUnknownDuration = false

    var isEmpty: Bool {
        statuses.allSatisfy { $0.message == nil } && !includesCountOnlyServer && !hasUnknownDuration
    }

    /// 首页排行卡底下那行说明后面接的一段。
    func scopeSuffix() -> String {
        var parts: [String] = statuses.compactMap { status in
            status.message.map { "\(status.name): \($0)" }
        }
        if includesCountOnlyServer { parts.append(String(localized: "stats_merged_note_counts_only")) }
        if hasUnknownDuration { parts.append(String(localized: "stats_merged_note_duration")) }
        return parts.joined(separator: " · ")
    }
}

/// 服务端播放里没有服务端给的歌曲 ID 时，按「文件名去扩展名 = 远端曲目 ID」认本来源的歌。
/// 只读 (id, 路径) 两列，不把整首歌读出来；注入一个替身就能数目录被遍历了几次。
protocol ServerListeningRemoteIDResolving: Sendable {
    /// 远端曲目 ID 对应的曲库歌曲 ID（只含 `remoteIDs` 里认得出的）；读不了目录时返回 nil。
    func songIDs(forRemoteTrackIDs remoteIDs: Set<String>, sourceID: String) async -> [String: String]?
}

struct CatalogRemoteIDResolver: ServerListeningRemoteIDResolving {
    let reader: LibraryCatalogReader

    func songIDs(forRemoteTrackIDs remoteIDs: Set<String>, sourceID: String) async -> [String: String]? {
        try? await reader.read { [remoteIDs] catalog -> [String: String] in
            var found: [String: String] = [:]
            try catalog.forEachSongIdentity(LibrarySongScope(sourceID: sourceID)) { _, id, filePath in
                let remoteID = ((filePath as NSString).lastPathComponent as NSString).deletingPathExtension
                if remoteIDs.contains(remoteID), found[remoteID] == nil { found[remoteID] = id }
                return true
            }
            return found
        }
    }
}

/// 每个来源一份、按快照身份和目录成员版本缓存的「准备好的服务端播放」。换一份快照就丢掉旧的，
/// 每个来源始终只留一代。统计页和首页卡片共用它，所以曲库没变、快照没变时，
/// 本机每多听一首歌触发的重算不会再碰目录，也不会再把上百万条播放重新认一遍、重新排一遍。
actor MergedListeningPreparedCache {
    static let shared = MergedListeningPreparedCache()

    private struct Generation {
        let identity: String
        /// 认歌时用过目录；只有这时目录成员变了才要重做。
        let membership: Int?
        let prepared: MergedListeningPreparedServer
    }

    private var generations: [String: Generation] = [:]
    private(set) var buildCount = 0

    func prepared(
        sourceID: String, identity: String, membership: Int, payload: ServerListeningStatsPayload,
        resolver: (any ServerListeningRemoteIDResolving)?
    ) async -> MergedListeningPreparedServer? {
        if let cached = generations[sourceID], cached.identity == identity,
           cached.membership == nil || cached.membership == membership {
            return cached.prepared
        }
        let aggregates = payload.temporalDetail == .events ? (payload.cumulativeTracks ?? []) : payload.tracks
        var wanted = Set<String>()
        for event in payload.events where (event.content?.songID ?? "").isEmpty { wanted.insert(event.remoteTrackID) }
        for item in aggregates where (item.content?.songID ?? "").isEmpty { wanted.insert(item.remoteTrackID) }
        wanted.remove("")
        let stems: [String: String]
        if wanted.isEmpty {
            stems = [:]
        } else {
            guard let resolver, let found = await resolver.songIDs(forRemoteTrackIDs: wanted, sourceID: sourceID) else { return nil }
            stems = found
        }
        func key(_ remoteID: String, _ content: ServerListeningContent?) -> String {
            if let id = content?.songID, !id.isEmpty { return id }
            return stems[remoteID] ?? "\(sourceID):\(remoteID)"
        }
        guard !Task.isCancelled,
              let plays = try? ServerListeningPlayIndex(events: payload.events, songKey: { key($0.remoteTrackID, $0.content) })
        else { return nil }
        let prepared = MergedListeningPreparedServer(
            plays: plays, aggregateKeys: aggregates.map { key($0.remoteTrackID, $0.content) }
        )
        generations[sourceID] = Generation(identity: identity, membership: wanted.isEmpty ? nil : membership, prepared: prepared)
        buildCount += 1
        return prepared
    }

    func dropAll() {
        generations.removeAll()
    }
}

/// 每个来源从「全部」发起的后台刷新成败的记录，给退避用（见 `MergedListeningRefreshPolicy`）。
@MainActor
enum MergedListeningRefreshLedger {
    private static var failures: [String: Int] = [:]
    private static var lastAttempt: [String: Date] = [:]

    static func consecutiveFailures(_ sourceID: String) -> Int { failures[sourceID] ?? 0 }

    static func secondsSinceLastAttempt(_ sourceID: String, now: Date = Date()) -> TimeInterval {
        lastAttempt[sourceID].map { now.timeIntervalSince($0) } ?? .infinity
    }

    static func began(_ sourceID: String, now: Date = Date()) { lastAttempt[sourceID] = now }

    static func finished(_ sourceID: String, failed: Bool) {
        failures[sourceID] = failed ? (failures[sourceID] ?? 0) + 1 : nil
    }
}

/// 「全部」用到的服务端快照。只用统计页和首页已经在用的读法：先给磁盘上的快照，
/// 缺失或过期时按服务端统计服务的退避规则在后台刷新，一个来源同时只有一个在飞的请求；
/// 这里不另外发任何请求，也不等网络。
@MainActor
enum MergedListeningServers {
    struct Gathered {
        var servers: [(source: MusicSource, payload: ServerListeningStatsPayload, identity: String)] = []
        var statuses: [MergedListeningSourceStatus] = []
        /// 每个已有快照的来源的「快照 ID@取回时间」：它变了就要重算。
        var identity: [String] { servers.map(\.identity) }
    }

    static func membershipRevision(of library: MusicLibrary) -> Int {
        library.catalogHost.map { Int(truncatingIfNeeded: $0.revisions.membership) } ?? library.visibleSongCollectionRevision
    }

    static func gather(
        sources: [MusicSource], stats: ServerListeningStatsService?,
        surface: MergedListeningRefreshPolicy.Surface,
        isOnUnmeteredNetwork: Bool = NetworkMonitor.shared.isOnUnmeteredNetwork
    ) async -> Gathered {
        var gathered = Gathered()
        guard let stats else { return gathered }
        for source in sources {
            if stats.musicPayload(for: source) == nil {
                _ = await stats.loadCachedIfNeeded(for: source)
                guard !Task.isCancelled else { return gathered }
            }
            // 刷新一次要把整份历史重新下载。首页上的「全部」是默认而不是用户的选择，只在不计流量的网络上刷，
            // 连续失败的来源按次数拉长间隔；统计页是用户主动打开的。
            if MergedListeningRefreshPolicy.allowsBackgroundRefresh(
                choice: .all, surface: surface, isOnUnmeteredNetwork: isOnUnmeteredNetwork,
                consecutiveFailures: MergedListeningRefreshLedger.consecutiveFailures(source.id),
                sinceLastAttempt: MergedListeningRefreshLedger.secondsSinceLastAttempt(source.id)
            ), stats.shouldRefreshInBackground(for: source) {
                MergedListeningRefreshLedger.began(source.id)
                // 不跟着页面的任务一起取消，也不等它：页面先用已有的数据画出来，快照到了再更新。
                Task { @MainActor in
                    await stats.refreshSourceSnapshot(source)
                    let state = stats.state(for: source)
                    MergedListeningRefreshLedger.finished(
                        source.id, failed: state.errorMessage != nil || state.staleReasons.contains(.refreshFailed)
                    )
                }
            }
            let state = stats.state(for: source)
            let payload = stats.musicPayload(for: source)
            gathered.statuses.append(MergedListeningSourceStatus(
                id: source.id, name: source.name,
                kind: MergedListeningSourceStatus.classify(
                    hasSnapshot: payload != nil, isRefreshing: state.isRefreshing,
                    hasError: state.errorMessage != nil, staleReasons: state.staleReasons
                )
            ))
            if let payload, let snapshot = state.snapshot {
                gathered.servers.append((source, payload, "\(snapshot.id)@\(snapshot.fetchedAt.timeIntervalSince1970)"))
            }
        }
        return gathered
    }

    /// 每个服务端准备好的播放列表（缓存命中时不做任何事）。目录读不了而又需要它时返回 nil：
    /// 认不出歌就合并会把同一次收听算两遍，所以这一轮不合并。
    static func inputs(
        for servers: [(source: MusicSource, payload: ServerListeningStatsPayload, identity: String)],
        resolver: (any ServerListeningRemoteIDResolving)?,
        membership: Int,
        cache: MergedListeningPreparedCache = .shared
    ) async -> [MergedListeningServerInput]? {
        var inputs: [MergedListeningServerInput] = []
        for (source, payload, identity) in servers {
            guard let prepared = await cache.prepared(
                sourceID: source.id, identity: identity, membership: membership, payload: payload, resolver: resolver
            ) else { return nil }
            inputs.append(MergedListeningServerInput(sourceID: source.id, payload: payload, prepared: prepared))
        }
        return inputs
    }
}

/// 统计里出现过的曲目在曲库里对应的歌（流式遍历目录，只留认得出的，不把整库读进内存）。
/// 首页的服务端榜原来在视图里自己做这件事，现在两处共用。
enum ServerListeningSongLookup {
    /// 目录读不了时返回 nil（统计里没有任何曲目时不用读，返回空）。
    static func matchedSongs(
        reader: LibraryCatalogReader?, payload: ServerListeningStatsPayload, sourceID: String
    ) async -> [Song]? {
        var wantedIDs = Set<String>()
        var wantedRemoteIDs = Set<String>()
        for item in payload.tracks + (payload.cumulativeTracks ?? []) {
            if let id = item.content?.songID, !id.isEmpty { wantedIDs.insert(id) }
            if !item.remoteTrackID.isEmpty { wantedRemoteIDs.insert(item.remoteTrackID) }
        }
        for event in payload.events {
            if let id = event.content?.songID, !id.isEmpty { wantedIDs.insert(id) }
            if !event.remoteTrackID.isEmpty { wantedRemoteIDs.insert(event.remoteTrackID) }
        }
        if wantedIDs.isEmpty, wantedRemoteIDs.isEmpty { return [] }
        guard let reader else { return nil }
        return try? await reader.read({ [wantedIDs, wantedRemoteIDs] catalog -> [Song] in
            var found: [Song] = []
            try catalog.forEachSong(.visible) { _, song in
                if wantedIDs.contains(song.id) {
                    found.append(song)
                } else if song.sourceID == sourceID {
                    let remoteID = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
                    if wantedRemoteIDs.contains(remoteID) { found.append(song) }
                }
                return true
            }
            return found
        })
    }
}
