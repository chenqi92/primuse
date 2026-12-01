import Foundation
import Observation
import PrimuseKit

extension ShufflePreference {
    /// 设置页、播放页长按菜单与电视设置里的档位名。
    var displayName: String {
        switch self {
        case .uniform: String(localized: "shuffle_preference_uniform")
        case .frequentSongs: String(localized: "shuffle_preference_frequent_songs")
        case .rareSongs: String(localized: "shuffle_preference_rare_songs")
        case .frequentArtists: String(localized: "shuffle_preference_frequent_artists")
        case .rareArtists: String(localized: "shuffle_preference_rare_artists")
        }
    }
}

/// 按抽歌偏好排随机顺序时用的一份快照(#332)。只是值, 可以带进后台任务里给整库请求排序。
struct ShuffleWeighting: Sendable {
    let preference: ShufflePreference
    let counts: ShufflePlayCounts
    let smartSignals: SmartShuffleSignals

    init(
        preference: ShufflePreference,
        counts: ShufflePlayCounts,
        smartSignals: SmartShuffleSignals = .empty
    ) {
        self.preference = preference
        self.counts = counts
        self.smartSignals = smartSignals
    }

    var libraryQueueRequestWeighting: LibraryQueueRequestWeighting {
        LibraryQueueRequestWeighting(preference: preference, counts: counts, smartSignals: smartSignals)
    }

    static func candidate(for song: Song, resolver: inout ShuffleArtistKeyResolver) -> ShuffleCandidate {
        ShuffleCandidate(
            songID: song.id,
            artistKey: resolver.artistKey(artistName: song.artistName, artistID: song.artistID),
            serverPlayCount: song.serverPlayCount
        )
    }

    /// 每个元素的权重; 找不到歌的按没播放过算。
    func weights<Element>(_ elements: [Element], song: (Element) -> Song?) -> [Double] {
        var resolver = ShuffleArtistKeyResolver()
        return elements.map { weight(of: song($0), resolver: &resolver) }
    }

    func shuffled<Element>(_ elements: [Element], song: (Element) -> Song?) -> [Element] {
        var generator = SystemRandomNumberGenerator()
        return shuffled(elements, song: song, using: &generator)
    }

    /// 同上, 随机数由调用方给(整库请求的测试要模型在与不在两条路用同一个随机源)。
    func shuffled<Element, G: RandomNumberGenerator>(
        _ elements: [Element], song: (Element) -> Song?, using generator: inout G
    ) -> [Element] {
        guard elements.count > 1 else { return elements }
        let elementWeights = weights(elements, song: song)
        return WeightedShufflePolicy.shuffled(
            Array(elements.indices),
            weight: { elementWeights[$0] },
            using: &generator
        ).map { elements[$0] }
    }

    /// 找不到的歌、没播放过的歌的权重。
    var defaultWeight: Double {
        WeightedShufflePolicy.weight(of: nil, preference: preference, counts: counts)
    }

    /// 一首歌的权重, 与 `weights(_:song:)` 同一算法; 整库请求在目录上逐首遍历时用,
    /// 同一个 `resolver` 跨整趟复用(它只缓存占位署名的判断)。
    func weight(of song: Song?, resolver: inout ShuffleArtistKeyResolver) -> Double {
        let candidate = song.map { Self.candidate(for: $0, resolver: &resolver) }
        let base = WeightedShufflePolicy.weight(of: candidate, preference: preference, counts: counts)
        guard let song, smartSignals.hasAnySignals else { return base }
        return base * smartSignals.multiplier(
            songID: song.id,
            artistKey: candidate?.artistKey,
            albumID: song.albumID,
            preference: preference
        )
    }

    /// 同 `shuffled(ids:lookup:)`, 权重事先算好: `sparseWeights` 只记与 `defaultWeight` 不同的歌,
    /// 其余按默认权重。目录上的整库请求用(不为整库建查找表)。
    func shuffled(ids: [String], sparseWeights: [String: Double]) -> [String] {
        var generator = SystemRandomNumberGenerator()
        return shuffled(ids: ids, sparseWeights: sparseWeights, using: &generator)
    }

