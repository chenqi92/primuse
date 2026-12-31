import Foundation
import PrimuseKit

/// 智能歌单规则引擎: 按规则与播放历史在曲库目录上匹配、排序并截断。
@MainActor
enum SmartPlaylistEngine {
    struct MatchInputs: Equatable {
        let smart: SmartPlaylist
        let visibleVersion: MusicLibrary.VisibleSongsVersion
        let librarySongs: UInt64
        /// 只有「在某个歌单里」的规则读歌单成员; 没有这种规则时为 nil, 点个喜欢不必重算。
        let playlists: MusicLibrary.PlaylistContentVersion?
        /// 只有「评分」规则读评分; 没有这种规则时为 nil。
        let ratings: Int?
        let artistNameConfiguration: ArtistNameConfiguration
        let history: ObjectIdentifier
        /// 只有按播放次数 / 最后播放时间筛选或排序时才读播放历史, 否则为 nil。
        let historyVersion: UInt64?
        let historyResolution: Int?
        let includesAppleMusicLibrary: Bool
        /// 有「最近 N 天」这类相对日期规则时按分钟前进, 否则为 nil。
        let minute: Int?
        let pendingSequence: UInt64
        let catalogRevision: Int64
    }

    struct CacheEntry {
        fileprivate let inputs: MatchInputs
        /// 随机排序时存的是筛完、还没洗牌的结果: 每次取用照旧重新洗牌、截断。
        // crash-pattern: allow library-array-property bounded matched songs cached for a single smart playlist (<= 5,000)
        fileprivate let songs: [Song]
    }

