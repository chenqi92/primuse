import Foundation
import PrimuseKit

/// Subsonic 系按专辑增量同步。
///
/// 这一族没有「自某时以来改了哪些歌」的接口。完整走查时记下每张专辑的指纹与每首歌所在的专辑
/// (`SubsonicAlbumLedgerStore`),之后的扫描:
/// 1. `getScanStatus` 没变 —— 服务端没扫过,曲库没变,什么都不拉;
/// 2. 列一遍专辑(每页两千张),只对新出现、指纹变了的专辑 `getAlbum`;账本里有、列表里没了的专辑也逐张问,
///    服务端说找不到或一首歌都没剩,整张移除;
/// 3. Navidrome 再看一眼网页端接口的变化源(`NavidromeCatalogChangeFeed`):只改了标签、删了专辑里几首这两种
///    专辑指纹看不出来的改动,在那里看得见;用不了就跳过;
/// 4. 账本里的歌数对不上服务端报的歌数(有指纹与变化源都没看出来的改动)时,交回完整走查。
/// 服务端逐张确认过的删除直接进删除对账(`SongCatalogChanges.verifiedDeletedSongIDs`),不用再等一次完整走查。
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

        guard let listing = try await ledgerAlbumListing() else { throw PagedSongCatalogError.unavailable }
        let committedSignatures = try await Task.detached(priority: .utility) {
            try ledger.signatures(sourceID: sourceID)
        }.value
        let feed = await navidromeChangeFeed(since: marker.modifiedSince)
        if feed?.isTruncated == true {
            plog("↷ Navidrome change feed overflowed source=\(sourceID.prefix(8)); walking the catalogue")
            throw PagedSongCatalogError.unavailable
        }
        let diff = SubsonicAlbumLedgerPlanner.diff(
            committed: committedSignatures, listed: listing.signatures, alsoChanged: feed?.changedAlbumIDs ?? []
        )
        let budget = SubsonicAlbumLedgerPlanner.refetchBudget(
            albumCount: max(listing.signatures.count, committedSignatures.count)
        )
        guard diff.count <= budget else {
            plog("↷ \(diff.count) album(s) changed (budget \(budget)) source=\(sourceID.prefix(8)); walking the catalogue")
            throw PagedSongCatalogError.unavailable
        }

        let affected = diff.changed + diff.vanished
        let fetched = try await ledgerFetchAlbums(affected, progress: progress)
        let missing = feed?.missingSongIDs ?? []
        let seen = fetched.flatMap { $0.children?.map(\.id) ?? [] }
        let previousMembers = try await Task.detached(priority: .utility) { () -> [String: String] in
            var members = try ledger.members(sourceID: sourceID, albumIDs: affected)
            let others = Set(seen).union(missing).subtracting(members.keys)
            for (songID, albumID) in try ledger.albumIDs(sourceID: sourceID, songIDs: others) { members[songID] = albumID }
            return members
        }.value
        let outcome = SubsonicAlbumLedgerPlanner.outcome(
            committedSongCount: base.songCount,
            previousMembers: previousMembers,
            affectedAlbumIDs: Set(affected),
            fetched: fetched.map { SubsonicAlbumLedgerPlanner.FetchedAlbum(albumID: $0.albumID, songIDs: $0.children?.map(\.id)) },
            listedSignatures: listing.signatures,
            missingSongIDs: missing
        )
        let serverCount = SubsonicAlbumLedgerPlanner.itemCount(fromRevision: revision)
        if SubsonicAlbumLedgerPlanner.countDisagrees(
            countComparable: base.countComparable, ledgerSongCount: outcome.songCount, serverItemCount: serverCount
        ) {
            plog("↷ Subsonic album ledger counts \(outcome.songCount), server reports \(serverCount ?? -1) source=\(sourceID.prefix(8)); walking the catalogue")
            throw PagedSongCatalogError.unavailable
        }

        let carried = SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(
            ids: knownEntries.map { $0.id }, paths: knownEntries.map { $0.filePath }
        ) { NavidromeCanonicalIDPolicy.canonicalID($0) }
        let knownIDs = Set(knownEntries.map { $0.id })
        let upserts = ledgerScannedSongs(fetched, listing: listing).map { scanned in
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
        plog("⚡️ Subsonic album ledger source=\(sourceID.prefix(8)): \(listing.signatures.count) album(s) listed, "
             + "\(diff.changed.count) changed, \(diff.vanished.count) vanished, feed=\(feed == nil ? "off" : "\(feed?.changedAlbumIDs.count ?? 0)/\(missing.count)"), "
             + "+\(outcome.addedSongIDs.count) -\(outcome.removedSongIDs.count) song(s)")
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

    /// 完整走查开始前的整库专辑指纹,见 `AlbumLedgerSignatureProviding`。
    /// 这一步已完整遍历整库专辑并构造出 `ServerCatalogAlbumMetadata`，直接复用于本轮走查的专辑补全，
    /// 避免歌曲分页时重复拉取整库专辑以及收尾提交时因补全差异把整库歌曲重写第二遍。
    func albumLedgerSignatures(onPage: AlbumLedgerPageHandler? = nil) async throws -> [String: String]? {
        try await connect()
        guard let listing = try await ledgerAlbumListing(onPage: onPage) else { return nil }
        if catalogScanID != nil, albumMetadataTask == nil {
            catalogAlbums = listing.metadata
            overlappingAlbumLibraries = false
            seededAlbumMetadataPreparationID = catalogPreparationID
            albumMetadataTask = Task {}
        }
        return listing.signatures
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

    struct LedgerAlbumListing: Sendable {
        var signatures: [String: String] = [:]
        var metadata: [String: ServerCatalogAlbumMetadata] = [:]
    }

    /// 整库专辑:指纹与补全信息。服务端列不全(不认偏移、列表里没有专辑)或同一张专辑出现在两个库里时返回 nil。
    private func ledgerAlbumListing(onPage: AlbumLedgerPageHandler? = nil) async throws -> LedgerAlbumListing? {
        if organizesByLibrary, libraryScope == nil { try await prepareLibraryScope(refreshing: false) }
        let wide = SubsonicSearch3Policy.supportsWideAlbumSearch(isOpenSubsonic: isOpenSubsonic, serverType: serverType)
        var listing = LedgerAlbumListing()
        for scope in albumScopes {
            var offset = 0
            var usesSearch = wide
            var previousFirstID: String?
            while true {
                try Task.checkCancellation()
                guard let page = try await ledgerAlbumPage(offset: offset, scope: scope, search: usesSearch) else {
                    guard usesSearch, offset == 0 else { return nil }
                    usesSearch = false
                    continue
                }
                if page.isEmpty { break }
                guard page.first?.summary.id != previousFirstID,
                      SubsonicCatalogPagingPolicy.isWithinAlbumLimit(listing.signatures.count + page.count) else { return nil }
                previousFirstID = page.first?.summary.id
                for entry in page {
                    let albumID = entry.summary.id
                    guard listing.signatures[albumID] == nil else { return nil }
                    listing.signatures[albumID] = SubsonicAlbumSignature.signature(scope: scope, album: entry.raw)
                    listing.metadata[albumID] = catalogAlbumMetadata(from: entry.summary, scope: scope)
                }
                offset += page.count
                await onPage?()
            }
        }
        return listing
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
    }

    private func ledgerFetchAlbums(_ albumIDs: [String], progress: SongCatalogChangeProgress?) async throws -> [LedgerFetchedAlbum] {
        guard !albumIDs.isEmpty else { return [] }
        let total = albumIDs.count
        progress?(0, total)
        return try await withThrowingTaskGroup(of: LedgerFetchedAlbum.self) { group in
            let initialCount = min(SubsonicCatalogPagingPolicy.legacyAlbumConcurrency, total)
            for albumID in albumIDs.prefix(initialCount) {
                group.addTask { [self] in try await ledgerFetchAlbum(albumID) }
            }
            var nextIndex = initialCount
            var results: [LedgerFetchedAlbum] = []
            results.reserveCapacity(total)
            while let result = try await group.next() {
                results.append(result)
                progress?(results.count, total)
                if nextIndex < total {
                    let albumID = albumIDs[nextIndex]
                    nextIndex += 1
                    group.addTask { [self] in try await ledgerFetchAlbum(albumID) }
                }
            }
            return results.sorted { $0.albumID < $1.albumID }
        }
    }

    private func ledgerFetchAlbum(_ albumID: String) async throws -> LedgerFetchedAlbum {
        let container: AlbumContainer = try await responseJSON("getAlbum", query: [URLQueryItem(name: "id", value: albumID)])
        guard container.status == "ok" else {
            // 70:请求的数据不存在。
            if container.error?.code == 70 { return LedgerFetchedAlbum(albumID: albumID, children: nil, album: nil) }
            throw Self.error(from: container.error)
        }
        guard let album = container.album, album.id.map({ $0 == albumID }) ?? true else {
            throw SourceError.connectionFailed("Subsonic getAlbum returned a different album")
        }
        // Navidrome 的曲目数把已丢失的文件也算进去,这里只认返回的歌本身是完整、不重复的。
        let songs = album.song ?? []
        guard songs.allSatisfy({ !$0.id.isEmpty }), Set(songs.map(\.id)).count == songs.count else {
            throw SourceError.connectionFailed("Subsonic getAlbum returned an incomplete song list")
        }
        let playable = songs.filter { $0.isVideo != true }
        return LedgerFetchedAlbum(albumID: albumID, children: playable.isEmpty ? nil : playable, album: album)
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