    func shuffled<G: RandomNumberGenerator>(
        ids: [String], sparseWeights: [String: Double], using generator: inout G
    ) -> [String] {
        guard ids.count > 1 else { return ids }
        let fallback = defaultWeight
        let elementWeights = ids.map { sparseWeights[$0] ?? fallback }
        return WeightedShufflePolicy.shuffled(
            Array(ids.indices),
            weight: { elementWeights[$0] },
            using: &generator
        ).map { ids[$0] }
    }
}

/// 随机播放加权用的播放次数(#332)。一首歌取本机听歌记录与音乐服务器记下的次数中较大的那个,
/// 歌手按名下各首累加(见 `ShufflePlayCounts`)。
///
/// 本机记录只留最近 5000 条, 更早的在年归档里(`PlayHistoryArchiver`, 只有 iPhone / iPad / Mac 有):
/// 归档要读文件, 第一次用到时在后台读一遍, 读好之前先只按本机记录算。电视只按本机记录。
/// 只读不登记观察的曲库入口, 播放器在视图取值的过程中排下一轮随机时, 不会让视图跟着曲库变动重算。
@MainActor
final class ShufflePlayCountStore {
    static let shared = ShufflePlayCountStore()

    private struct CacheKey: Equatable {
        let historyVersion: UInt64
        let archiveGeneration: UInt64
        let library: ObjectIdentifier?
        let libraryRevision: UInt64?
        let serverCatalogRevision: Int64?
    }

    private struct WeakLibrary {
        weak var value: MusicLibrary?
    }

    private var cached: (key: CacheKey, counts: ShufflePlayCounts)?
    /// 服务器上有播放次数的那些歌, 曲库换一版才重新扫。
    private var serverCounted: (library: ObjectIdentifier, revision: UInt64, songs: [ShuffleCandidate])?
    /// 同上, 歌曲模型不在内存里时从曲库目录读出的那份(顺带缓存大专辑曲目数; P1 / U13)。
    private var serverCountedFromTheCatalog: [
        ObjectIdentifier: (
            library: WeakLibrary,
            revision: Int64,
            songs: [ShuffleCandidate],
            oversizedAlbums: [String: Int]
        )
    ] = [:]
    private struct SmartSignalsKey: Equatable {
        let historyVersion: UInt64
        let bucket: Int64
        let libraryRevision: UInt64?
        let membershipRevision: UInt64?
        let catalogRevision: Int64?
    }

    private var smartSignalsCache: [
        ObjectIdentifier: (library: WeakLibrary, key: SmartSignalsKey, signals: SmartShuffleSignals)
    ] = [:]
    private var smartSignalsRefresh: [
        ObjectIdentifier: (library: WeakLibrary, key: SmartSignalsKey, task: Task<Void, Never>)
    ] = [:]
    /// 各曲库在途的那次从目录读服务器播放次数(`refreshCatalogServerCountsIfNeeded`)。
    private var catalogServerCountsRefresh: [ObjectIdentifier: (library: WeakLibrary, task: Task<Void, Never>)] = [:]
    #if !os(tvOS)
    /// 已经挂上就绪/目录变更观察的曲库实例(弱引用校验,旧实例析构后同地址的新实例仍会重新挂载)。
    private var observedLibraries: [ObjectIdentifier: WeakLibrary] = [:]
    #endif
    /// 歌曲模型不在内存里时, 本机有播放次数的歌按 id 问过曲库目录的结果(值为 nil: 不在可见曲库里)。
    /// 每放一首只多查新出现的那几首, 不把听歌记录里的几千首重新按 id 查一遍。条数以听歌记录为界。
    private var localCandidatesWithoutTheModel: (
        library: ObjectIdentifier, revision: UInt64, candidates: [String: ShuffleCandidate?]
    )?
    private var archiveGeneration: UInt64 = 0
    #if !os(tvOS)
    /// 年归档里、本机记录之外的播放次数。清空听歌记录(也可能是别的设备清的)之后要重读。
    private var archived: (clearedAt: Date?, counts: [String: Int])?
    private var archiveLoad: (clearedAt: Date?, task: Task<Void, Never>)?
    #endif