    static func inputs(
        for smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> MatchInputs? {
        guard smart.effectiveKind != .ai else { return nil }
        #if os(tvOS)
        let includesAppleMusicLibrary = true
        #else
        let includesAppleMusicLibrary = AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled
        #endif
        return MatchInputs(
            smart: smart,
            visibleVersion: library.visibleSongsVersion,
            librarySongs: library.songMutationGenerationForMaintenance,
            playlists: smart.readsPlaylistMembership ? library.playlistContentVersion : nil,
            ratings: smart.readsRatings ? library.libraryReviewRevision : nil,
            artistNameConfiguration: library.artistNameConfiguration,
            history: ObjectIdentifier(history),
            historyVersion: smart.readsPlayStatistics ? history.playCountsVersion : nil,
            historyResolution: smart.readsPlayStatistics ? history.resolutionRevision : nil,
            includesAppleMusicLibrary: includesAppleMusicLibrary,
            minute: smart.usesRelativeDates ? Int(Date().timeIntervalSince1970 / 60) : nil,
            pendingSequence: library.catalogHost?.pendingWrites.lastSequence ?? 0,
            catalogRevision: library.catalogHost?.revisions.catalogRevision ?? 0
        )
    }

    /// 从 library 当前快照里查出匹配 smart 定义的歌曲列表。
    static func match(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> [Song] {
        // 算不出来(目录读不了)不是「没有匹配的歌」:不记进缓存,有上一份算好的就继续给它,下次再算。
        matchReportingFailure(smart, in: library, history: history) ?? lastGoodMatch(smart, in: library)
    }

    /// 上一份算好的结果(算不出来时代替);一次都没算好过时为空。
    private static func lastGoodMatch(_ smart: SmartPlaylist, in library: MusicLibrary) -> [Song] {
        library.smartPlaylistMatchCache[smart.id].map { finalized($0.songs, smart: smart) } ?? []
    }

    /// 同 `match`,但算不出来(目录读不了)时给 nil 而不是空数组:要把「读失败」和「没有匹配的歌」分开的页面用它。
    /// 算不出来时不动缓存。
    static func matchReportingFailure(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> [Song]? {
        // AI 歌单按 id 认歌,路上的改动已经算在内;认不出时 `resolveAIIdentities` 自己等。
        if smart.effectiveKind != .ai { waitBrieflyForQueuedWrites(in: library) }
        guard let inputs = inputs(for: smart, in: library, history: history) else {
            return computeMatch(smart, in: library, history: history)
        }
        if let entry = library.smartPlaylistMatchCache[smart.id], entry.inputs == inputs {
            return finalized(entry.songs, smart: smart)
        }
        guard let songs = computeMatch(smart, in: library, history: history) else { return nil }
        if library.smartPlaylistMatchCache.count >= 64 {
            library.smartPlaylistMatchCache.removeAll(keepingCapacity: true)
        }
        library.smartPlaylistMatchCache[smart.id] = CacheEntry(inputs: inputs, songs: songs)
        return finalized(songs, smart: smart)
    }

    /// 这里在界面里、主线程上同步匹配:刚改的几首等它写进目录;扫描积压着几万首时不等,目录写完修订号变了再算。
    static func waitBrieflyForQueuedWrites(in library: MusicLibrary) {
        guard let host = library.catalogHost, host.pendingWrites.pendingCount > 0 else { return }
        host.flushAuthoritativeWritesBriefly()
    }

    /// 随机排序在取用时才洗牌, 与原来每次匹配都重新洗一遍一致。
    private static func finalized(_ songs: [Song], smart: SmartPlaylist) -> [Song] {
        guard smart.sortField == .random else { return songs }
        let safeLimit = max(0, smart.limit ?? Int.max)
        return Array(songs.shuffled().prefix(safeLimit))
    }

    /// macOS 规则编辑器实时预览的只读摘要，在后台线程算出后回填，不污染主缓存。
    struct PreviewSummary: Equatable, Sendable {
        let count: Int
        let totalDuration: TimeInterval
        let sourceCount: Int
        // crash-pattern: allow library-array-property 最多 4 首用于编辑器预览叠放封面
        let previewCovers: [Song]

        static let empty = PreviewSummary(count: 0, totalDuration: 0, sourceCount: 0, previewCovers: [])
    }

    /// 供规则匹配与排序复用的已编译计划，只保存预解析后的递归规则树和按需播放统计。
    struct EvaluationPlan: Sendable {
        var filter: SmartPlaylistCompiledFilter
        let sortField: SmartPlaylistSortField
        let sortDirection: SmartPlaylistSortDirection
        let limit: Int?
        fileprivate let artistConfiguration: ArtistNameConfiguration
        fileprivate var stats: PlayStats?
        var readStats: (@Sendable ([String]) throws -> [String: PlayHistoryStore.SongPlaybackStats])?

        func loadingStats(for ids: [String]) throws -> Self {
            guard let readStats else { return self }
            let batch = try readStats(ids)
            let counts = batch.mapValues(\.playCount)
            let dates = batch.compactMapValues(\.lastPlayedAt)
            var result = self
            result.filter = filter.withPlayStatistics(counts: counts, lastPlayed: dates)
            result.stats = PlayStats(countBySongID: counts, lastPlayedBySongID: dates)
            return result
        }
    }

    /// 采集规则编辑器预览所需的候选快照与编译计划，不写入 `library.smartPlaylistMatchCache`。
    static func makePreviewInputs(
        for smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> (songs: [Song], plan: EvaluationPlan) {
        (
            candidateSongs(in: library),
            makeEvaluationPlan(for: smart, in: library, history: history)
        )
    }

    /// 在任意线程上按已编译规则算出编辑器实时预览摘要。
    nonisolated static func evaluatePreview(
        songs: [Song],
        plan: EvaluationPlan
    ) -> PreviewSummary {
        let matched = execute(songs, plan: plan, finalizeRandom: true)
        var totalDuration: TimeInterval = 0
        var sourceIDs = Set<String>()
        for song in matched {
            totalDuration += song.duration
            sourceIDs.insert(song.sourceID)
        }
        return PreviewSummary(
            count: matched.count,
            totalDuration: totalDuration,
            sourceCount: sourceIDs.count,
            previewCovers: Array(matched.prefix(4))
        )
    }

    private static func computeMatch(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> [Song]? {
        #if DEBUG
        if catalogEvaluationFailsForTesting { return nil }
        #endif
        if smart.effectiveKind == .ai {
            let identities = smart.aiConfiguration?.selections.map(\.identity) ?? []
            return resolveAIIdentities(identities, in: library)
        }
        let plan = makeEvaluationPlan(for: smart, in: library, history: history)
        if let catalog = library.authoritativeCatalogLookup?.catalog
            ?? library.lookupOutsideTheModel?.catalog
            ?? library.catalogHost?.mirror.caughtUpCatalog {
            #if os(tvOS)
            let excludedSourceID: String? = nil
            #else
            let excludedSourceID = AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled
                ? nil : AppleMusicLibraryIdentity.sourceID
            #endif
            if let matched = try? catalogMatch(plan: plan, excludedSourceID: excludedSourceID, catalog: catalog) {
                return matched.ids.prefix(MusicLibrary.boundedCollectionSongLimit).compactMap { library.unobservedVisibleSong(id: $0) }
            }
        }
        return nil
    }

    #if DEBUG
    /// 测试用:让目录上的匹配当作读失败。
    nonisolated(unsafe) static var catalogEvaluationFailsForTesting = false
    #endif

    static func makeEvaluationPlan(
        for smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> EvaluationPlan {
        let allRules = smart.allRules
        let reader = smart.readsPlayStatistics ? history.lifetimeStatsReader() : nil
        let stats = smart.readsPlayStatistics && reader == nil ? PlayStats(history: history) : nil

        var playlistMembersByID: [String: Set<String>] = [:]
        for rule in allRules where rule.field == .isInPlaylist && playlistMembersByID[rule.value] == nil {
            playlistMembersByID[rule.value] = Set(library.songIDs(forPlaylist: rule.value))
                .subtracting(library.locallyRemovedMirrorSongs(in: rule.value))
        }

        let likedMembers: Set<String>
        if allRules.contains(where: { $0.field == .isFavorite }) {
            likedMembers = library.likedSongIDSnapshot()
                .subtracting(library.locallyRemovedMirrorSongs(in: MusicLibrary.likedSongsPlaylistID))
        } else {
            likedMembers = []
        }

        let context = SmartPlaylistEvaluationContext(
            artistConfiguration: library.artistNameConfiguration,
            unknownArtistName: String(localized: "unknown_artist"),
            countBySongID: stats?.countBySongID ?? [:],
            lastPlayedBySongID: stats?.lastPlayedBySongID ?? [:],
            playlistMembersByID: playlistMembersByID,
            likedMembers: likedMembers,
            ratingBySongID: smart.readsRatings ? SongRatingIndex.starsForCurrentAccounts(in: library) : [:],
            now: Date(),
            calendar: .current
        )
        let filter = SmartPlaylistCompiledFilter.compile(smart, context: context)
        return EvaluationPlan(
            filter: filter,
            sortField: smart.sortField,
            sortDirection: smart.sortDirection,
            limit: smart.limit,
            artistConfiguration: library.artistNameConfiguration,
            stats: stats,
            readStats: reader
        )
    }

    nonisolated private static func execute(
        _ songs: [Song],
        plan: EvaluationPlan,
        finalizeRandom: Bool
    ) -> [Song] {
        guard let plan = try? plan.loadingStats(for: plan.readStats == nil ? [] : songs.map(\.id)) else { return [] }
        let matched = plan.filter.isEmpty ? songs : songs.filter { plan.filter.matches(song: $0) }
        return sortAndLimit(matched, plan: plan, finalizeRandom: finalizeRandom)
    }

    // MARK: - Streaming evaluation (catalog)

    /// 流式匹配时一首命中的歌只留 id、能不能放与排序要比的那几项(同 `sortAndLimit` 各排序方式)。
    struct MatchedSongKey: Sendable {
        let id: String
        let isPlayable: Bool
        let duration: TimeInterval
        let sourceID: String
        var text = ""
        var albumID = ""
        var disc = 0
        var track = 0
        var title = ""
        var number = 0.0
    }

    nonisolated static func matchedKey(for song: Song, plan: EvaluationPlan) -> MatchedSongKey {
        var key = MatchedSongKey(id: song.id, isPlayable: song.isPlayable, duration: song.duration, sourceID: song.sourceID)
        switch plan.sortField {
        case .title:
            key.text = song.title
        case .artistName:
            key.text = song.displayArtistName(configuration: plan.artistConfiguration) ?? ""
        case .albumTitle:
            key.text = song.albumTitle ?? ""
            key.albumID = song.albumID ?? ""
            key.disc = AlbumTrackOrder.discNumber(for: song)
            key.track = AlbumTrackOrder.trackNumber(for: song) ?? Int.max
            key.title = song.title
        case .dateAdded:
            key.number = song.dateAdded.timeIntervalSinceReferenceDate
        case .duration:
            key.number = song.duration
        case .lastPlayedAt:
            key.number = (plan.stats?.lastPlayedBySongID[song.id] ?? .distantPast).timeIntervalSinceReferenceDate
        case .playCount:
            key.number = Double(plan.stats?.countBySongID[song.id] ?? 0)
        case .random:
            break
        }
        return key
    }

    /// 流式匹配的结果。
    struct CatalogMatchResult: Sendable {
        /// 排好序、截断后的 id(随机排序时没洗牌、没截断)。
        // crash-pattern: allow song-id-collection-property 一次匹配的结果,交给调用方即放
        let ids: [String]
        /// 其中能放的首数。
        let playableCount: Int
    }

    /// 智能歌单命中的歌的 id(排好序、截断;随机排序时每次重新洗牌、截断)。
    ///
    /// 曲库目录可读时在主线程外流式匹配目录里的可见歌曲,结果与内存匹配相同(目录跟写内存有一小段
    /// 滞后,刚改的歌下一次才算进来,同 P2 的列表);按目录修订号与规则输入缓存。AI 歌单(按身份对回
    /// 几十首)、目录读不了时照旧在内存里匹配;读失败时换句柄再读一次。
    static func matchedSongIDs(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) async -> [String] {
        await matchedSongIDsReportingFailure(smart, in: library, history: history)
            ?? lastGoodMatch(smart, in: library).map(\.id)
    }

    /// 同 `matchedSongIDs`,但算不出来时给 nil 而不是空数组:详情页等要把「读失败」和「没有匹配的歌」分开的地方用它
    /// (给重试、给提示)。只要一份尽力而为的列表的调用方继续用 `matchedSongIDs`。
    static func matchedSongIDsReportingFailure(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) async -> [String]? {
        // 刚记下的播放还在排队写账本时读次数会少算,少算的结果还会按新的历史版本记进缓存。
        if smart.readsPlayStatistics { await history.waitForQueuedHistoryWrites() }
        guard smart.effectiveKind != .ai,
              let memoryInputs = inputs(for: smart, in: library, history: history),
              let host = library.catalogHost, host.revisions.isReadable else {
            return matchReportingFailure(smart, in: library, history: history)?.map(\.id)
        }
        let key = CatalogMatchKey(inputs: memoryInputs, revisions: host.revisions)
        if let entry = library.smartPlaylistCatalogMatchCache[smart.id], entry.key == key, let ids = entry.ids {
            return finalized(ids: ids, smart: smart)
        }
        let plan = makeEvaluationPlan(for: smart, in: library, history: history)
        // 同 `candidateSongs`:没开「自动加进智能歌单」时不算 Apple Music 资料库的歌(电视上总算)。
        let excludedSourceID = memoryInputs.includesAppleMusicLibrary ? nil : AppleMusicLibraryIdentity.sourceID
        let result: CatalogMatchResult
        do {
            #if DEBUG
            if catalogEvaluationFailsForTesting { throw CocoaError(.fileReadUnknown) }
            #endif
            result = try await host.reader.read { catalog in
                try catalogMatch(plan: plan, excludedSourceID: excludedSourceID, catalog: catalog)
            }
        } catch {
            plog("🎯 SmartPlaylist '\(smart.name)' catalog match failed (\(error)); reading the caught-up catalog once more")
            return await rereadMatchedIDs(plan: plan, excludedSourceID: excludedSourceID, in: library)
                .map { finalized(ids: $0, smart: smart) }
        }
        storeCatalogMatch(result, key: key, for: smart.id, in: library)
        return finalized(ids: result.ids, smart: smart)
    }

    /// 目录那一遍没读出来时再试一次:换 `computeMatch` 用的那个句柄,整库那一遍同样在主线程外做(以前退回主线程上
    /// 同步再扫一遍整库,大曲库里界面几秒到几十秒动不了)。又读不出来给 nil。
    private static func rereadMatchedIDs(
        plan: EvaluationPlan, excludedSourceID: String?, in library: MusicLibrary
    ) async -> [String]? {
        #if DEBUG
        if catalogEvaluationFailsForTesting { return nil }
        #endif
        guard let catalog = library.authoritativeCatalogLookup?.catalog
            ?? library.lookupOutsideTheModel?.catalog
            ?? library.catalogHost?.mirror.caughtUpCatalog else { return nil }
        let result = try? await Task.detached(priority: .userInitiated) {
            try catalogMatch(plan: plan, excludedSourceID: excludedSourceID, catalog: catalog)
        }.value
        return result?.ids
    }

    /// 要整份命中歌曲的页面(详情页)按它决定什么时候重取。
    enum MatchToken: Equatable {
        /// AI 歌单:每次现算(只按身份对回几十首)。
        case uncached
        /// 目录读不了:在内存里匹配,按内存模型的输入缓存。
        case memory(MatchInputs)
        /// 在曲库目录上匹配,按规则输入与目录修订号。
        case catalog(CatalogMatchKey)
    }

    /// 读它的界面在目录变了、内存模型变了时重画。
    static func matchToken(
        for smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> MatchToken {
        guard let inputs = inputs(for: smart, in: library, history: history) else { return .uncached }
        guard let host = library.catalogHost, host.revisions.isReadable else { return .memory(inputs) }
        _ = host.revisions.songs
        _ = host.revisions.membership
        _ = host.revisions.everything
        return .catalog(CatalogMatchKey(inputs: inputs, revisions: host.revisions))
    }

    /// 命中的歌,给要整份歌曲的页面:按 `matchedSongIDs` 的 id 取(与内存匹配给的歌相同)。
    static func matchedSongs(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) async -> [Song] {
        await library.everyVisibleSongOffTheMain(ids: await matchedSongIDs(smart, in: library, history: history)) ?? []
    }

    /// 同 `matchedSongs`,算不出来时给 nil(详情页据此给重试,而不是「没有歌」)。
    static func matchedSongsReportingFailure(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) async -> [Song]? {
        guard let ids = await matchedSongIDsReportingFailure(smart, in: library, history: history) else { return nil }
        return await library.everyVisibleSongOffTheMain(ids: ids)
    }

    /// 这张智能歌单此刻会不会在曲库目录上匹配(规则歌单、目录可读)。
    static func matchesOnCatalog(_ smart: SmartPlaylist, in library: MusicLibrary) -> Bool {
        smart.effectiveKind != .ai && library.catalogHost?.revisions.isReadable == true
    }

    /// 卡片、菜单上的曲数与「有没有能放的」。目录可读时给后台在目录上算好的那份:规则或曲库变了
    /// 先给上次的数、在后台重算,算好后读这里的界面跟着刷新;还一次都没算过时为 nil。
    /// AI 歌单、目录读不了时同步在内存里匹配。
    static func summary(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> MatchSummary? {
        guard smart.effectiveKind != .ai,
              let memoryInputs = inputs(for: smart, in: library, history: history),
              let host = library.catalogHost, host.revisions.isReadable else {
            let matched = match(smart, in: library, history: history)
            return MatchSummary(count: matched.count, hasPlayable: matched.contains(where: \.isPlayable))
        }
        guard let entry = cachedCatalogMatch(smart, inputs: memoryInputs, host: host, in: library, history: history) else {
            return nil
        }
        let count = smart.sortField == .random ? min(max(0, smart.limit ?? Int.max), entry.matchedCount) : entry.matchedCount
        return MatchSummary(count: count, hasPlayable: entry.playableCount > 0)
    }

    /// 歌单卡片每次重画都要的首数,和封面、「有没有能放的」看的那几首(电视的歌单墙)。目录可读时取后台算好的那份
    /// (规则或曲库变了先给上次的、在后台重算;一次都没算过时为空)。结果多到缓存没留整份 id 时只给前面几首:
    /// 不为一张卡片在主线程上重新匹配一遍整库。AI 歌单、目录读不了时走内存匹配。
    static func currentMatchCard(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> MatchCard {
        guard smart.effectiveKind != .ai,
              let memoryInputs = inputs(for: smart, in: library, history: history),
              let host = library.catalogHost, host.revisions.isReadable else {
            let ids = match(smart, in: library, history: history).map(\.id)
            return MatchCard(count: ids.count, songIDs: ids)
        }
        guard let entry = cachedCatalogMatch(smart, inputs: memoryInputs, host: host, in: library, history: history) else {
            return MatchCard(count: 0, songIDs: [])
        }
        if let cached = entry.ids {
            let ids = finalized(ids: cached, smart: smart)
            return MatchCard(count: ids.count, songIDs: ids)
        }
        return MatchCard(count: min(max(0, smart.limit ?? Int.max), entry.matchedCount),
                         songIDs: finalized(ids: entry.leadingIDs, smart: smart))
    }

    /// 缓存里这张歌单的目录匹配结果(可能是规则或曲库变了之前的那份);不是眼下这份时在后台重算一次,
    /// 算好后改 `smartPlaylistCatalogMatchRevision` 让读它的界面重画。
    static func cachedCatalogMatch(
        _ smart: SmartPlaylist,
        inputs memoryInputs: MatchInputs,
        host: LibraryCatalogHost,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> CatalogCacheEntry? {
        // 目录变了、后台算好了,读这里的界面都要重画。
        _ = host.revisions.songs
        _ = host.revisions.membership
        _ = host.revisions.everything
        _ = library.smartPlaylistCatalogMatchRevision
        let key = CatalogMatchKey(inputs: memoryInputs, revisions: host.revisions)
        let entry = library.smartPlaylistCatalogMatchCache[smart.id]
        if entry?.key != key, library.smartPlaylistCatalogMatchRefreshes[smart.id] != key {
            library.smartPlaylistCatalogMatchRefreshes[smart.id] = key
            Task { @MainActor [weak library] in
                guard let library else { return }
                _ = await matchedSongIDs(smart, in: library, history: history)
                if library.smartPlaylistCatalogMatchRefreshes[smart.id] == key {
                    library.smartPlaylistCatalogMatchRefreshes[smart.id] = nil
                }
                // 读失败时不留结果,也不催界面重画:免得重画又排一次、一直转。
                if library.smartPlaylistCatalogMatchCache[smart.id]?.key == key {
                    library.smartPlaylistCatalogMatchRevision &+= 1
                }
            }
        }
        return entry
    }

    struct MatchSummary: Equatable, Sendable {
        let count: Int
        let hasPlayable: Bool
    }

    struct MatchCard: Equatable, Sendable {
        let count: Int
        // crash-pattern: allow song-id-collection-property 缓存留着整份时是整份(所有歌单合起来不超过 catalogMatchCachedIDLimit 首),否则至多 catalogMatchLeadingIDLimit 首
        let songIDs: [String]
        /// `songIDs` 是不是全部命中的歌。
        var isComplete: Bool { songIDs.count >= count }
    }

    /// 没留整份 id 的歌单另外记着前面几首。
    nonisolated static let catalogMatchLeadingIDLimit = 64

    /// 缓存里的 id 总数上限:超过时别的歌单只留曲数(下次要 id 时重新流式扫一遍),不常驻整份。
    nonisolated(unsafe) static var catalogMatchCachedIDLimit = 20_000 // 只在测试里改

    private static func storeCatalogMatch(
        _ result: CatalogMatchResult,
        key: CatalogMatchKey,
        for smartID: String,
        in library: MusicLibrary
    ) {
        var cache = library.smartPlaylistCatalogMatchCache
        let keepsIDs = result.ids.count <= catalogMatchCachedIDLimit
        cache[smartID] = CatalogCacheEntry(
            key: key, ids: keepsIDs ? result.ids : nil,
            leadingIDs: Array(result.ids.prefix(catalogMatchLeadingIDLimit)),
            matchedCount: result.ids.count, playableCount: result.playableCount
        )
        var cachedIDs = cache.values.reduce(0) { $0 + ($1.ids?.count ?? 0) }
        if cachedIDs > catalogMatchCachedIDLimit {
            for (id, entry) in cache where id != smartID && entry.ids != nil {
                cachedIDs -= entry.ids?.count ?? 0
                cache[id] = entry.droppingIDs()
                if cachedIDs <= catalogMatchCachedIDLimit { break }
            }
        }
        library.smartPlaylistCatalogMatchCache = cache
    }

    /// 目录匹配结果的缓存键:规则输入(不含内存模型的版本号)加目录修订号。
    struct CatalogMatchKey: Equatable {
        let smart: SmartPlaylist
        let playlists: MusicLibrary.PlaylistContentVersion?
        let ratings: Int?
        let artistNameConfiguration: ArtistNameConfiguration
        let history: ObjectIdentifier
        let historyVersion: UInt64?
        let includesAppleMusicLibrary: Bool
        let minute: Int?
        let catalogRevision: Int64
        let everything: UInt64

        @MainActor
        init(inputs: MatchInputs, revisions: LibraryCatalogRevisions) {
            smart = inputs.smart
            playlists = inputs.playlists
            ratings = inputs.ratings
            artistNameConfiguration = inputs.artistNameConfiguration
            history = inputs.history
            historyVersion = inputs.historyVersion
            includesAppleMusicLibrary = inputs.includesAppleMusicLibrary
            minute = inputs.minute
            catalogRevision = revisions.catalogRevision
            everything = revisions.everything
        }
    }

    struct CatalogCacheEntry {
        fileprivate let key: CatalogMatchKey
        /// 随机排序时存的是没洗牌、没截断的结果;太多时不留(见 `catalogMatchCachedIDLimit`)。
        // crash-pattern: allow song-id-collection-property 所有歌单合起来不超过 catalogMatchCachedIDLimit 首
        let ids: [String]?
        // crash-pattern: allow song-id-collection-property 至多 catalogMatchLeadingIDLimit 首
        fileprivate let leadingIDs: [String]
        fileprivate let matchedCount: Int
        fileprivate let playableCount: Int

        fileprivate func droppingIDs() -> CatalogCacheEntry {
            CatalogCacheEntry(key: key, ids: nil, leadingIDs: leadingIDs, matchedCount: matchedCount, playableCount: playableCount)
        }
    }

    static func finalized(ids: [String], smart: SmartPlaylist) -> [String] {
        guard smart.sortField == .random else { return ids }
        return Array(ids.shuffled().prefix(max(0, smart.limit ?? Int.max)))
    }

    private static func candidateSongs(in library: MusicLibrary) -> [Song] {
        waitBrieflyForQueuedWrites(in: library)
        let bounded = library.catalogScopedSongs(.gathered)
        #if os(tvOS)
        return bounded
        #else
        guard !AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled else {
            return bounded
        }
        return bounded.filter { $0.sourceID != AppleMusicLibraryService.systemSourceID }
        #endif
    }

    // MARK: - Rule tree evaluation bridges

    nonisolated static func requiredDirectoryRules(
        for plan: EvaluationPlan
    ) -> [(op: SmartPlaylistOperator, normalizedTarget: String)] {
        plan.filter.requiredDirectoryRules
    }

    nonisolated static func passesEvaluation(song: Song, inferenceDirectory: String?, plan: EvaluationPlan) -> Bool {
        plan.filter.matches(song: song, inferenceDirectory: inferenceDirectory)
    }

    // MARK: - Sort + Limit

    nonisolated private static func sortAndLimit(
        _ songs: [Song],
        plan: EvaluationPlan,
        finalizeRandom: Bool
    ) -> [Song] {
        let safeLimit = max(0, plan.limit ?? Int.max)
        let sorted: [Song]
        switch plan.sortField {
        case .title:
            sorted = songs.sorted { ($0.title) < ($1.title) }
        case .artistName:
            let artistConfiguration = plan.artistConfiguration
            sorted = songs.sorted {
                ($0.displayArtistName(configuration: artistConfiguration) ?? "")
                    < ($1.displayArtistName(configuration: artistConfiguration) ?? "")
            }
        case .albumTitle:
            sorted = songs.sorted { lhs, rhs in
                let lhsTitle = lhs.albumTitle ?? ""
                let rhsTitle = rhs.albumTitle ?? ""
                if lhsTitle != rhsTitle { return lhsTitle < rhsTitle }
                let lhsAlbum = lhs.albumID ?? ""
                let rhsAlbum = rhs.albumID ?? ""
                if lhsAlbum != rhsAlbum { return lhsAlbum < rhsAlbum }
                return AlbumTrackOrder.isOrderedBefore(lhs, rhs)
            }
        case .dateAdded:
            sorted = songs.sorted { $0.dateAdded < $1.dateAdded }
        case .duration:
            sorted = songs.sorted { $0.duration < $1.duration }
        case .lastPlayedAt:
            let lookup = plan.stats?.lastPlayedBySongID ?? [:]
            sorted = songs.sorted { (lookup[$0.id] ?? .distantPast) < (lookup[$1.id] ?? .distantPast) }
        case .playCount:
            let lookup = plan.stats?.countBySongID ?? [:]
            sorted = songs.sorted { (lookup[$0.id] ?? 0) < (lookup[$1.id] ?? 0) }
        case .random:
            // random 模式忽略 direction (用户既然要随机就别再纠结升降序)。
            // 缓存模式下洗牌与截断留到取用时做(见 `finalized`), 预览模式下直接按上限截断。
            if finalizeRandom {
                return Array(songs.shuffled().prefix(safeLimit))
            }
            return songs
        }

        let directional = plan.sortDirection == .descending ? Array(sorted.reversed()) : sorted
        if directional.count > safeLimit {
            return Array(directional.prefix(safeLimit))
        }
        return directional
    }
}

// MARK: - Aggregated stats

/// 仅保存当前一批的计数与时间，规则和排序共用。
private struct PlayStats: Sendable {
    let countBySongID: [String: Int]
    let lastPlayedBySongID: [String: Date]
}

private extension PlayStats {
    /// 持久统计库尚未就绪时，先沿用最近播放窗口。
    @MainActor
    init(history: PlayHistoryStore) {
        var count: [String: Int] = [:]
        var last: [String: Date] = [:]
        for entry in history.entries {
            count[entry.songID, default: 0] += 1
            if let prev = last[entry.songID] {
                if entry.playedAt > prev { last[entry.songID] = entry.playedAt }
            } else {
                last[entry.songID] = entry.playedAt
            }
        }
        self.countBySongID = count
        self.lastPlayedBySongID = last
    }
}
