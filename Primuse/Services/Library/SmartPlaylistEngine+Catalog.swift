import Foundation
import PrimuseKit

extension SmartPlaylistEngine {
    /// 详情页读失败后自动重读的间隔,用完了才给「重试」。
    static let retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]

    /// `matchedSongsReportingFailure`,失败后按 `delays` 再读几次;全失败(或被取消)时给 nil。
    static func matchedSongsRetrying(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore,
        delays: [Duration] = retryDelays
    ) async -> [Song]? {
        var remaining = delays[...]
        while true {
            if let songs = await matchedSongsReportingFailure(smart, in: library, history: history) { return songs }
            guard let delay = remaining.popFirst() else { return nil }
            try? await Task.sleep(for: delay)
            if Task.isCancelled { return nil }
        }
    }

    nonisolated static func catalogMatch(
        plan: EvaluationPlan,
        excludedSourceID: String?,
        catalog: LibraryCatalog
    ) throws -> CatalogMatchResult {
        let kept = try catalogMatchKeys(plan: plan, excludedSourceID: excludedSourceID, catalog: catalog)
        return CatalogMatchResult(ids: kept.map(\.id), playableCount: kept.reduce(0) { $0 + ($1.isPlayable ? 1 : 0) })
    }

    nonisolated static func catalogMatch(
        plan: EvaluationPlan,
        excludedSourceID: String?,
        forEachSong: (_ body: (Song) throws -> Void) throws -> Void
    ) throws -> CatalogMatchResult {
        let kept = try catalogMatchKeys(plan: plan, excludedSourceID: excludedSourceID) { consume in
            try withoutActuallyEscaping(consume) { visit in
                try forEachSong { song in try visit(song, nil) }
            }
        }
        return CatalogMatchResult(ids: kept.map(\.id), playableCount: kept.reduce(0) { $0 + ($1.isPlayable ? 1 : 0) })
    }

    nonisolated static func catalogMatchKeys(
        plan: EvaluationPlan,
        excludedSourceID: String?,
        catalog: LibraryCatalog
    ) throws -> [MatchedSongKey] {
        try catalogMatchKeys(plan: plan, excludedSourceID: nil) { consume in
            try catalog.forEachSmartPlaylistCandidate(
                .visible,
                excludedSourceID: excludedSourceID,
                requiredDirectoryRules: plan.filter.requiredDirectoryRules,
                sqlPrefilters: plan.filter.sqlPrefilters
            ) { song, inferenceDirectory in
                try consume(song, inferenceDirectory)
                return true
            }
        }
    }

    nonisolated static func catalogMatchKeys(
        plan: EvaluationPlan,
        excludedSourceID: String?,
        forEachSong: (_ body: (Song, String?) throws -> Void) throws -> Void
    ) throws -> [MatchedSongKey] {
        var matched: [MatchedSongKey] = []
        var batch: [(song: Song, directory: String?)] = []
        func evaluate(_ song: Song, _ directory: String?, _ page: EvaluationPlan) {
            guard passesEvaluation(song: song, inferenceDirectory: directory, plan: page) else { return }
            matched.append(matchedKey(for: song, plan: page))
        }
        func flush() throws {
            guard !batch.isEmpty else { return }
            try Task.checkCancellation()
            let page = try plan.loadingStats(for: batch.map { $0.song.id })
            for item in batch { evaluate(item.song, item.directory, page) }
            batch.removeAll(keepingCapacity: true)
        }
        try forEachSong { song, inferenceDirectory in
            if let excludedSourceID, song.sourceID == excludedSourceID { return }
            if plan.readStats == nil { return evaluate(song, inferenceDirectory, plan) }
            batch.append((song, inferenceDirectory))
            if batch.count >= 256 { try flush() }
        }
        try flush()
        return sortMatchedKeys(matched, plan: plan)
    }

    nonisolated private static func sortMatchedKeys(
        _ matched: [MatchedSongKey],
        plan: EvaluationPlan
    ) -> [MatchedSongKey] {
        let sorted: [MatchedSongKey]
        switch plan.sortField {
        case .title, .artistName:
            sorted = matched.sorted { $0.text < $1.text }
        case .albumTitle:
            sorted = matched.sorted { lhs, rhs in
                if lhs.text != rhs.text { return lhs.text < rhs.text }
                if lhs.albumID != rhs.albumID { return lhs.albumID < rhs.albumID }
                if lhs.disc != rhs.disc { return lhs.disc < rhs.disc }
                if lhs.track != rhs.track { return lhs.track < rhs.track }
                let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
                if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
                return lhs.id < rhs.id
            }
        case .dateAdded, .duration, .lastPlayedAt, .playCount:
            sorted = matched.sorted { $0.number < $1.number }
        case .random:
            return matched
        }
        let directional = plan.sortDirection == .descending ? Array(sorted.reversed()) : sorted
        return Array(directional.prefix(max(0, plan.limit ?? Int.max)))
    }

    static func resolveAIIdentities(_ identities: [SongIdentity], in library: MusicLibrary) -> [Song] {
        guard !identities.isEmpty else { return [] }
        if let host = library.catalogHost, host.pendingWrites.pendingCount > 0 {
            host.flushAuthoritativeWritesSync()
        }
        var byIndex: [Int: Song] = [:]
        var unresolvedIndices: [Int] = []
        for (idx, identity) in identities.enumerated() {
            if let exact = library.unobservedVisibleSong(id: identity.songID) {
                byIndex[idx] = exact
            } else {
                unresolvedIndices.append(idx)
            }
        }
        let unresolved = unresolvedIndices.map { identities[$0] }
        let memoKey = AIIdentityResolutionMemo.Key(unresolved: unresolved, library: library)
        if !unresolvedIndices.isEmpty, let found = AIIdentityResolutionMemo.found(for: memoKey, in: library) {
            for (offset, songID) in found {
                if let song = library.unobservedVisibleSong(id: songID) { byIndex[unresolvedIndices[offset]] = song }
            }
        } else if !unresolvedIndices.isEmpty,
           let catalog = library.authoritativeCatalogLookup?.catalog
               ?? library.lookupOutsideTheModel?.catalog
               ?? library.catalogHost?.mirror.caughtUpCatalog {
            let wantedPaths = Set(unresolved.map(\.filePath).filter { !$0.isEmpty })
            let wantedTitles = Set(unresolved.map(\.title).filter { !$0.isEmpty })
            // 只读路径或标题对得上的那几行(目录按索引找),不再把整个可见曲库逐首解码一遍;先后与那一遍相同(库内顺序)。
            let catalogCandidates = try? catalog.identityCandidateSongs(.visible, paths: wantedPaths, titles: wantedTitles)
            var pathCandidates: [String: [Song]] = [:]
            var titleCandidates: [String: [Song]] = [:]
            for song in catalogCandidates?.songs ?? [] {
                if wantedPaths.contains(song.filePath) { pathCandidates[song.filePath, default: []].append(song) }
                if wantedTitles.contains(song.title) { titleCandidates[song.title, default: []].append(song) }
            }
            let localSources = library.deviceLocalSourceIDsProvider?() ?? []
            for idx in unresolvedIndices {
                let identity = identities[idx]
                if SongIdentityDeviceLocalPathMatch.isEligible(identity), !localSources.isEmpty {
                    let candidates = (pathCandidates[identity.filePath] ?? [])
                        .filter { localSources.contains($0.sourceID) }
                        .map { SongIdentityDeviceLocalPathMatch.Candidate(songID: $0.id, title: $0.title, duration: $0.duration) }
                    if let matchedID = SongIdentityDeviceLocalPathMatch.match(identity, among: candidates),
                       let song = library.unobservedVisibleSong(id: matchedID) {
                        byIndex[idx] = song
                        continue
                    }
                }
                if let account = identity.cloudAccountID, !identity.filePath.isEmpty,
                   let hit = (pathCandidates[identity.filePath] ?? []).first(where: {
                       library.sourceIdentityResolver?($0.sourceID) == account
                   }) {
                    byIndex[idx] = hit
                    continue
                }
                if !identity.title.isEmpty,
                   let hit = (titleCandidates[identity.title] ?? []).first(where: {
                       abs($0.duration - identity.duration) < 1.0
                           && (identity.artistName == nil || $0.artistName == identity.artistName)
                   }) {
                    byIndex[idx] = hit
                }
            }
            // 目录这一下没读出来的不记:下次再找,不把「没找到」一直留到曲库变了。
            if catalogCandidates != nil {
                AIIdentityResolutionMemo.store(memoKey, in: library, found: Dictionary(uniqueKeysWithValues: unresolvedIndices.enumerated()
                    .compactMap { offset, idx in byIndex[idx].map { (offset, $0.id) } }))
            }
        }
        var seen = Set<String>()
        return identities.indices.compactMap { idx in
            guard let song = byIndex[idx], seen.insert(song.id).inserted else { return nil }
            return song
        }
    }

    /// 规则编辑器的实时预览:在主线程外流式匹配曲库目录。
    static func preview(
        for smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) async -> PreviewSummary {
        if smart.readsPlayStatistics { await history.waitForQueuedHistoryWrites() }
        let plan = makeEvaluationPlan(for: smart, in: library, history: history)
        if smart.effectiveKind == .ai {
            let matched = resolveAIIdentities(smart.aiConfiguration?.selections.map(\.identity) ?? [], in: library)
            return PreviewSummary(
                count: matched.count,
                totalDuration: matched.reduce(0) { $0 + $1.duration },
                sourceCount: Set(matched.map(\.sourceID)).count,
                previewCovers: Array(matched.prefix(4))
            )
        }
        guard let host = library.catalogHost else { return .empty }
        let catalog: LibraryCatalog?
        if host.revisions.isReadable, let live = host.mirror.readableCatalog {
            catalog = live
        } else if let reader = await library.catalogReaderCaughtUp(), let live = host.mirror.readableCatalog {
            _ = reader
            catalog = live
        } else {
            let seq = host.pendingWrites.lastSequence
            if seq > 0 { _ = await host.pendingWrites.waitUntilAcknowledged(through: seq, timeout: .seconds(5)) }
            catalog = host.mirror.caughtUpCatalog ?? host.mirror.readableCatalog
        }
        guard let catalog else { return .empty }
        #if os(tvOS)
        let excludedSourceID: String? = nil
        #else
        let excludedSourceID = AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled
            ? nil : AppleMusicLibraryIdentity.sourceID
        #endif
        do {
            return try await Task.detached(priority: .userInitiated) {
                var keys = try catalogMatchKeys(plan: plan, excludedSourceID: excludedSourceID, catalog: catalog)
                if plan.sortField == .random {
                    keys = Array(keys.shuffled().prefix(max(0, plan.limit ?? Int.max)))
                }
                let coverIDs = keys.prefix(4).map(\.id)
                let covers = try catalog.songs(ids: coverIDs, scope: .visible)
                let coverByID = Dictionary(covers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                return PreviewSummary(
                    count: keys.count,
                    totalDuration: keys.reduce(0) { $0 + $1.duration },
                    sourceCount: Set(keys.map(\.sourceID)).count,
                    previewCovers: coverIDs.compactMap { coverByID[$0] }
                )
            }.value
        } catch {
            plog("🎯 SmartPlaylist preview catalog match failed (\(error))")
            return .empty
        }
    }

    /// 同 `currentMatchedSongs`,但只给命中的歌的 id,全部命中,不截断也不整行物化:电视的歌单墙、搜索结果按它排队与计数。
    /// 目录可读时是后台算好的那份(规则或曲库变了先给上次的、在后台重算;一次都没算过时为空);结果多到缓存没留 id
    /// (见 `catalogMatchCachedIDLimit`)时在目录上同步算一遍 id(只有 id,不是歌曲行);AI 歌单、目录读不了时走内存匹配。
    @MainActor
    static func currentMatchedSongIDs(
        _ smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) -> [String] {
        guard smart.effectiveKind != .ai,
              let memoryInputs = inputs(for: smart, in: library, history: history),
              let host = library.catalogHost, host.revisions.isReadable else {
            return match(smart, in: library, history: history).map(\.id)
        }
        guard let entry = cachedCatalogMatch(smart, inputs: memoryInputs, host: host, in: library, history: history) else {
            return []
        }
        if let ids = entry.ids { return finalized(ids: ids, smart: smart) }
        let plan = makeEvaluationPlan(for: smart, in: library, history: history)
        let excludedSourceID = memoryInputs.includesAppleMusicLibrary ? nil : AppleMusicLibraryIdentity.sourceID
        guard let catalog = library.authoritativeCatalogLookup?.catalog
            ?? library.lookupOutsideTheModel?.catalog
            ?? library.catalogHost?.mirror.caughtUpCatalog,
              let result = try? catalogMatch(plan: plan, excludedSourceID: excludedSourceID, catalog: catalog) else {
            return []
        }
        return finalized(ids: result.ids, smart: smart)
    }
}