    private init() {}

    /// 用户的抽歌偏好(#332)换成的加权快照。
    /// 完全随机(`.uniform`)始终为 nil, 保持纯均匀 `shuffled()`; 加权档位叠加后台预热好的隐式质量信号。
    func weighting(for preference: ShufflePreference, library: MusicLibrary?) -> ShuffleWeighting? {
        guard preference != .uniform else { return nil }
        let signals = cachedSmartSignals(for: library)
        return ShuffleWeighting(preference: preference, counts: playCounts(library: library), smartSignals: signals)
    }

    /// 同步读取已缓存的隐式信号(主线程 O(1), 不做历史遍历、不按 id 查库、不建大集合);
    /// 缓存未命中或过期时在后台异步计算并写回缓存。
    func cachedSmartSignals(
        for library: MusicLibrary?,
        history: PlayHistoryStore = .shared,
        now: Date = Date()
    ) -> SmartShuffleSignals {
        guard let library else { return .empty }
        let identity = ObjectIdentifier(library)
        let key = smartSignalsKey(for: library, history: history, now: now)
        if let entry = smartSignalsCache[identity], entry.library.value === library {
            if entry.key == key { return entry.signals }
            refreshSmartSignalsIfNeeded(for: library, history: history, now: now)
            return entry.signals
        }
        refreshSmartSignalsIfNeeded(for: library, history: history, now: now)
        if let oversized = catalogServerCounts(for: library)?.oversizedAlbums, !oversized.isEmpty {
            return SmartShuffleSignals(oversizedAlbumTrackCounts: oversized)
        }
        return .empty
    }

    /// 在主线程外计算并缓存隐式信号(近期播放冷却、大专辑曲目衰减、喜欢查询闭包)。
    @discardableResult
    func prepareSmartSignals(
        for library: MusicLibrary,
        catalog: LibraryCatalog? = nil,
        history: PlayHistoryStore = .shared,
        now: Date = Date()
    ) async -> SmartShuffleSignals {
        let identity = ObjectIdentifier(library)
        let key = smartSignalsKey(for: library, history: history, now: now)
        if let entry = smartSignalsCache[identity], entry.library.value === library, entry.key == key {
            return entry.signals
        }
        let bucketSeconds: TimeInterval = 600
        let referenceTimestamp = Double(key.bucket) * bucketSeconds
        let entriesSnapshot = history.entries
        let likedIDsSnapshot = library.playlistSongIDs[MusicLibrary.likedSongsPlaylistID] ?? []
        let resolvedCatalog = catalog ?? library.authoritativeCatalogLookup?.catalog ?? library.lookupOutsideTheModel?.catalog
        let cachedOversized = catalogServerCounts(for: library)?.oversizedAlbums
        let weakLibrary = WeakLibrary(value: library)

        let built = await Task.detached(priority: .userInitiated) {
            Self.computeSmartSignalsOffMain(
                entries: entriesSnapshot,
                likedIDs: likedIDsSnapshot,
                referenceTimestamp: referenceTimestamp,
                catalog: resolvedCatalog,
                cachedOversizedAlbums: cachedOversized
            )
        }.value

        var finalSignals = built.signals
        if resolvedCatalog == nil, !built.unresolvedArtistSongIDs.isEmpty, let liveLibrary = weakLibrary.value {
            var resolver = ShuffleArtistKeyResolver()
            var artistTimes = finalSignals.recency.artistLastPlayedAt
            for (songID, ts) in built.unresolvedArtistSongIDs {
                guard let song = liveLibrary.unobservedVisibleSong(id: songID),
                      let artistKey = resolver.artistKey(artistName: song.artistName, artistID: song.artistID) else {
                    continue
                }
                if let existing = artistTimes[artistKey] {
                    if ts > existing { artistTimes[artistKey] = ts }
                } else {
                    artistTimes[artistKey] = ts
                }
            }
            finalSignals.recency = SmartShuffleRecency(
                songLastPlayedAt: finalSignals.recency.songLastPlayedAt,
                artistLastPlayedAt: artistTimes,
                referenceTimestamp: referenceTimestamp
            )
        }

        if let liveLibrary = weakLibrary.value {
            storeSmartSignals(library: liveLibrary, key: key, signals: finalSignals)
        }
        return finalSignals
    }

