import Foundation
import PrimuseKit

/// 有界的目录分组与范围读取入口:不经过整库驻留数组,也不使用被大曲库门禁拦截的旧命名(`songs(for...:)`),
/// 统一经「待写登记 → 行缓存 → 目录」返回(默认上限 `LibraryScale.maxMaterializedRows` = 5,000)。
extension MusicLibrary {
    static let boundedCollectionSongLimit = LibraryScale.maxMaterializedRows

    /// 一张专辑的可见歌曲(碟号、曲号、标题顺序)。
    func albumSongs(_ albumID: String) -> [Song] {
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel,
              let resolved = songsOutsideTheModel(forAlbum: albumID, lookup: lookup) else { return [] }
        return resolved
    }

    /// `albumSongs`,但目录答不了时给 nil:调用方要靠这份歌写东西(手动发行类别)时,读失败不能当成「专辑里没有歌」。
    func albumSongsIfReadable(_ albumID: String) -> [Song]? {
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        return songsOutsideTheModel(forAlbum: albumID, lookup: lookup)
    }

    func boundedSongs(forAlbum albumID: String) -> [Song] {
        albumSongs(albumID)
    }

    // MARK: 给视图用:行在主线程外读

    /// `albumSongs`,行在主线程外读,待写登记、停用源与排队的字段改动回到主线程上套(同 `artworkOwnerSongs`)。
    /// 视图 body 里不能同步读:目录的读连接池只有两条,被整库计算占着时主线程排在后面等,等过看门狗的时限就被杀
    /// (PM-D1J4W9、PM-NTWKF2)。nil:目录此刻答不了(不是「专辑里没有歌」);没开目录时与 `albumSongs` 一样是空的。
    func albumSongsOffTheMain(_ albumID: String) async -> [Song]? {
        guard catalogHost != nil else { return [] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog, limit = LibraryScale.maxMaterializedRows
        do {
            let rows = try await Self.readOffTheMain {
                try catalog.songs(rowids: catalog.albumSongRowList(albumID: albumID).rowids.prefix(limit))
            }
            return albumSongs(fromRows: rows, albumID: albumID, pending: pending)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// `artistSongs`,行在主线程外读;只当过专辑艺人的人取名下各张专辑的歌(同 `songsOutsideTheModel(forArtist:)`)。
    /// nil 与空的意思同 `albumSongsOffTheMain`。
    func artistSongsOffTheMain(_ artistID: String) async -> [Song]? {
        guard catalogHost != nil else { return [] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog, limit = LibraryScale.maxMaterializedRows
        do {
            let read = try await Self.readOffTheMain { () throws -> (direct: [Song], albums: [(id: String, rows: [Song])]) in
                let rowids = try catalog.artistSongRowList(artistID: artistID).rowids
                if !rowids.isEmpty { return (try catalog.songs(rowids: rowids.prefix(limit)), []) }
                var albums: [(id: String, rows: [Song])] = []
                var count = 0
                for albumID in try catalog.albumOnlyArtistAlbumIDs(id: artistID) where count < limit {
                    let rows = try catalog.songs(rowids: catalog.albumSongRowList(albumID: albumID).rowids.prefix(limit))
                    albums.append((albumID, rows))
                    count += rows.count
                }
                return ([], albums)
            }
            if !read.direct.isEmpty {
                return currentSongs(fromRows: read.direct, pending: pending) { self.song($0, includesArtistID: artistID) }.songs
            }
            let songs = read.albums.flatMap { albumSongs(fromRows: $0.rows, albumID: $0.id, pending: pending) }
            return Array(songs.prefix(limit))
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 「我喜欢」的成员还要剔除播客。缓存失效后连这一步也在后台查，待写入或改名的行再按当前分类判断。
    func playlistMemberIDsOffTheMain(_ id: String) async -> [String]? {
        guard id == Self.likedSongsPlaylistID else { return playlistMemberIDs(id) }
        guard let host = catalogHost, let lookup = lookupOutsideTheModel, !host.mirror.readsAreFrozen else {
            return playlistMemberIDs(id, excludingPodcasts: [])
        }
        let revision = (host.mirror.mirroredStoreRevision ?? host.revisions.catalogRevision)
            &+ Int64(bitPattern: localPodcastContentRevision)
        let membership = playlistMembershipRevision
        let canCache = lookup.pendingWrites.pendingCount == 0 && queuedSongFieldEdits.isEmpty && preparingDisabledSourceIDs == nil
        if canCache, let memo = likedPodcastIDsOutsideTheModelMemo,
           memo.catalog == revision, memo.membership == membership {
            return playlistMemberIDs(id, excludingPodcasts: memo.ids)
        }
        let liked = rawSongIDs(forPlaylist: id)
        var podcasts = Set<String>()
        var verdicts: [String: ListeningContentKind] = [:]
        let page = LibraryScale.maxMaterializedRows
        do {
            for start in stride(from: 0, to: liked.count, by: page) {
                guard !Task.isCancelled else { return nil }
                let batch = Array(liked[start..<min(start + page, liked.count)])
                let edited = Set(batch.filter { queuedSongFieldEdits[$0] != nil })
                let (stored, changed) = try await Self.readOffTheMain {
                    let pending = lookup.pendingWrites.lookups(batch)
                    var direct: [String] = [], overlay: [String] = []
                    for (offset, id) in batch.enumerated() {
                        if !edited.contains(id), case .unknown = pending?[offset] ?? .unknown {
                            direct.append(id)
                        } else {
                            overlay.append(id)
                        }
                    }
                    return (try lookup.catalog.songIDsAtPoint(direct, kinds: [.podcast]), try lookup.songs(ids: overlay))
                }
                podcasts.formUnion(stored)
                for row in changed {
                    if let song = withQueuedFieldEdits(row), isLocalPodcastOutsideTheModel(song, genreVerdicts: &verdicts) {
                        podcasts.insert(song.id)
                    }
                }
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
        guard !Task.isCancelled, membership == playlistMembershipRevision else { return nil }
        if canCache, deviceLocalExcludedSongIdentities.isEmpty, lookup.pendingWrites.pendingCount == 0,
           queuedSongFieldEdits.isEmpty, preparingDisabledSourceIDs == nil,
           revision == (host.mirror.mirroredStoreRevision ?? host.revisions.catalogRevision) &+ Int64(bitPattern: localPodcastContentRevision) {
            likedPodcastIDsOutsideTheModelMemo = (revision, membership, podcasts)
        }
        return playlistMemberIDs(id, excludingPodcasts: podcasts)
    }

    /// 收藏多图拼图抽样艺人的可见歌曲:在主线程外按跨度抽样至多 `limit` 首,跨越名下不同专辑,
    /// 避免为挑 4 张封面把几千首整批反序列化与主线程过滤。nil:目录此刻答不了。
    func collageCandidateSongsOffTheMain(forArtist artistID: String, limit: Int = 128) async -> [Song]? {
        guard limit > 0, catalogHost != nil else { return [] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog, cap = min(limit, LibraryScale.maxMaterializedRows)
        do {
            let read = try await Self.readOffTheMain { () throws -> (direct: [Song], albums: [(id: String, rows: [Song])]) in
                let rowids = try catalog.artistSongRowList(artistID: artistID).rowids
                if !rowids.isEmpty {
                    let sampled = QuickAccessArtworkPolicy.sampledIndices(count: rowids.count, limit: cap).map { rowids[$0] }
                    return (try catalog.songs(rowids: sampled), [])
                }
                let albumIDs = try catalog.albumOnlyArtistAlbumIDs(id: artistID)
                guard !albumIDs.isEmpty else { return ([], []) }
                let albumIndices = QuickAccessArtworkPolicy.sampledIndices(count: albumIDs.count, limit: min(cap, 32))
                let perAlbum = max(1, cap / max(1, albumIndices.count))
                var albums: [(id: String, rows: [Song])] = []
                var count = 0
                for index in albumIndices where count < cap {
                    let albumID = albumIDs[index]
                    let slice = try catalog.albumSongRowList(albumID: albumID).rowids.prefix(min(perAlbum, cap - count))
                    let rows = try catalog.songs(rowids: slice)
                    albums.append((albumID, rows))
                    count += rows.count
                }
                return ([], albums)
            }
            if !read.direct.isEmpty {
                return currentSongs(fromRows: read.direct, pending: pending) { self.song($0, includesArtistID: artistID) }.songs
            }
            let songs = read.albums.flatMap { albumSongs(fromRows: $0.rows, albumID: $0.id, pending: pending) }
            return Array(songs.prefix(cap))
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 收藏多图拼图抽样歌单的可见歌曲:成员超过 `limit` 首时按跨度抽样并在主线程外按 id 读取。nil:目录此刻答不了。
    func collageCandidateSongsOffTheMain(forPlaylist playlistID: String, limit: Int = 128) async -> [Song]? {
        guard limit > 0 else { return [] }
        guard let members = await playlistMemberIDsOffTheMain(playlistID) else { return nil }
        guard !members.isEmpty else { return [] }
        let cap = min(limit, LibraryScale.maxMaterializedRows)
        let sampled = QuickAccessArtworkPolicy.sampledIndices(count: members.count, limit: cap).map { members[$0] }
        return await visibleSongsOffTheMain(ids: sampled, limit: cap)
    }

    /// `visibleAlbum(id:)`,但缓存里没有时在主线程外读(视图 body 里不同步按 id 读,理由同 `albumSongsOffTheMain`)。
    /// nil:没有这张专辑,或目录此刻答不了。
    func visibleAlbumOffTheMain(_ id: String) async -> Album? {
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        let revision = catalogCollectionAlbumRevision(host)
        if let cached = catalogCollectionLookups.album(id, revision: revision) { return cached }
        do {
            let album = try await Self.readOffTheMain { try catalog.visibleAlbum(id: id) }
            if catalogCollectionAlbumRevision(host) == revision { catalogCollectionLookups.remember(album: album, id: id) }
            return album
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    func visibleArtistOffTheMain(_ id: String) async -> Artist? {
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        let revision = catalogCollectionArtistRevision(host)
        if let cached = catalogCollectionLookups.artist(id, revision: revision) { return cached }
        do {
            let artist = try await Self.readOffTheMain { try catalog.visibleArtist(id: id) }
            guard !Task.isCancelled, catalogCollectionArtistRevision(host) == revision else { return nil }
            catalogCollectionLookups.remember(artist: artist, id: id)
            return artist
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 一批专辑与艺人(同 `visibleAlbum(id:)`、`visibleArtist(id:) ?? visibleAlbumArtist(id:)`),一次在主线程外读完,
    /// 键是 id,没有的不给;各至多 `LibraryScale.maxMaterializedRows` 个 id(最近播放的「全部」页只有几百个)。
    /// nil:目录此刻答不了。
    func visibleCollectionsOffTheMain(
        albumIDs: [String], artistIDs: [String]
    ) async -> (albums: [String: Album], artists: [String: Artist])? {
        guard !albumIDs.isEmpty || !artistIDs.isEmpty else { return ([:], [:]) }
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        let albumIDs = Array(albumIDs.prefix(LibraryScale.maxMaterializedRows))
        let artistIDs = Array(artistIDs.prefix(LibraryScale.maxMaterializedRows))
        do {
            return try await Self.readOffTheMain {
                let albums = try catalog.albums(visibleIDs: albumIDs)
                var artists: [String: Artist] = [:]
                for id in artistIDs where artists[id] == nil {
                    if let artist = try catalog.visibleArtist(id: id) ?? catalog.visibleAlbumArtist(id: id) {
                        artists[id] = artist
                    }
                }
                return (albums: Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), artists: artists)
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 几张专辑各自的歌(同 `albumSongsOffTheMain`,一次在主线程外读完);键是专辑 id。nil 的意思同上。
    func albumSongsOffTheMain(_ albumIDs: [String]) async -> [String: [Song]]? {
        guard catalogHost != nil else { return [:] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog, limit = LibraryScale.maxMaterializedRows
        do {
            let rows = try await Self.readOffTheMain {
                try albumIDs.map { try catalog.songs(rowids: catalog.albumSongRowList(albumID: $0).rowids.prefix(limit)) }
            }
            return Dictionary(zip(albumIDs, rows).map { ($0, albumSongs(fromRows: $1, albumID: $0, pending: pending)) },
                              uniquingKeysWith: { first, _ in first })
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 读到为止:目录暂时答不了时隔一段再读(间隔同 `retryWhenTheCatalogMayAnswer`);视图的 `.task(id:)` 换了键就
    /// 取消这一轮,取消时 nil。
    func untilTheCatalogAnswers<Value>(_ read: () async -> Value?) async -> Value? {
        await CatalogRetry.untilAnswered(read)
    }

    private func albumSongs(fromRows rows: [Song], albumID: String, pending: [String: LibrarySongOverlay.Lookup]) -> [Song] {
        let current = currentSongs(fromRows: rows, pending: pending) { $0.albumID == albumID }
        // 目录按它提交的那一份排的序;有行换成了更新的内容就按同一规则再排一次(同 `albumSongsOutsideTheModel`)。
        return current.replacedAny ? AlbumTrackOrder.sorted(current.songs) : current.songs
    }

    /// 在全局队列上做一段同步的目录读(同 `LibraryCatalogReader.read`:不占着协作线程池等连接)。
    private nonisolated static func readOffTheMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try body() }) }
        }
    }

    /// 一位艺人的可见歌曲(库内顺序;仅专辑艺人取名下各专辑歌曲,有上限)。
    func artistSongs(_ artistID: String) -> [Song] {
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel,
              let resolved = songsOutsideTheModel(forArtist: artistID, lookup: lookup) else { return [] }
        return resolved
    }

    func boundedSongs(forArtist artistID: String) -> [Song] {
        artistSongs(artistID)
    }

    /// 一个流派的可见音乐(库内顺序,有上限)。
    func genreSongs(_ genreID: String) -> [Song] {
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel,
              let resolved = songsOutsideTheModel(forGenre: genreID, lookup: lookup) else { return [] }
        return resolved
    }

    func boundedSongs(forGenre genreID: String) -> [Song] {
        genreSongs(genreID)
    }

    /// 一张歌单的可见成员歌曲(按歌单成员顺序)。
    func playlistSongs(_ playlistID: String, limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        guard limit > 0 else { return [] }
        let ids = playlistMemberIDs(playlistID)
        guard !ids.isEmpty,
              let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return [] }
        if ids.count <= limit {
            return visibleSongsOutsideTheModel(ids: ids, lookup: lookup) ?? []
        }

        var resolved: [Song] = []
        var start = 0
        while start < ids.count, resolved.count < limit {
            let remaining = limit - resolved.count
            let batchSize = max(128, min(remaining, LibraryScale.maxMaterializedRows))
            let end = start + min(batchSize, ids.count - start)
            guard let visible = visibleSongsOutsideTheModel(ids: Array(ids[start..<end]), lookup: lookup) else {
                return []
            }
            resolved.append(contentsOf: visible.prefix(remaining))
            start = end
        }
        return resolved
    }

    /// 歌单页「排序」里记着的那一项落成的先后(`PlaylistDisplayOrder`;「我喜欢」没选过时最近加的在前)。
    func playlistDisplayOrder(_ playlistID: String, defaults: UserDefaults = .standard) -> PlaylistDisplayOrder {
        let saved = PlaylistSongSortOrderPreference.load(
            forPlaylistID: playlistID, isLikedSongs: playlistID == Self.likedSongsPlaylistID, from: defaults
        )
        return PlaylistDisplayOrder(saved, isFolderBound: playlist(id: playlistID)?.folderBinding != nil)
    }

    /// 一张歌单的可见歌曲,按 `order` 排(同歌单页上看到的先后,置顶在前),至多 `limit` 首;行在主线程外按 id 分批读,
    /// 读够就停,不把整张歌单取成数组。只看成员先后的排法先按 id 排好整张再读:最新加的在前时读的是最后加进来的那些,
    /// 不是前 `limit` 首倒过来。按歌曲的值排时同歌单页,排的是按歌单顺序读出的前 `limit` 首,排序也在主线程外。
    /// nil:目录此刻答不了(不是「歌单里没有歌」)。
    func playlistSongsOffTheMain(
        _ playlistID: String, order: PlaylistDisplayOrder, limit: Int = LibraryScale.maxMaterializedRows
    ) async -> [Song]? {
        guard limit > 0 else { return [] }
        guard let members = await playlistMemberIDsOffTheMain(playlistID) else { return nil }
        guard !members.isEmpty else { return [] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let pinned = pinnedSongIDs(forPlaylist: playlistID)
        let visibility = songVisibility
        do {
            let rows = try await Self.readOffTheMain {
                try Self.firstVisibleRows(order.memberIDs(members, pinned: pinned) ?? members,
                                          limit: limit, visibility: visibility, lookup: lookup)
            }
            let songs = stillVisible(admittingStoredSongs(rows), asked: visibility)
            guard let sortOrder = order.songSortOrder else { return songs }
            let values = sortOrder.criterion == .playCount
                ? SongListSortValues(playCountsBySongID: try await PlayHistoryStore.shared.lifetimeStats(for: songs.map(\.id)).mapValues(\.playCount))
                : .empty
            return try await Self.readOffTheMain { order.arranged(songs, pinned: pinned, sortValues: values) }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// `ids` 里前 `limit` 首可见的歌,先后不变、不在的跳过;行在主线程外按 id 分批读,读够就停(车机的智能歌单页:
    /// 命中的 id 可以是整个曲库,歌只取列得出来的这一截)。nil:目录此刻答不了(不是「一首都没有」)。
    func visibleSongsOffTheMain(ids: [String], limit: Int = LibraryScale.maxMaterializedRows) async -> [Song]? {
        guard limit > 0, !ids.isEmpty else { return [] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let visibility = songVisibility
        do {
            let rows = try await Self.readOffTheMain {
                try Self.firstVisibleRows(ids, limit: min(limit, LibraryScale.maxMaterializedRows), visibility: visibility, lookup: lookup)
            }
            return stillVisible(admittingStoredSongs(rows), asked: visibility)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// `ids` 里全部可见的歌,先后不变、不在的跳过(智能歌单页、整张加进别的歌单):分段在主线程外读,一段至多
    /// `LibraryScale.maxMaterializedRows` 首。以前在主线程上逐首按 id 读,命中几万首时页面几秒点不动。
    /// nil:目录此刻答不了,或者任务取消了。
    func everyVisibleSongOffTheMain(ids: [String]) async -> [Song]? {
        var songs: [Song] = []
        songs.reserveCapacity(ids.count)
        for start in stride(from: 0, to: ids.count, by: LibraryScale.maxMaterializedRows) {
            let page = Array(ids[start..<min(ids.count, start + LibraryScale.maxMaterializedRows)])
            guard !Task.isCancelled, let read = await visibleSongsOffTheMain(ids: page) else { return nil }
            songs.append(contentsOf: read)
        }
        return songs
    }

    /// 按 `ids` 的先后读出看得见的行,读够 `limit` 行就停;一批至多 `limit` 个 id(不少于 128 个)。
    private nonisolated static func firstVisibleRows(
        _ ids: [String], limit: Int, visibility: LibrarySongVisibility, lookup: LibraryCatalogSongLookup
    ) throws -> [Song?] {
        var rows: [Song?] = []
        var start = 0
        while start < ids.count, rows.count < limit {
            let end = start + min(max(128, limit - rows.count), ids.count - start)
            for case let song? in try lookup.songs(ids: Array(ids[start..<end])) where visibility.shows(song) {
                rows.append(song)
                if rows.count == limit { break }
            }
            start = end
        }
        return rows
    }

    /// 一张歌单的全部已存成员歌曲(含停用源,按歌单成员顺序)。
    func playlistStoredSongs(_ playlistID: String) -> [Song] {
        let ids = playlistMemberIDs(playlistID)
        guard !ids.isEmpty else { return [] }
        return ids.compactMap { storedSong(id: $0) }
    }

    func storedSongs(forPlaylist playlistID: String) -> [Song] {
        playlistStoredSongs(playlistID)
    }

    /// 同上,按批读(一句几百个 id,不逐首点查),批与批之间让出主线程:「保持离线」每轮核对都要把几万首的歌单整份读一遍。
    /// 标成「不放进资料库」的不给:不再替它们下载,已经下好的转回普通缓存,放回资料库再接着保持。
    /// nil:有一批读不出来(或目录此刻答不了)—— 调用方不能拿缺了一截的成员去替换下载清单。
    func storedSongs(forPlaylist playlistID: String, batchSize: Int) async -> [Song]? {
        let ids = playlistMemberIDs(playlistID)
        guard !ids.isEmpty else { return [] }
        guard let lookup = lookupOutsideTheModel else { return nil }
        var songs: [Song] = []
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start..<min(ids.count, start + batchSize)])
            guard let rows = rowsForWritingWithoutTheModel(batch, lookup: lookup) else { return nil }
            let exclusions = shownExclusions
            songs.append(contentsOf: batch.compactMap { rows[$0] }.filter { exclusions?.excludes($0) != true })
            start += batch.count
            await Task.yield()
        }
        return songs
    }

    /// 指定范围的曲目切片(库内顺序,受 `limit` 与 `LibraryScale.maxMaterializedRows` 双重约束)。
    func catalogScopedSongs(_ scope: LibrarySongScope, limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        observeCatalogSongs()
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0, let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return [] }
        do {
            let pendingSnapshot = lookup.pendingWrites.pendingLookups()
            let list = try lookup.catalog.rowList(scope)
            let slice = ContiguousArray(list.rowids.prefix(capped))
            if !scope.includesDisabledSources {
                return try currentSongs(
                    atRowids: slice,
                    lookup: lookup,
                    pendingSnapshot: pendingSnapshot
                ) { _ in true }.songs
            }
            return storedSongs(fromRows: try lookup.catalog.songs(rowids: slice), pending: pendingSnapshot)
        } catch {
            noteCatalogByIDReadFailure(error)
            return []
        }
    }

    /// `catalogScopedSongs`,行在主线程外读(视图 body 里不能同步读,理由同 `albumSongsOffTheMain`)。nil 与空的意思也同它。
    func catalogScopedSongsOffTheMain(_ scope: LibrarySongScope, limit: Int = LibraryScale.maxMaterializedRows) async -> [Song]? {
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0, catalogHost != nil else { return [] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog
        do {
            let rows = try await Self.readOffTheMain { try catalog.songs(rowids: catalog.rowList(scope).rowids.prefix(capped)) }
            return scope.includesDisabledSources
                ? storedSongs(fromRows: rows, pending: pending)
                : currentSongs(fromRows: rows, pending: pending) { _ in true }.songs
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 目录读出的行套上待写登记与本机移除(停用源里的也留着)。
    private func storedSongs(fromRows rows: [Song], pending: [String: LibrarySongOverlay.Lookup]) -> [Song] {
        rows.compactMap { row in
            switch pending[row.id] ?? .unknown {
            case .deleted: return nil
            case .present(let newer): return admittedOutsideTheModel(newer)
            case .unknown, .renamed: return admittedOutsideTheModel(row)
            }
        }
    }

    /// 指定来源的可见歌曲(库内顺序,有上限)。
    func sourceVisibleSongs(_ sourceID: String, limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        guard !disabledSourceIDs.contains(sourceID) else { return [] }
        return catalogScopedSongs(.source(sourceID, includesDisabled: false), limit: limit)
    }

    /// 这个源里这些 id 的可见歌曲(按给的顺序;停用源、本机移除的不给,同上)。按 id 读,不受源内列表 5,000 行的上限,
    /// 条数由调用方给的 id 决定。nil:目录此刻答不了 —— 不是「这个源里没有这些歌」。
    func sourceVisibleSongs(_ sourceID: String, ids: [String]) -> [Song]? {
        guard !disabledSourceIDs.contains(sourceID) else { return [] }
        guard let lookup = lookupOutsideTheModel,
              let visible = visibleSongsOutsideTheModel(ids: ids, lookup: lookup) else { return nil }
        return visible.filter { $0.sourceID == sourceID }
    }

    /// `sourceVisibleSongs(_:ids:)`,行在主线程外按 id 读(待写登记、行缓存、目录,走按 id 读的专用连接),本机移除、
    /// 排队的字段改动与停用源回到主线程上套;顺序、nil 与空的意思都同它。给后台同步用(服务端收听进度):一本多文件的
    /// 有声书能带出几百个 id,同步一次每批至多 5,000 个(电视连短 id 一起问是两倍),不在主线程上读。
    func sourceVisibleSongsOffTheMain(_ sourceID: String, ids: [String]) async -> [Song]? {
        guard !disabledSourceIDs.contains(sourceID) else { return [] }
        guard let lookup = lookupOutsideTheModel else { return nil }
        do {
            let stored = try await Self.readOffTheMain { try lookup.songs(ids: ids) }
            let visibility = songVisibility
            return admittingStoredSongs(stored).compactMap { song in
                song.flatMap { $0.sourceID == sourceID && visibility.shows($0) ? $0 : nil }
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 指定来源的可播放可见歌曲(库内顺序,有上限)。
    func sourcePlayableSongs(_ sourceID: String, limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        guard !disabledSourceIDs.contains(sourceID) else { return [] }
        return catalogScopedSongs(
            LibrarySongScope(sourceID: sourceID, includesDisabledSources: false, playableOnly: true),
            limit: limit
        )
    }

    func playableSongs(forSourceID sourceID: String) -> [Song] {
        sourcePlayableSongs(sourceID)
    }

    func catalogSpokenWordSongs(limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        catalogScopedSongs(LibrarySongScope(kinds: [.spokenWord]), limit: limit)
    }

    func catalogAmbientSongs(limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        catalogScopedSongs(LibrarySongScope(kinds: [.ambient]), limit: limit)
    }

    func catalogLocalPodcastSongs(limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        catalogScopedSongs(LibrarySongScope(kinds: [.podcast]), limit: limit)
    }

    /// 资料库入口「播客」那一行的本机单集小封面:库内顺序里每档节目的第一集,至多 3 集(可见的)。读目录在全局队列上做,
    /// 结果留在 `LibraryHubPodcastPreview` 里,视图求值时不读目录。nil:此刻答不了(目录还没跟上、读不出),调用方留着上一份。
    func localPodcastPreviewSongsOffTheMain() async -> [Song]? {
        guard let catalog = catalogHost?.mirror.caughtUpCatalog,
              let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        do {
            let stored = try await Self.readOffTheMain { () -> [Song?] in
                let ids = try catalog.firstSongIDs(LibrarySongScope(kinds: [.podcast]), limit: LibraryScale.maxMaterializedRows)
                guard !ids.isEmpty else { return [] }
                let placements = try catalog.visiblePodcastShowPlacements(songIDs: ids)
                let previewIDs = LocalPodcastPreviewPolicy.previewIDs(ids, showID: { placements[$0]?.showID })
                return previewIDs.isEmpty ? [] : try lookup.songs(ids: previewIDs)
            }
            return admittingStoredSongs(stored).compactMap { song in song.flatMap { isVisibleOutsideTheModel($0) ? $0 : nil } }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 资料库里的播客节目,按最新一集从新到旧,至多 `limit` 档,各带最新的一集(首页播客那一块用)。读目录在全局队列上做,
    /// 结果留在 `HomeLibraryPodcastShows` 里。nil:此刻答不了(目录还没跟上、读不出),调用方留着上一份。
    func recentPodcastShowsOffTheMain(limit: Int) async -> [(show: LibraryCatalogPodcastShow, newestEpisode: Song)]? {
        guard let catalog = catalogHost?.mirror.caughtUpCatalog,
              let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        // 本机移除的单集目录里还有:多要几集,最新那集不在这台设备上时往下找。
        let candidates = deviceLocalExcludedSongIdentities.isEmpty ? 1 : 4
        do {
            let (shows, stored) = try await Self.readOffTheMain { () -> ([LibraryCatalogPodcastShow], [Song?]) in
                let shows = try catalog.recentPodcastShows(limit: limit, episodesPerShow: candidates)
                guard !shows.isEmpty else { return ([], []) }
                let songs = try lookup.songs(ids: shows.flatMap(\.newestEpisodeIDs))
                return (shows, songs)
            }
            var episodes: [String: Song] = [:]
            for case let song? in admittingStoredSongs(stored) where isVisibleOutsideTheModel(song) { episodes[song.id] = song }
            return shows.compactMap { show -> (show: LibraryCatalogPodcastShow, newestEpisode: Song)? in
                guard let newest = show.newestEpisodeIDs.lazy.compactMap({ episodes[$0] }).first else { return nil }
                return (show: show, newestEpisode: newest)
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    var localPodcastBookIDs: [String: String] {
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return [:] }
        _ = host.revisions.books
        _ = host.revisions.isReadable
        guard let ids = try? catalog.firstSongIDs(LibrarySongScope(kinds: [.podcast]), limit: LibraryScale.maxMaterializedRows),
              let placements = try? catalog.visiblePodcastShowPlacements(songIDs: ids) else { return [:] }
        return placements.mapValues(\.showID)
    }

    var spokenWordBookIDs: [String: String] {
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return [:] }
        _ = host.revisions.books
        _ = host.revisions.isReadable
        // 归书按 id 一批批问按 id 读的连接(五千首十来句),不在主线程上逐首排在连接池后面。
        guard let ids = try? catalog.firstSongIDs(LibrarySongScope(kinds: [.spokenWord]), limit: LibraryScale.maxMaterializedRows),
              let placements = try? catalog.bookPlacementsAtPoint(songIDs: ids) else {
            return [:]
        }
        return placements.compactMapValues { $0.kind == .spokenWord ? $0.bookID : nil }
    }

    func catalogMusicVideoSongs(limit: Int = LibraryScale.maxMaterializedRows) -> [Song] {
        observeCatalogSongs()
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0, let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return [] }
        do {
            let pendingSnapshot = lookup.pendingWrites.pendingLookups()
            let rowids = ContiguousArray(try lookup.catalog.musicVideoRowList().rowids.prefix(capped))
            return try currentSongs(
                atRowids: rowids,
                lookup: lookup,
                pendingSnapshot: pendingSnapshot
            ) { $0.hasMusicVideo }.songs
        } catch {
            noteCatalogByIDReadFailure(error)
            return []
        }
    }

    /// 有界可见专辑切片(默认上限 5,000)。
    func catalogAlbums(limit: Int = LibraryScale.maxMaterializedRows) -> [Album] {
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0, let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return [] }
        _ = host.revisions.albums
        _ = host.revisions.isReadable
        do {
            return try catalog.firstAlbumsByTitle(limit: capped)
        } catch {
            noteCatalogByIDReadFailure(error)
            return []
        }
    }

    /// 有界可见艺人切片(默认上限 5,000)。
    func catalogArtists(limit: Int = LibraryScale.maxMaterializedRows) -> [Artist] {
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0, let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return [] }
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            return try catalog.firstArtistsByName(limit: capped)
        } catch {
            noteCatalogByIDReadFailure(error)
            return []
        }
    }

    /// 有界可见专辑艺人切片(默认上限 5,000)。
    func catalogAlbumArtists(limit: Int = LibraryScale.maxMaterializedRows, keeping: Set<String>? = nil) -> [Artist] {
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0, let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return [] }
        _ = host.revisions.albums
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            let browse = try catalog.albumArtistBrowse(order: .library, keeping: keeping)
            let slice = browse.keys.prefix(capped)
            let byKey = try catalog.albumArtists(keys: slice, in: browse)
            return slice.compactMap { byKey[$0] }
        } catch {
            noteCatalogByIDReadFailure(error)
            return []
        }
    }

    func browsableArtists(_ mode: ArtistBrowseMode) -> [Artist] {
        switch mode {
        case .allArtists:
            return catalogArtists()
        case .albumArtists:
            guard UserDefaults.standard.bool(forKey: AlbumArtistReleaseFilter.storageKey),
                  let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else {
                return catalogAlbumArtists()
            }
            #if !os(tvOS)
            if host.releaseCategoriesComplete,
               let ids = try? FullReleaseAlbumArtistMemo.shared.artistIDs(
                   catalog: catalog, choices: FullReleaseAlbumArtistMemo.Choices(.shared)
               ) {
                return catalogAlbumArtists(keeping: ids)
            }
            #endif
            return catalogAlbumArtists()
        }
    }

    var favoriteArtistCandidates: [Artist] {
        let artists = catalogArtists()
        let seen = Set(artists.map(\.id))
        let albumOnly = catalogAlbumArtists().filter { !seen.contains($0.id) }
        return albumOnly.isEmpty ? artists : artists + albumOnly
    }

    /// 可见流派列表(流派本身是几十到几百个聚合项,天然有界)。
    func catalogGenres() -> [LibraryGenre] {
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return [] }
        _ = host.revisions.genres
        _ = host.revisions.isReadable
        return (try? Self.catalogGenreList(in: catalog, strict: false)) ?? []
    }

    func catalogMusicSongCount() -> Int {
        if let count = LibraryCountsModel.musicSongCount(in: self) { return count }
        guard let catalog = catalogHost?.mirror.caughtUpCatalog else { return 0 }
        observeCatalogSongs()
        return (try? catalog.songCount(.visibleMusic)) ?? 0
    }

    /// 只用来按曲库量级分档(整库推算的节流间隔):计数模型算好了答它;刚启动还没算好时用每源歌数账本估(启用的源
    /// 各类内容之和,比音乐略多,分档够用),不在主线程上把整库数一遍(真机 40 万首每次约 1 s,d14)。账本也没有才照旧数。
    func musicSongCountForThrottling() -> Int {
        if let count = LibraryCountsModel.musicSongCount(in: self) { return count }
        if let ledger = ledgerSongCountsBySourceID(allowingStale: true) {
            return ledger.reduce(0) { disabledSourceIDs.contains($1.key) ? $0 : $0 + $1.value }
        }
        return catalogMusicSongCount()
    }

    func catalogVisibleSongCount() -> Int {
        observeCatalogSongs()
        let bySource = songCountsBySourceID()
        if !bySource.isEmpty || hasAuthoritativeCatalog {
            let excluded = excludedSongCountsBySourceID()
            return bySource.reduce(into: 0) { sum, entry in
                if !disabledSourceIDs.contains(entry.key) { sum += max(0, entry.value - excluded[entry.key, default: 0]) }
            }
        }
        guard let catalog = catalogHost?.mirror.caughtUpCatalog else { return 0 }
        return (try? catalog.songCount(.visible)) ?? 0
    }

    func catalogTotalSongCount() -> Int {
        guard let catalog = catalogHost?.mirror.caughtUpCatalog else { return 0 }
        observeCatalogSongs()
        return (try? catalog.songCount(.everything)) ?? 0
    }

    func catalogAlbumCount() -> Int {
        if let count = LibraryCountsModel.visibleAlbumCount(in: self) { return count }
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return 0 }
        _ = host.revisions.albums
        return (try? catalog.albumKeys(visibleOnly: true).keys.count) ?? 0
    }

    func catalogArtistCount() -> Int {
        if let count = LibraryCountsModel.visibleArtistCount(in: self) { return count }
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return 0 }
        _ = host.revisions.artists
        return (try? catalog.artistKeys(visibleOnly: true).keys.count) ?? 0
    }

    func catalogHasSongs(inSourceID sourceID: String) -> Bool {
        if let count = songCountsBySourceID()[sourceID] { return count > 0 }
        guard let catalog = catalogHost?.mirror.caughtUpCatalog else { return false }
        observeCatalogSongs()
        return (try? catalog.containsSongs(.source(sourceID, includesDisabled: true))) ?? false
    }
}

extension MusicLibrary {
    /// 整张专辑的跳转目标一起在后台解析。目录暂不可读时留给调用方重试。
    func linkedArtistsOffTheMain(for album: Album) async -> [Artist]? {
        guard catalogHost != nil else { return [] }
        guard let reader = readableCatalogReader else { return nil }
        let configuration = artistNameConfiguration
        do {
            return try await reader.read { catalog in
                var failure: Error?
                func lookup(_ body: () throws -> Artist?) -> Artist? {
                    do { return try body() } catch { failure = error; return nil }
                }
                let result = Self.resolveAlbumLinks(
                    album, configuration: configuration,
                    trackArtist: { id in lookup { try catalog.visibleArtist(id: id) } },
                    albumArtist: { id in lookup { try catalog.visibleAlbumArtist(id: id) } },
                    artistNamed: { name in lookup {
                        try catalog.visibleArtistCandidates(named: name).first {
                            $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
                        }
                    } }
                )
                if let failure { throw failure }
                return result
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    #if DEBUG
    func linkedArtists(for album: Album) -> [Artist] {
        Self.resolveAlbumLinks(
            album, configuration: artistNameConfiguration, trackArtist: visibleArtist(id:),
            albumArtist: visibleAlbumArtist(id:), artistNamed: visibleArtist(named:)
        )
    }

    func linkedArtist(for album: Album) -> Artist? { linkedArtists(for: album).first }
    #endif

    /// 专辑署名对应的全部可跳转艺人，顺序与专辑署名一致。
    /// 结构化多专辑艺人（OpenSubsonic `artists` / `albumArtists`）与用户分隔符优先；
    /// 尚未重扫的旧库或展示拼接串（如 `A • B`、`A & B`、`A · B`）仅在拆出的名字命中库内真实艺人时逐个链接，
    /// 合辑的「群星 / Various Artists」等单艺人兜底回退到专辑艺人索引。
    private nonisolated static func resolveAlbumLinks(
        _ album: Album, configuration artistNameConfiguration: ArtistNameConfiguration,
        trackArtist: (String) -> Artist?, albumArtist: (String) -> Artist?, artistNamed: (String) -> Artist?
    ) -> [Artist] {
        func lookupByID(_ id: String) -> Artist? {
            trackArtist(id) ?? albumArtist(id)
        }
        func lookupByName(_ name: String) -> Artist? {
            let id = Self.hashID(ArtistIdentityPolicy.groupingKey(name))
            return lookupByID(id) ?? artistNamed(name)
        }

        let credits = AlbumArtistCreditPolicy.resolvedCredits(
            for: album,
            configuration: artistNameConfiguration,
            isKnownTrackArtist: { trackArtist($0) != nil },
            knownTrackArtistName: { trackArtist($0)?.name },
            artistID: { Self.hashID(ArtistIdentityPolicy.groupingKey($0)) }
        )

        var resolved: [Artist] = []
        var seen = Set<String>()
        func append(_ artist: Artist) {
            if seen.insert(artist.id).inserted {
                resolved.append(artist)
            }
        }

        if credits.count > 1 {
            for credit in credits {
                if let artist = lookupByID(credit.id) ?? credit.name.flatMap(lookupByName) {
                    append(artist)
                }
            }
            if !resolved.isEmpty { return resolved }
        }

        if let id = album.artistID, let artist = trackArtist(id) {
            return [artist]
        }

        if let raw = album.artistName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let parsedNames = ArtistNameParser.names(
                rawName: raw,
                sourceNames: album.sourceArtistNames,
                configuration: artistNameConfiguration
            )
            if parsedNames.count > 1 {
                for name in parsedNames {
                    if let artist = lookupByName(name) { append(artist) }
                }
                if !resolved.isEmpty { return resolved }
            }

            let fallbackPieces = ArtistLinkResolutionPolicy.fallbackPieces(of: raw)
            if fallbackPieces.count > 1 {
                for piece in fallbackPieces {
                    let id = Self.hashID(ArtistIdentityPolicy.groupingKey(piece))
                    if let artist = trackArtist(id) ?? artistNamed(piece) {
                        append(artist)
                    }
                }
                if resolved.count > 1 { return resolved }
                resolved.removeAll(keepingCapacity: true)
                seen.removeAll(keepingCapacity: true)
            }

            if let artist = lookupByName(raw) {
                return [artist]
            }
        }

        if let id = album.artistID, let artist = albumArtist(id) {
            return [artist]
        }
        return []
    }
}

/// 页面读曲库目录的共同规矩:没读出来(目录暂时答不了、读失败)不是答案,也不是值得记住的失败,隔一段再读,
/// 直到读到,或者页面走了、换了要读的东西(任务取消,给 nil)。取消的读不当成读过,下次出现要重新读。
/// 没读出来的那一次越费,隔得越久(参数:已经失败过几次、上一次花了多少),整库的读反复失败时手机不会一直发烫。
@MainActor
enum CatalogRetry {
    static func untilAnswered<Value>(
        delay: (Int, Duration) -> Duration = { LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: $0, lastCost: $1) },
        _ read: () async -> Value?
    ) async -> Value? {
        var waits = 0
        while !Task.isCancelled {
            let started = cpuTime()
            if let value = await read() { return Task.isCancelled ? nil : value }
            waits += 1
            try? await Task.sleep(for: delay(waits, cpuTime() - started))
        }
        return nil
    }

    /// 进程到此刻用掉的处理器时间,前后一减就是一次读花了多少。不用墙上时间:进程挂起、排队等连接也算进去的话,
    /// 从后台回来的第一次重读要白等几分钟。
    static func cpuTime() -> Duration {
        .nanoseconds(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID))
    }
}

/// 已经排好一份、只是曲库内容又变了时隔多久再排:至少攒 300 毫秒;一次要排好几秒的(整个源几十万首)按上一次的开销
/// 拉长(`LibraryDerivedRefreshPolicy.catalogStatisticsInterval`),扫描每一两秒落一批时不会一直在排。
struct CatalogResortPace {
    static let minimum: Duration = .milliseconds(300)

    let cost: Duration
    var finishedAt = ContinuousClock.now

    func wait(now: ContinuousClock.Instant = .now) -> Duration {
        let interval = LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: Self.minimum, lastCost: cost)
        return max(Self.minimum, finishedAt.advanced(by: interval) - now)
    }
}

/// 自己跟着曲库目录刷新的模型(计数、流派、Mac 首页):一次没读出来就隔一会儿再刷新,不等下一次目录变化 ——
/// 曲库不再变的话那一下永远不来,页面一直停在占位上。目录变了或读到了就取消等着的这一次。
@MainActor
final class CatalogRetryTimer {
    private let delay: (Int, Duration) -> Duration
    private var task: Task<Void, Never>?
    private var failures = 0

    init(
        delay: @escaping (Int, Duration) -> Duration = { LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: $0, lastCost: $1) }
    ) {
        self.delay = delay
    }

    /// `cost`:没读出来的那一次花了多少处理器时间(`CatalogRetry.cpuTime`)。
    func failed(cost: Duration, then refresh: @escaping @MainActor () -> Void) {
        failures += 1
        task?.cancel()
        let wait = delay(failures, cost)
        task = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            refresh()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func succeeded() {
        cancel()
        failures = 0
    }
}
