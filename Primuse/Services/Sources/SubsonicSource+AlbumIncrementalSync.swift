import Foundation
import PrimuseKit
import os

/// Navidrome 先按原生变化记录逐张确认。变化不足以对账时，用专辑分页和本地账本找差异。
/// 只有专辑比对也不能完成校验时，才把本轮交回完整歌曲走查。
extension SubsonicSource: IncrementalSongCatalogConnector, AlbumLedgerSignatureProviding, PreviewCatalogEnrichmentProviding {
    /// 服务端正在扫描时最多等这么久,再交回完整走查(它会接着等)。
    static let ledgerServerScanWait: TimeInterval = 10 * 60

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await songCatalogChanges(
            since: marker, knownEntries: knownSongs.map { ($0.id, $0.filePath) }, progress: progress
        )
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker,
        knownEntries: [(id: String, filePath: String)],
        progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await connect()
        guard let ledger = albumLedgerStore, let generation = marker.albumLedgerGeneration,
              SubsonicCatalogPagingPolicy.shouldUseDirectSongSearch(isOpenSubsonic: isOpenSubsonic, serverType: serverType)
        else { throw PagedSongCatalogError.unavailable }
        let revision = try await ledgerRevisionWaitingForServerScan()
        let sourceID = self.sourceID
        guard let base = try await Task.detached(priority: .utility, operation: {
            try ledger.committed(sourceID: sourceID, generation: generation)
        }).value else {
            plog("↷ Subsonic album ledger \(generation.prefix(8)) not found source=\(sourceID.prefix(8)); walking the catalogue")
            throw PagedSongCatalogError.unavailable
        }
        if let revision, revision == marker.catalogRevision {
            // 服务端从上次提交以来没扫过:曲库没有变。
            return SongCatalogChanges(upserts: [], authoritativeSongIDs: nil, hierarchyItems: [], marker: marker,
                                      verifiedDeletedSongIDs: [])
        }

        if organizesByLibrary { try await prepareLibraryScope(refreshing: true) }
        let feed = await navidromeChangeFeed(since: marker.modifiedSince)
        try Task.checkCancellation()
        guard feed?.isTruncated != true else { throw ledgerFallback("change feed truncated") }
        let serverCount = SubsonicAlbumLedgerPlanner.itemCount(fromRevision: revision)
        let missing = feed?.missingSongIDs ?? []
        let hinted = feed?.changedAlbumIDs ?? []
        let missingAlbums = try await Task.detached(priority: .utility) {
            try ledger.albumIDs(sourceID: sourceID, songIDs: missing)
        }.value
        let targets = hinted.union(missingAlbums.values)
        var result: LedgerDelta?
        // 更新日期是文件时间，旧文件新入库可能不在变化窗口内。没有线索或总数不能校验时必须比对专辑；
        // 同一轮里既有修改/新增线索又有删除时，总数净变化可能互相抵消（净变 0），也退回全专辑签名比对。
        if base.countComparable, let serverCount, libraryScope?.soleLibraryID != nil,
           excludedLibraryIDs.isEmpty, !targets.isEmpty, targets.count <= Self.maxDeltaAlbums {
            var targeted: [LedgerFetchedAlbum] = []
            let candidate = try await ledgerDelta(
                ledger: ledger, base: base, affected: targets.sorted(), missing: missing,
                listing: nil, fetched: &targeted, progress: progress
            )
            let mixedAddAndDelete = !hinted.isEmpty && !candidate.outcome.removedSongIDs.isEmpty
            if candidate.outcome.songCount == serverCount, !mixedAddAndDelete {
                result = candidate
            }
        }
        if result == nil {
            result = try await comparedDelta(
                ledger: ledger, base: base, revision: revision, hinted: targets, missing: missing, progress: progress
            )
        }
        guard let result else { throw PagedSongCatalogError.unavailable }
        let outcome = result.outcome
        guard !SubsonicAlbumLedgerPlanner.countDisagrees(
            countComparable: base.countComparable, ledgerSongCount: outcome.songCount, serverItemCount: serverCount
        ) else {
            plog("↷ Subsonic ledger count \(outcome.songCount) disagrees with \(serverCount ?? -1); walking the catalogue")
            throw PagedSongCatalogError.unavailable
        }
        try Task.checkCancellation()
        if let revision, try await stableSongCatalogRevision() != revision {
            throw PagedSongCatalogError.snapshotChangedDuringPagination
        }