    private func refreshSmartSignalsIfNeeded(
        for library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        now: Date = Date()
    ) {
        let identity = ObjectIdentifier(library)
        let key = smartSignalsKey(for: library, history: history, now: now)
        if let entry = smartSignalsCache[identity], entry.library.value === library, entry.key == key {
            return
        }
        if let inflight = smartSignalsRefresh[identity],
           inflight.library.value === library,
           inflight.key == key {
            return
        }
        smartSignalsRefresh[identity]?.task.cancel()
        let weakRef = WeakLibrary(value: library)
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, let current = self.smartSignalsRefresh[identity],
                   current.library.value == nil || (current.library.value === weakRef.value && current.key == key) {
                    self.smartSignalsRefresh.removeValue(forKey: identity)
                }
            }
            guard let self, let liveLibrary = weakRef.value else { return }
            _ = await self.prepareSmartSignals(for: liveLibrary, history: history, now: now)
        }
        smartSignalsRefresh[identity] = (weakRef, key, task)
    }

    private func smartSignalsKey(
        for library: MusicLibrary,
        history: PlayHistoryStore,
        now: Date
    ) -> SmartSignalsKey {
        let bucket = Int64(floor(now.timeIntervalSince1970 / 600))
        return SmartSignalsKey(
            historyVersion: history.playCountsVersion,
            bucket: bucket,
            libraryRevision: library.musicSongsRevision,
            membershipRevision: library.playlistMembershipRevision,
            catalogRevision: catalogServerCounts(for: library)?.revision
        )
    }

    private func storeSmartSignals(
        library: MusicLibrary,
        key: SmartSignalsKey,
        signals: SmartShuffleSignals
    ) {
        let identity = ObjectIdentifier(library)
        smartSignalsCache = smartSignalsCache.filter { $0.value.library.value != nil }
        if smartSignalsCache[identity]?.library.value !== library,
           smartSignalsCache.count >= 8,
           let evicted = smartSignalsCache.keys.first {
            smartSignalsCache.removeValue(forKey: evicted)
        }
        smartSignalsCache[identity] = (WeakLibrary(value: library), key, signals)
    }

    private nonisolated static func computeSmartSignalsOffMain(
        entries: [PlayHistoryStore.Entry],
        likedIDs: [String],
        referenceTimestamp: TimeInterval,
        catalog: LibraryCatalog?,
        cachedOversizedAlbums: [String: Int]?
    ) -> (signals: SmartShuffleSignals, unresolvedArtistSongIDs: [String: TimeInterval]) {
        let songCutoff = referenceTimestamp - SmartShuffleRecency.songHorizonSeconds
        let artistCutoff = referenceTimestamp - SmartShuffleRecency.artistHorizonSeconds
        let futureSlack = referenceTimestamp + 300

        var songTimes: [String: TimeInterval] = [:]
        var recentArtistSongTimes: [String: TimeInterval] = [:]
        for entry in entries {
            let ts = entry.playedAt.timeIntervalSince1970
            if ts < songCutoff { break }
            guard ts.isFinite, ts <= futureSlack else { continue }
            if let existing = songTimes[entry.songID] {
                if ts > existing { songTimes[entry.songID] = ts }
            } else {
                songTimes[entry.songID] = ts
            }
            if ts > artistCutoff {
                if let existing = recentArtistSongTimes[entry.songID] {
                    if ts > existing { recentArtistSongTimes[entry.songID] = ts }
                } else {
                    recentArtistSongTimes[entry.songID] = ts
                }
            }
        }

        var artistTimes: [String: TimeInterval] = [:]
        var oversizedAlbums = cachedOversizedAlbums ?? [:]
        var unresolvedArtistSongIDs: [String: TimeInterval] = [:]

        if let catalog {
            let artistIDsToQuery = Array(recentArtistSongTimes.keys)
            let needsOversized = cachedOversizedAlbums == nil
            if !artistIDsToQuery.isEmpty || needsOversized,
               let batch = try? catalog.readingOneVersion({ read in
                   let meta = artistIDsToQuery.isEmpty ? [:] : try read.shuffleArtistMetadata(forIDs: artistIDsToQuery)
                   let albums = needsOversized ? try read.oversizedAlbumTrackCounts() : oversizedAlbums
                   return (meta, albums)
               }) {
                oversizedAlbums = batch.value.1
                var resolver = ShuffleArtistKeyResolver()
                for (songID, ts) in recentArtistSongTimes {
                    guard let meta = batch.value.0[songID],
                          let artistKey = resolver.artistKey(artistName: meta.artistName, artistID: meta.artistID) else {
                        continue
                    }
                    if let existing = artistTimes[artistKey] {
                        if ts > existing { artistTimes[artistKey] = ts }
                    } else {
                        artistTimes[artistKey] = ts
                    }
                }
            }
        } else {
            unresolvedArtistSongIDs = recentArtistSongTimes
        }

        let recency = SmartShuffleRecency(
            songLastPlayedAt: songTimes,
            artistLastPlayedAt: artistTimes,
            referenceTimestamp: referenceTimestamp
        )
        let isLikedLookup: (@Sendable (String) -> Bool)?
        if likedIDs.isEmpty {
            isLikedLookup = nil
        } else {
            let lookupSet = Set(likedIDs)
            isLikedLookup = { lookupSet.contains($0) }
        }
        let signals = SmartShuffleSignals(
            recency: recency,
            isLiked: isLikedLookup,
            oversizedAlbumTrackCounts: oversizedAlbums
        )
        return (signals, unresolvedArtistSongIDs)
    }

    func playCounts(library: MusicLibrary?, history: PlayHistoryStore = .shared) -> ShufflePlayCounts {
        #if !os(tvOS)
        loadArchivedCountsIfNeeded(history: history)
        #endif
        if let library { _ = serverCountedSongs(in: library) }
        let key = CacheKey(
            historyVersion: history.playCountsVersion,
            archiveGeneration: archiveGeneration,
            library: library.map(ObjectIdentifier.init),
            libraryRevision: library?.musicSongsRevision,
            serverCatalogRevision: library.flatMap { catalogServerCounts(for: $0)?.revision }
        )
        if let cached, cached.key == key { return cached.counts }

        let local = localPlayCounts(history: history)
        var counted: [ShuffleCandidate] = []
        if let library {
            counted = serverCountedSongs(in: library)
            var resolver = ShuffleArtistKeyResolver()
            counted.reserveCapacity(counted.count + local.count)
            if library.canAnswerSongLookups || library.authoritativeCatalogLookup != nil {
                let identity = ObjectIdentifier(library)
                let revision = library.musicSongsRevision
                var memo = localCandidatesWithoutTheModel.flatMap {
                    $0.library == identity && $0.revision == revision ? $0.candidates : nil
                } ?? [:]
                for songID in local.keys {
                    if let known = memo[songID] {
                        if let known { counted.append(known) }
                        continue
                    }
                    let candidate = library.unobservedVisibleSong(id: songID).map {
                        ShuffleWeighting.candidate(for: $0, resolver: &resolver)
                    }
                    memo.updateValue(candidate, forKey: songID)
                    if let candidate { counted.append(candidate) }
                }
                let stillAnswers = library.canAnswerSongLookups || library.authoritativeCatalogLookup != nil
                localCandidatesWithoutTheModel = stillAnswers ? (identity, revision, memo) : nil
            } else {
                return cached?.counts ?? ShufflePlayCounts(localCounts: local, countedSongs: counted)
            }
        }
        let counts = ShufflePlayCounts(localCounts: local, countedSongs: counted)
        cached = (key, counts)
        return counts
    }

    func localPlayCounts(history: PlayHistoryStore = .shared) -> [String: Int] {
        var local = history.playCountsBySongID
        #if !os(tvOS)
        loadArchivedCountsIfNeeded(history: history)
        if let archived, archived.clearedAt == history.clearedAt {
            local.merge(archived.counts, uniquingKeysWith: +)
        }
        #endif
        return local
    }

    private func serverCountedSongs(in library: MusicLibrary) -> [ShuffleCandidate] {
        let identity = ObjectIdentifier(library)
        refreshCatalogServerCountsIfNeeded(library)
        if let fromCatalog = catalogServerCounts(for: library) { return fromCatalog.songs }
        if let catalog = library.authoritativeCatalogLookup?.catalog ?? library.lookupOutsideTheModel?.catalog,
           let fresh = try? catalog.readingOneVersion({ read in
               (try read.serverCountedShuffleCandidates(), try read.oversizedAlbumTrackCounts())
           }) {
            storeCatalogServerCounts(
                library: library,
                revision: fresh.revision,
                songs: fresh.value.0,
                oversizedAlbums: fresh.value.1
            )
            return fresh.value.0
        }
        return serverCounted.flatMap { $0.library == identity ? $0.songs : nil } ?? []
    }

    #if !os(tvOS)
    /// 在后台读年归档。已经读好(且清空听歌记录的时刻没变)时什么也不做; 返回的任务可以等它读完。
    @discardableResult
    func loadArchivedCountsIfNeeded(history: PlayHistoryStore = .shared) -> Task<Void, Never>? {
        let clearedAt = history.clearedAt
        if let archived, archived.clearedAt == clearedAt { return nil }
        if let archiveLoad, archiveLoad.clearedAt == clearedAt { return archiveLoad.task }
        // 当年的归档和本机记录有重叠, 按记录 id 去掉已经在本机记录里的。
        let liveIDs = Set(history.entries.map(\.id))
        let task = Task { [weak self] in
            let counts = await Task.detached(priority: .utility) { () -> [String: Int] in
                var counts: [String: Int] = [:]
                for entry in PlayHistoryArchiver.completeHistory(live: [], clearedAt: clearedAt)
                where !liveIDs.contains(entry.id) {
                    counts[entry.songID, default: 0] += 1
                }
                return counts
            }.value
            guard let self else { return }
            if self.archiveLoad?.clearedAt == clearedAt { self.archiveLoad = nil }
            guard history.clearedAt == clearedAt else { return }
            self.archived = (clearedAt, counts)
            self.archiveGeneration &+= 1
        }
        archiveLoad = (clearedAt, task)
        return task
    }
    #endif
}