/// AI 歌单里按 id 对不上的那几首(重扫后 id 变了),按路径、标题在可见曲库里找过一遍的结果(`identityCandidateSongs`)。
/// 电视歌单页每听一首歌后都会重建智能歌单、再问一遍:同一个曲库、目录和歌曲都没变时直接用上次找到的 id,不再去目录里找。
@MainActor
private enum AIIdentityResolutionMemo {
    struct Key: Hashable {
        let unresolved: [SongIdentity]
        let catalogHost: ObjectIdentifier?
        let libraryGeneration: UInt64

        @MainActor init(unresolved: [SongIdentity], library: MusicLibrary) {
            self.unresolved = unresolved
            catalogHost = library.catalogHost.map(ObjectIdentifier.init)
            libraryGeneration = library.songMutationGeneration
                &+ UInt64(bitPattern: library.catalogHost?.revisions.catalogRevision ?? 0)
        }
    }

    /// 一个 AI 歌单一份;AI 歌单不会很多,存满了整个清掉重来。
    private static let capacity = 16
    /// 存的是哪个曲库的:换了曲库(测试里每次新建一个)或者原来那个已经释放,整个作废。
    private static weak var owner: MusicLibrary?
    /// 对不上 id 的第几首 → 找到的歌曲 id。
    private static var entries: [Key: [Int: String]] = [:]

    static func found(for key: Key, in library: MusicLibrary) -> [Int: String]? {
        owner === library ? entries[key] : nil
    }

    static func store(_ key: Key, in library: MusicLibrary, found: [Int: String]) {
        if owner !== library || entries.count >= capacity {
            entries.removeAll()
            owner = library
        }
        entries[key] = found
    }
}