        // 仅为确认丢失而读取的专辑，不把未动的同专辑曲目再写一遍。
        let onlyRemovals = result.listing.count == 0 && hinted.isEmpty &&
            outcome.memberUpdates.values.allSatisfy { $0 == nil }
        let rows = onlyRemovals ? [] : ledgerScannedSongs(result.fetched, listing: result.listing)
        var requested = outcome.removedSongIDs
        for id in outcome.removedSongIDs { requested.insert(NavidromeCanonicalIDPolicy.canonicalID(id)) }
        for row in rows {
            if let id = SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: row.song.filePath) { requested.insert(id) }
        }
        let carried = SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(
            entries: knownEntries.lazy.map { ($0.id, $0.filePath) }, matching: requested,
            canonicalID: { NavidromeCanonicalIDPolicy.canonicalID($0) }
        )
        var knownIDs = Set(carried.values)
        if !rows.isEmpty {
            let incoming = Set(rows.map(\.song.id))
            for entry in knownEntries where incoming.contains(entry.id) { knownIDs.insert(entry.id) }
        }
        let upserts = rows.map { scanned in
            scanned.carryingSongIdentity(isExistingSongID: { knownIDs.contains($0) }, songIDsByServerSongID: carried)
        }
        let deleted = Set(outcome.removedSongIDs.compactMap {
            carried[$0] ?? carried[NavidromeCanonicalIDPolicy.canonicalID($0)]
        })

        let nextGeneration = UUID().uuidString
        try await Task.detached(priority: .utility) {
            try ledger.stageDelta(
                sourceID: sourceID, baseGeneration: generation, generation: nextGeneration,
                albumUpdates: outcome.albumUpdates, memberUpdates: outcome.memberUpdates, songCount: outcome.songCount
            )
        }.value
        let watermark = max(feed?.newestChange ?? marker.modifiedSince, marker.modifiedSince)
        plog("⚡️ Subsonic album ledger source=\(sourceID.prefix(8)): \(result.listing.count) album(s) listed, "
             + "\(result.fetched.count) checked, +\(outcome.addedSongIDs.count) -\(outcome.removedSongIDs.count) song(s)")
        return SongCatalogChanges(
            upserts: upserts,
            authoritativeSongIDs: nil,
            hierarchyItems: upserts.flatMap(\.providerHierarchyItems),
            marker: ServerCatalogSyncMarker(
                catalogRevision: revision ?? marker.catalogRevision, modifiedSince: watermark,
                itemCount: outcome.songCount, albumLedgerGeneration: nextGeneration
            ),
            verifiedDeletedSongIDs: deleted
        )
    }

    /// 这一轮按专辑增量做不了、交回完整走查;记一行原因(真机诊断里要看得出为什么又整库走了一遍)。
    private func ledgerFallback(_ reason: String) -> PagedSongCatalogError {
        plog("↷ Subsonic album ledger source=\(sourceID.prefix(8)): \(reason); walking the catalogue")
        return .unavailable
    }

    private struct LedgerDelta {
        let fetched: [LedgerFetchedAlbum]
        let listing: LedgerAlbumListing
        let outcome: SubsonicAlbumLedgerPlanner.Outcome
    }

    /// 一轮整份专辑比对做到哪了。切到后台、断线打断之后,服务端没再扫过就从这里接着比、接着拉,不从第一页重来。
    /// 只在内存里:读到过哪些专辑记在账本那份打开的比对里,两边要对得上才接着用。
    private struct AlbumComparison: Sendable {
        let generation: String
        let base: String
        let revision: String?
        let scopes: [String]
        let hinted: Set<String>
        var listing = LedgerListingProgress()
        var isListed = false
        var fetched: [LedgerFetchedAlbum] = []
    }

    /// 被打断的比对,按音乐源留着(换线路会换连接,所以不放在连接上);下一轮取走,用不上就丢。
    private static let interruptedComparisons = OSAllocatedUnfairLock<[String: AlbumComparison]>(initialState: [:])
    /// 留着等下一轮用的专辑至多带这么多首歌,再多的下一轮重拉。
    private static let maxInterruptedSongs = 10_000

    private func comparedDelta(
        ledger: SubsonicAlbumLedgerStore, base: SubsonicAlbumLedgerStore.Committed, revision: String?,
        hinted: Set<String>, missing: Set<String>, progress: SongCatalogChangeProgress?
    ) async throws -> LedgerDelta {
        if organizesByLibrary, libraryScope == nil { try await prepareLibraryScope(refreshing: false) }
        var work = try await openComparison(ledger: ledger, base: base.generation, revision: revision, hinted: hinted)
        do {
            return try await comparedDelta(&work, ledger: ledger, base: base, missing: missing, progress: progress)
        } catch {
            if revision != nil, OperationCancellationPolicy.isCancellation(error) || SourceNetworkFailurePolicy.isNetworkFailure(error) {
                var songs = 0
                work.fetched = Array(work.fetched.prefix { album in
                    songs += album.children?.count ?? 0
                    return songs <= Self.maxInterruptedSongs
                })
                let interrupted = work, sourceID = self.sourceID
                Self.interruptedComparisons.withLock { $0[sourceID] = interrupted }
            }
            throw error
        }
    }

    private func openComparison(
        ledger: SubsonicAlbumLedgerStore, base: String, revision: String?, hinted: Set<String>
    ) async throws -> AlbumComparison {
        let sourceID = self.sourceID, scopes = albumScopes
        if let saved = Self.interruptedComparisons.withLock({ $0.removeValue(forKey: sourceID) }),
           let revision, saved.revision == revision, saved.base == base, saved.scopes == scopes, hinted.isSubset(of: saved.hinted),
           ledger.canResumeComparison(sourceID: sourceID, generation: saved.generation, base: base) {
            plog("⚡️ Subsonic album ledger source=\(sourceID.prefix(8)): resuming after \(saved.listing.albums.count) album(s), "
                 + "\(saved.fetched.count) already checked")
            return saved
        }
        let generation = UUID().uuidString
        try await Task.detached(priority: .utility) {
            try ledger.beginComparison(sourceID: sourceID, generation: generation, base: base)
        }.value
        return AlbumComparison(generation: generation, base: base, revision: revision, scopes: scopes, hinted: hinted)
    }

    private func comparedDelta(
        _ work: inout AlbumComparison, ledger: SubsonicAlbumLedgerStore, base: SubsonicAlbumLedgerStore.Committed,
        missing: Set<String>, progress: SongCatalogChangeProgress?
    ) async throws -> LedgerDelta {
        let sourceID = self.sourceID, generation = work.generation
        if !work.isListed {
            guard try await readAlbumListing(
                ledger: ledger, generation: generation, progress: &work.listing, comparing: true, hinted: work.hinted
            ) else { throw ledgerFallback("album listing incomplete") }
            work.isListed = true
        }
        let listing = work.listing.albums
        let budget = min(Self.maxDeltaAlbums, SubsonicAlbumLedgerPlanner.refetchBudget(albumCount: listing.count))
        guard listing.signatures.count <= budget else {
            throw ledgerFallback("\(listing.signatures.count) of \(listing.count) album(s) changed, over the budget of \(budget)")
        }
        let vanished = try await Task.detached(priority: .utility) {
            try ledger.vanishedAlbums(sourceID: sourceID, generation: generation, limit: budget + 1)
        }.value
        let affected = Set(listing.signatures.keys).union(vanished).union(work.hinted)
        guard affected.count <= budget else {
            throw ledgerFallback("\(affected.count) album(s) to refetch, over the budget of \(budget)")
        }
        return try await ledgerDelta(
            ledger: ledger, base: base, affected: affected.sorted(), missing: missing,
            listing: listing, fetched: &work.fetched, progress: progress
        )
    }

    /// `fetched`:这一轮已经拉过的专辑,拉到的接着往里加,中途抛错时留给下一轮。
    private func ledgerDelta(
        ledger: SubsonicAlbumLedgerStore, base: SubsonicAlbumLedgerStore.Committed,
        affected: [String], missing: Set<String>, listing: LedgerAlbumListing?,
        fetched partial: inout [LedgerFetchedAlbum], progress: SongCatalogChangeProgress?
    ) async throws -> LedgerDelta {
        try await ledgerFetchAlbums(affected, into: &partial, progress: progress)
        let fetched = partial.sorted { $0.albumID < $1.albumID }
        let seen = fetched.flatMap { $0.children?.map(\.id) ?? [] }
        guard Set(seen).count == seen.count else { throw PagedSongCatalogError.snapshotChangedDuringPagination }
        let sourceID = self.sourceID
        let previous = try await Task.detached(priority: .utility) {
            var members = try ledger.members(sourceID: sourceID, albumIDs: affected)
            let others = Set(seen).union(missing).subtracting(members.keys)
            for (songID, albumID) in try ledger.albumIDs(sourceID: sourceID, songIDs: others) { members[songID] = albumID }
            return members
        }.value
        var resolved = listing ?? LedgerAlbumListing()
        for entry in fetched where entry.children != nil && resolved.signatures[entry.albumID] == nil {
            resolved.signatures[entry.albumID] = entry.signature
        }
        let outcome = SubsonicAlbumLedgerPlanner.outcome(
            committedSongCount: base.songCount, previousMembers: previous, affectedAlbumIDs: Set(affected),
            fetched: fetched.map { SubsonicAlbumLedgerPlanner.FetchedAlbum(albumID: $0.albumID, songIDs: $0.children?.map(\.id)) },
            listedSignatures: resolved.signatures, missingSongIDs: missing
        )
        return LedgerDelta(fetched: fetched, listing: resolved, outcome: outcome)
    }

    func recordAlbumListing(
        ledger: SubsonicAlbumLedgerStore, generation: String, committed: String?,
        serverCount: Int?, onPage: AlbumLedgerPageHandler? = nil
    ) async throws -> Int? {
        try await connect()
        if organizesByLibrary, libraryScope == nil { try await prepareLibraryScope(refreshing: false) }
        let sourceID = self.sourceID
        try await Task.detached(priority: .utility) {
            try ledger.beginListing(sourceID: sourceID, generation: generation,
                                    committedGeneration: committed, serverItemCount: serverCount)
        }.value
        var read = LedgerListingProgress()
        guard try await readAlbumListing(
            ledger: ledger, generation: generation, progress: &read, comparing: false, onPage: onPage
        ) else { return nil }
        let listing = read.albums
        try Task.checkCancellation()
        try await Task.detached(priority: .utility) {
            try ledger.finishListing(sourceID: sourceID, generation: generation)
        }.value
        if catalogScanID != nil, albumMetadataTask == nil {
            catalogAlbums = listing.metadata
            pagedAlbumGeneration = listing.count > listing.metadata.count ? generation : nil
            overlappingAlbumLibraries = false
            seededAlbumMetadataPreparationID = catalogPreparationID
            albumMetadataTask = Task {}
        }
        return listing.count
    }

    func albumEnrichmentForPage(_ children: [SubsonicChild]) async throws -> ServerCatalogEnrichment? {
        guard let generation = pagedAlbumGeneration, let ledger = albumLedgerStore,
              seededAlbumMetadataPreparationID == catalogPreparationID else { return nil }
        let ids = Set(children.compactMap(\.albumId).filter { catalogAlbums[$0] == nil })
        guard !ids.isEmpty else { return nil }
        let sourceID = self.sourceID
        let metadata = try await Task.detached(priority: .utility) {
            try ledger.walkMetadata(sourceID: sourceID, generation: generation, albumIDs: ids)
        }.value
        return ServerCatalogEnrichment(albums: metadata)
    }

    func readyCatalogEnrichment(scanID: UUID) async -> ServerCatalogEnrichment? {
        guard catalogScanID == scanID, seededAlbumMetadataPreparationID == catalogPreparationID else { return nil }
        return ServerCatalogEnrichment(albums: catalogAlbums, hasOverlappingLibraries: overlappingAlbumLibraries)
    }

    /// 与完整走查收尾时专辑补全用的同一份映射(`albumMetadataPage`)。
    func catalogAlbumMetadata(from album: AlbumSummary, scope: String) -> ServerCatalogAlbumMetadata {
        let artistNames = Self.distinctArtistNames(from: album.artists)
        return ServerCatalogAlbumMetadata(
            id: album.id,
            artist: Self.cleaned(album.artist, unknown: "[Unknown Artist]"),
            artists: artistNames.count > 1 ? artistNames : nil,
            created: album.created.flatMap(Self.parseCatalogDate),
            libraryID: scope.isEmpty ? libraryScope?.soleLibraryID : scope,
            releaseType: album.releaseTypes?.value, version: album.version?.value
        )
    }

    // MARK: - 专辑列表

    private static let maxDeltaAlbums = 5_000
    private static let cachedAlbumCount = 8_000

    private struct LedgerAlbumListing: Sendable {
        var count = 0
        var signatures: [String: String] = [:]
        var metadata: [String: ServerCatalogAlbumMetadata] = [:]
    }

    /// 专辑列表读到哪个库的哪一页。
    private struct LedgerListingProgress: Sendable {
        var scopeIndex = 0
        var offset = 0
        /// 这个库的 search3 不给专辑,改用 getAlbumList2。
        var usesAlbumList = false
        var albums = LedgerAlbumListing()
    }

    /// 从 `progress` 记着的那一页往下读到最后一页;每处理完一页才往前记。返回 false:列表读不全或前后对不上,用不了。
    private func readAlbumListing(
        ledger: SubsonicAlbumLedgerStore, generation: String, progress: inout LedgerListingProgress,
        comparing: Bool, hinted: Set<String> = [], onPage: AlbumLedgerPageHandler? = nil
    ) async throws -> Bool {
        let sourceID = self.sourceID
        let wide = SubsonicSearch3Policy.supportsWideAlbumSearch(isOpenSubsonic: isOpenSubsonic, serverType: serverType)
        let scopes = albumScopes
        while progress.scopeIndex < scopes.count {
            let scope = scopes[progress.scopeIndex]
            while true {
                try Task.checkCancellation()
                let usesSearch = wide && !progress.usesAlbumList
                guard let page = try await ledgerAlbumPage(offset: progress.offset, scope: scope, search: usesSearch) else {
                    guard usesSearch, progress.offset == 0 else { return false }
                    progress.usesAlbumList = true
                    continue
                }
                if page.isEmpty { break }
                let count = progress.albums.count + page.count
                guard SubsonicCatalogPagingPolicy.isWithinSongLimit(count) else { return false }
                var signatures: [String: String] = [:]
                var metadata: [String: ServerCatalogAlbumMetadata] = [:]
                for entry in page {
                    let id = entry.summary.id
                    guard !id.isEmpty, signatures[id] == nil else { return false }
                    signatures[id] = SubsonicAlbumSignature.signature(scope: scope, album: entry.raw)
                    metadata[id] = catalogAlbumMetadata(from: entry.summary, scope: scope)
                }
                if comparing {
                    let changed = try await Task.detached(priority: .utility) { [signatures] in
                        try ledger.compareListing(sourceID: sourceID, generation: generation, signatures: signatures)
                    }.value
                    for (id, signature) in signatures where changed.contains(id) || hinted.contains(id) {
                        guard progress.albums.signatures.count < Self.maxDeltaAlbums else { return false }
                        progress.albums.signatures[id] = signature
                        progress.albums.metadata[id] = metadata[id]
                    }
                } else {
                    let spill = count > Self.cachedAlbumCount
                    try await Task.detached(priority: .utility) { [signatures, metadata] in
                        try ledger.appendListing(sourceID: sourceID, generation: generation, signatures: signatures,
                                                 metadata: spill ? metadata : [:])
                    }.value
                    if !spill { progress.albums.metadata.merge(metadata) { _, new in new } }
                }
                progress.albums.count = count
                progress.offset += page.count
                await onPage?()
            }
            progress.scopeIndex += 1
            progress.offset = 0
            progress.usesAlbumList = false
        }
        return true
    }

    /// 一页专辑;search3 的结果里压根没有 album 时返回 nil(调用方换 getAlbumList2)。
    private func ledgerAlbumPage(offset: Int, scope: String, search: Bool) async throws -> [LedgerAlbumEntry]? {
        let folder = scope.isEmpty ? [] : [URLQueryItem(name: "musicFolderId", value: scope)]
        if search {
            let container: LedgerAlbumSearchContainer = try await requestJSON("search3", query: [
                URLQueryItem(name: "query", value: ""), URLQueryItem(name: "artistCount", value: "0"),
                URLQueryItem(name: "songCount", value: "0"), URLQueryItem(name: "albumCount", value: "2000"),
                URLQueryItem(name: "albumOffset", value: String(offset)),
            ] + folder)
            guard let result = container.searchResult3 else { return nil }
            return result.album?.values ?? (offset == 0 ? nil : [])
        }
        let container: LedgerAlbumListContainer = try await requestJSON("getAlbumList2", query: [
            URLQueryItem(name: "type", value: "alphabeticalByName"), URLQueryItem(name: "size", value: "500"),
            URLQueryItem(name: "offset", value: String(offset)),
        ] + folder)
        guard let result = container.albumList2 else { return nil }
        return result.album?.values ?? []
    }

    // MARK: - 逐张重拉

    struct LedgerFetchedAlbum: Sendable {
        let albumID: String
        /// nil:服务端说这张专辑没了(找不到,或一首歌都没剩)。
        let children: [SubsonicChild]?
        let album: AlbumWithSongs?
        var signature: String? = nil
    }

    /// 已经在 `results` 里的不再拉;拉到一张加一张,中途抛错时已拉到的都在。
    private func ledgerFetchAlbums(
        _ albumIDs: [String], into results: inout [LedgerFetchedAlbum], progress: SongCatalogChangeProgress?
    ) async throws {
        let wanted = Set(albumIDs)
        results.removeAll { !wanted.contains($0.albumID) }
        let done = Set(results.map(\.albumID))
        let pending = albumIDs.filter { !done.contains($0) }
        guard !albumIDs.isEmpty else { return }
        let total = albumIDs.count
        progress?(results.count, total)
        guard !pending.isEmpty else { return }
        results.reserveCapacity(total)
        try await withThrowingTaskGroup(of: LedgerFetchedAlbum.self) { group in
            let initialCount = min(SubsonicCatalogPagingPolicy.legacyAlbumConcurrency, pending.count)
            for albumID in pending.prefix(initialCount) {
                group.addTask { [self] in try await ledgerFetchAlbum(albumID) }
            }
            var nextIndex = initialCount
            while let result = try await group.next() {
                results.append(result)
                progress?(results.count, total)
                if nextIndex < pending.count {
                    let albumID = pending[nextIndex]
                    nextIndex += 1
                    group.addTask { [self] in try await ledgerFetchAlbum(albumID) }
                }
            }
        }
    }

    private func ledgerFetchAlbum(_ albumID: String) async throws -> LedgerFetchedAlbum {
        let container: LedgerAlbumDetailContainer = try await responseJSON("getAlbum", query: [URLQueryItem(name: "id", value: albumID)])
        guard container.status == "ok" else {
            // 70:请求的数据不存在。
            if container.error?.code == 70 { return LedgerFetchedAlbum(albumID: albumID, children: nil, album: nil) }
            throw Self.error(from: container.error)
        }
        guard let detail = container.album, detail.value.id.map({ $0 == albumID }) ?? true else {
            throw SourceError.connectionFailed("Subsonic getAlbum returned a different album")
        }
        // Navidrome 的曲目数把已丢失的文件也算进去,这里只认返回的歌本身是完整、不重复的。
        let album = detail.value
        let songs = album.song ?? []
        guard songs.allSatisfy({ !$0.id.isEmpty }), Set(songs.map(\.id)).count == songs.count else {
            throw SourceError.connectionFailed("Subsonic getAlbum returned an incomplete song list")
        }
        let playable = songs.filter { $0.isVideo != true }
        return LedgerFetchedAlbum(albumID: albumID, children: playable.isEmpty ? nil : playable, album: album, signature: detail.signature)
    }

    /// 重拉的专辑里的歌,按完整走查收尾时的样子造(先按专辑信息建行,再套专辑补全),
    /// 这样同一首歌在增量与完整走查里得到同一行,不会来回重写。
    private func ledgerScannedSongs(_ fetched: [LedgerFetchedAlbum], listing: LedgerAlbumListing) -> [ConnectorScannedSong] {
        var albums: [String: ServerCatalogAlbumMetadata] = [:]
        for entry in fetched where entry.children != nil {
            albums[entry.albumID] = listing.metadata[entry.albumID] ?? entry.album.map { album -> ServerCatalogAlbumMetadata in
                let artistNames = Self.distinctArtistNames(from: album.artists)
                return ServerCatalogAlbumMetadata(
                    id: entry.albumID, artist: Self.cleaned(album.artist, unknown: "[Unknown Artist]"),
                    artists: artistNames.count > 1 ? artistNames : nil,
                    created: album.created.flatMap(Self.parseCatalogDate), libraryID: libraryScope?.soleLibraryID,
                    releaseType: album.releaseTypes?.value, version: album.version?.value
                )
            }
        }
        let saved = catalogAlbums
        catalogAlbums.merge(albums) { _, new in new }
        defer { catalogAlbums = saved }
        let enrichment = ServerCatalogEnrichment(albums: albums)
        return fetched.flatMap { entry in
            (entry.children ?? []).map { child in
                let song = enrichment.applying(to: buildSong(from: child))
                return ConnectorScannedSong(
                    song: song,
                    displayName: child.title ?? song.title,
                    titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(child.title),
                    folderLocation: libraryFolderLocation(for: child)
                )
            }
        }
    }

    // MARK: - 服务端状态与变化源

    private func ledgerRevisionWaitingForServerScan() async throws -> String? {
        let deadline = Date().addingTimeInterval(Self.ledgerServerScanWait)
        while true {
            do {
                return try await stableSongCatalogRevision()
            } catch PagedSongCatalogError.serverScanInProgress {
                guard Date() < deadline else { throw PagedSongCatalogError.serverScanInProgress }
                try await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// Navidrome 网页端接口的变化源;不是 Navidrome、登录不了、接口不认排序时为 nil,只按专辑比对。
    private func navidromeChangeFeed(since watermark: Date) async -> NavidromeCatalogChangeFeed.Changes? {
        guard serverType?.lowercased() == "navidrome" else { return nil }
        let libraryIDs = libraryScope?.includedLibraryIDs.map { Set($0) }
        do {
            return try await withNavidromeAdmin { session, baseURL, load in
                try await NavidromeCatalogChangeFeed.changes(
                    since: watermark, libraryIDs: libraryIDs, baseURL: baseURL, session: &session, load: load
                )
            }
        } catch {
            if OperationCancellationPolicy.isCancellation(error) { return nil }
            plog("Navidrome change feed unavailable source=\(sourceID.prefix(8)): \(error.localizedDescription)")
            return nil
        }
    }
}

/// 专辑列表里的一条:原样的 JSON(算指纹)与解好的摘要(补全信息)。
struct LedgerAlbumEntry: Decodable, Sendable {
    let raw: SubsonicLedgerJSON
    let summary: AlbumSummary

    init(from decoder: Decoder) throws {
        raw = try SubsonicLedgerJSON(from: decoder)
        summary = try AlbumSummary(from: decoder)
    }
}

private struct LedgerAlbumSearchContainer: SubsonicResponseContainer {
    struct Result: Decodable { let album: SubsonicStrictList<LedgerAlbumEntry>? }
    let status: String
    let error: SubsonicError?
    let searchResult3: Result?
}

private struct LedgerAlbumListContainer: SubsonicResponseContainer {
    struct Result: Decodable { let album: SubsonicStrictList<LedgerAlbumEntry>? }
    let status: String
    let error: SubsonicError?
    let albumList2: Result?
}

/// 原生增量没有专辑列表。从 getAlbum 取同一组摘要字段，排除歌曲数组，避免下一轮重复拉取。
private struct LedgerAlbumDetailContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let album: Detail?

    struct Detail: Decodable {
        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        let value: AlbumWithSongs
        let signature: String

        init(from decoder: Decoder) throws {
            value = try AlbumWithSongs(from: decoder)
            let container = try decoder.container(keyedBy: Key.self)
            var fields: [String: SubsonicLedgerJSON] = [:]
            for key in container.allKeys where key.stringValue != "song" {
                fields[key.stringValue] = try container.decode(SubsonicLedgerJSON.self, forKey: key)
            }
            signature = SubsonicAlbumSignature.signature(scope: "", album: .object(fields))
        }
    }
}