extension ShufflePlayCountStore {
    /// 同 `weighting(for:library:)`, 给歌曲模型不在内存里的整库请求(P1): 服务器上有播放次数的歌、大专辑规模
    /// 与隐式信号先在主线程外从曲库目录读出来(目录没变就用上次读的); 完全随机(`.uniform`)始终返回 nil。
    func weightingOutsideTheModel(
        for preference: ShufflePreference, library: MusicLibrary, catalog: LibraryCatalog
    ) async -> ShuffleWeighting? {
        guard preference != .uniform else { return nil }
        await readCatalogServerCounts(weakLibrary: WeakLibrary(value: library), catalog: catalog)
        _ = await prepareSmartSignals(for: library, catalog: catalog)
        return weighting(for: preference, library: library)
    }

    /// 服务器上有播放次数的歌与大专辑曲目数从曲库目录一次读出(主线程外); 目录的修订号没变就用上次读的。
    /// 只持弱引用跨过后台读取边界,避免悬空预热任务阻止曲库实例及时析构。
    private func readCatalogServerCounts(weakLibrary: WeakLibrary, catalog: LibraryCatalog) async {
        let known = weakLibrary.value.flatMap { catalogServerCounts(for: $0) }
        let read = await Task.detached(priority: .userInitiated) { () -> (revision: Int64, songs: [ShuffleCandidate], oversizedAlbums: [String: Int])? in
            guard let revision = try? catalog.revision() else { return nil }
            if let known, known.revision == revision {
                return (revision, known.songs, known.oversizedAlbums)
            }
            guard let fresh = try? catalog.readingOneVersion({ read in
                (try read.serverCountedShuffleCandidates(), try read.oversizedAlbumTrackCounts())
            }) else { return nil }
            return (fresh.revision, fresh.value.0, fresh.value.1)
        }.value
        if let read, let library = weakLibrary.value {
            storeCatalogServerCounts(
                library: library,
                revision: read.revision,
                songs: read.songs,
                oversizedAlbums: read.oversizedAlbums
            )
            _ = await prepareSmartSignals(for: library, catalog: catalog)
        }
    }

    fileprivate func storeCatalogServerCounts(
        library: MusicLibrary,
        revision: Int64,
        songs: [ShuffleCandidate],
        oversizedAlbums: [String: Int]
    ) {
        let identity = ObjectIdentifier(library)
        serverCountedFromTheCatalog = serverCountedFromTheCatalog.filter { $0.value.library.value != nil }
        if serverCountedFromTheCatalog[identity]?.library.value !== library,
           serverCountedFromTheCatalog.count >= 8,
           let evicted = serverCountedFromTheCatalog.keys.first {
            serverCountedFromTheCatalog.removeValue(forKey: evicted)
        }
        serverCountedFromTheCatalog[identity] = (WeakLibrary(value: library), revision, songs, oversizedAlbums)
    }

    #if !os(tvOS)
    /// 曲库挂上目录宿主后登记非阻塞预热(U13):目录版本前进时先在后台读好服务器播放次数。
    func observe(library: MusicLibrary) {
        let identity = ObjectIdentifier(library)
        if observedLibraries[identity]?.value === library { return }
        observedLibraries = observedLibraries.filter { $0.value.value != nil }
        observedLibraries[identity] = WeakLibrary(value: library)
        if serverCountedFromTheCatalog[identity]?.library.value !== library {
            serverCountedFromTheCatalog.removeValue(forKey: identity)
        }
        if let stale = catalogServerCountsRefresh[identity], stale.library.value !== library {
            stale.task.cancel()
            catalogServerCountsRefresh.removeValue(forKey: identity)
        }
        library.catalogHost?.revisions.addListener { [weak self, weak library] _ in
            guard let self, let library else { return false }
            self.warmCatalogServerCountsIfNeeded(library)
            return true
        }
        observeLibraryReadiness(library, identity: identity)
        warmCatalogServerCountsIfNeeded(library)
    }

    private func observeLibraryReadiness(_ library: MusicLibrary, identity: ObjectIdentifier) {
        withObservationTracking {
            _ = library.isReady
            _ = library.isUsable
        } onChange: { [weak self, weak library] in
            Task { @MainActor [weak self, weak library] in
                guard let self else { return }
                guard let library else {
                    if self.observedLibraries[identity]?.value == nil {
                        self.observedLibraries.removeValue(forKey: identity)
                    }
                    if self.serverCountedFromTheCatalog[identity]?.library.value == nil {
                        self.serverCountedFromTheCatalog.removeValue(forKey: identity)
                    }
                    if let inflight = self.catalogServerCountsRefresh[identity], inflight.library.value == nil {
                        inflight.task.cancel()
                        self.catalogServerCountsRefresh.removeValue(forKey: identity)
                    }
                    return
                }
                self.observeLibraryReadiness(library, identity: identity)
                self.warmCatalogServerCountsIfNeeded(library)
            }
        }
    }

    /// 曲库可用或就绪时,在后台非阻塞地预热目录里的服务器播放次数。
    func warmCatalogServerCountsIfNeeded(_ library: MusicLibrary) {
        guard library.isUsable || library.isReady else { return }
        refreshCatalogServerCountsIfNeeded(library)
    }
    #endif

    fileprivate func refreshCatalogServerCountsIfNeeded(_ library: MusicLibrary) {
        let identity = ObjectIdentifier(library)
        if let inflight = catalogServerCountsRefresh[identity] {
            if inflight.library.value === library { return }
            inflight.task.cancel()
            catalogServerCountsRefresh.removeValue(forKey: identity)
        }
        guard let host = library.catalogHost else { return }
        let targetRevision = host.revisions.catalogRevision
        if let known = catalogServerCounts(for: library), targetRevision > 0, known.revision >= targetRevision {
            return
        }
        let weakRef = WeakLibrary(value: library)
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, let current = self.catalogServerCountsRefresh[identity],
                   current.library.value == nil || current.library.value === weakRef.value {
                    self.catalogServerCountsRefresh.removeValue(forKey: identity)
                }
            }
            guard let self, weakRef.value?.catalogHost != nil else { return }
            let deadline = ContinuousClock.now + .seconds(2)
            while let host = weakRef.value?.catalogHost,
                  (!host.revisions.isReadable || host.songLookup() == nil),
                  !host.mirror.readsAreFrozen,
                  ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
                if Task.isCancelled { return }
            }
            if let writes = weakRef.value?.catalogHost?.pendingWrites, writes.pendingCount > 0 {
                _ = await writes.waitUntilAcknowledged(
                    through: writes.lastSequence, timeout: .seconds(2)
                )
            }
            guard !Task.isCancelled,
                  let host = weakRef.value?.catalogHost,
                  host.revisions.isReadable, let catalog = host.songLookup()?.catalog else { return }
            await self.readCatalogServerCounts(weakLibrary: weakRef, catalog: catalog)
        }
        catalogServerCountsRefresh[identity] = (weakRef, task)
    }

    fileprivate func catalogServerCounts(
        for library: MusicLibrary
    ) -> (revision: Int64, songs: [ShuffleCandidate], oversizedAlbums: [String: Int])? {
        guard let entry = serverCountedFromTheCatalog[ObjectIdentifier(library)],
              entry.library.value === library else { return nil }
        return (entry.revision, entry.songs, entry.oversizedAlbums)
    }

    #if DEBUG
    /// 测试用:清空已缓存的播放次数,验证释放后或不装模型启动后的第一次同步加权随机已经拿到预热好的目录次数。
    func resetForTesting() {
        for inflight in catalogServerCountsRefresh.values { inflight.task.cancel() }
        catalogServerCountsRefresh.removeAll()
        for inflight in smartSignalsRefresh.values { inflight.task.cancel() }
        smartSignalsRefresh.removeAll()
        cached = nil
        serverCounted = nil
        serverCountedFromTheCatalog.removeAll()
        smartSignalsCache.removeAll()
        localCandidatesWithoutTheModel = nil
    }

    /// 测试用:只等待自动挂钩自己触发的后台预热落地,测试本身不主动发起预热。
    func waitForAutomaticCatalogWarmForTesting(
        for library: MusicLibrary,
        timeout: Duration = .seconds(3)
    ) async -> Bool {
        let identity = ObjectIdentifier(library)
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if catalogServerCounts(for: library) != nil { return true }
            if let inflight = catalogServerCountsRefresh[identity], inflight.library.value === library {
                await inflight.task.value
                if catalogServerCounts(for: library) != nil { return true }
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return catalogServerCounts(for: library) != nil
    }
    #endif
}
