import Foundation
import PrimuseKit

/// 对「一整个集合」做事的入口:一张歌单、一位艺人、一张专辑、一个源、一个范围的全部歌曲。
///
/// `LibraryScale.maxMaterializedRows`(5,000)限制的是一批同时在内存里的行数,不是功能能做的范围:这里一批一批读、
/// 一批一批交给调用方,每一批用完即放,从不把整个集合装进一个数组。读不出来(目录此刻答不了、读的途中出错)时返回
/// `false`,调用方据此区别「读失败」与「集合是空的」—— 删除、剪枝、标记不存在这类动作不能把前者当后者。
extension MusicLibrary {
    /// 整个集合的读取失败时调用(读不出来不是「集合是空的」):记日志并提示用户,而不是动作悄悄只做了一部分或什么也没做。
    @MainActor
    static func reportWholeCollectionReadFailure(_ what: String) {
        plog("⚠️ Whole-collection read failed: \(what)")
        #if !os(tvOS)
        // 用户点的动作没做成:说一声,不让它看起来像「这里什么都没有」。
        LibraryReadFailureNotice.show()
        #endif
    }

    /// 一批的大小:不超过物化上限,至少 1(测试可以给小一点的)。
    static func wholeCollectionBatchSize(_ requested: Int) -> Int {
        max(1, min(requested, LibraryScale.maxMaterializedRows))
    }

    /// 一个范围里全部可见歌曲,库内顺序,逐批交给 `body`(返回 `false` 提前停)。返回:读完或调用方主动停为 `true`;
    /// 目录答不了为 `false`(此前交出的批次仍然有效)。
    @discardableResult
    func forEachCatalogScopedSongBatch(
        _ scope: LibrarySongScope,
        batchSize: Int = LibraryScale.maxMaterializedRows,
        _ body: ([Song]) -> Bool
    ) -> Bool {
        observeCatalogSongs()
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return false }
        do {
            let pendingSnapshot = lookup.pendingWrites.pendingLookups()
            let rowids = try lookup.catalog.rowList(scope).rowids
            try forEachSongBatch(
                atRowids: rowids, batchSize: batchSize, lookup: lookup, pendingSnapshot: pendingSnapshot,
                includesDisabledSources: scope.includesDisabledSources, stillBelongs: { _ in true }, body
            )
            return true
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }
    }

    /// 一个源里全部可见歌曲(不含停用的源),逐批。
    @discardableResult
    func forEachSourceVisibleSongBatch(
        _ sourceID: String, batchSize: Int = LibraryScale.maxMaterializedRows, _ body: ([Song]) -> Bool
    ) -> Bool {
        guard !disabledSourceIDs.contains(sourceID) else { return true }
        return forEachCatalogScopedSongBatch(.source(sourceID, includesDisabled: false), batchSize: batchSize, body)
    }

    /// 一位艺人的全部可见歌曲,库内顺序,逐批;只当过专辑艺人的人取名下各张专辑的歌(同 `artistSongs`,但不截断)。
    @discardableResult
    func forEachArtistSongBatch(
        _ artistID: String, batchSize: Int = LibraryScale.maxMaterializedRows, _ body: ([Song]) -> Bool
    ) -> Bool {
        observeCatalogSongs()
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return false }
        do {
            let pendingSnapshot = lookup.pendingWrites.pendingLookups()
            let rowids = try lookup.catalog.artistSongRowList(artistID: artistID).rowids
            if !rowids.isEmpty {
                try forEachSongBatch(
                    atRowids: rowids, batchSize: batchSize, lookup: lookup, pendingSnapshot: pendingSnapshot,
                    includesDisabledSources: false, stillBelongs: { self.song($0, includesArtistID: artistID) }, body
                )
                return true
            }
            for albumID in try lookup.catalog.albumOnlyArtistAlbumIDs(id: artistID) {
                let albumRows = try lookup.catalog.albumSongRowList(albumID: albumID).rowids
                let finished = try forEachSongBatch(
                    atRowids: albumRows, batchSize: batchSize, lookup: lookup, pendingSnapshot: pendingSnapshot,
                    includesDisabledSources: false, stillBelongs: { $0.albumID == albumID }, body
                )
                if !finished { return true }
            }
            return true
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }
    }

    /// 一张专辑的全部可见歌曲(碟号、曲号、标题顺序),逐批。
    @discardableResult
    func forEachAlbumSongBatch(
        _ albumID: String, batchSize: Int = LibraryScale.maxMaterializedRows, _ body: ([Song]) -> Bool
    ) -> Bool {
        observeCatalogSongs()
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return false }
        do {
            let pendingSnapshot = lookup.pendingWrites.pendingLookups()
            let rowids = try lookup.catalog.albumSongRowList(albumID: albumID).rowids
            try forEachSongBatch(
                atRowids: rowids, batchSize: batchSize, lookup: lookup, pendingSnapshot: pendingSnapshot,
                includesDisabledSources: false, stillBelongs: { $0.albumID == albumID }, body
            )
            return true
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }
    }

    /// 一张歌单的全部可见成员(歌单成员顺序),逐批;成员 id 不受物化上限约束,一批只解一段。
    @discardableResult
    func forEachPlaylistSongBatch(
        _ playlistID: String, batchSize: Int = LibraryScale.maxMaterializedRows, _ body: ([Song]) -> Bool
    ) -> Bool {
        let ids = playlistMemberIDs(playlistID)
        guard !ids.isEmpty else { return true }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return false }
        let size = Self.wholeCollectionBatchSize(batchSize)
        var start = 0
        while start < ids.count {
            let end = min(ids.count, start + size)
            guard let visible = visibleSongsOutsideTheModel(ids: Array(ids[start..<end]), lookup: lookup) else {
                return false
            }
            if !visible.isEmpty, !body(visible) { return true }
            start = end
        }
        return true
    }

    /// 全部可见专辑,逐批(键的顺序,不是标题顺序);`catalogAlbums()` 只给前 5,000 张。读不出来返回 `false`。
    @discardableResult
    func forEachCatalogAlbumBatch(batchSize: Int = LibraryScale.maxMaterializedRows, _ body: ([Album]) -> Bool) -> Bool {
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return false }
        _ = host.revisions.albums
        _ = host.revisions.isReadable
        do {
            let keys = try catalog.albumKeys(visibleOnly: true).keys
            let size = Self.wholeCollectionBatchSize(batchSize)
            var start = 0
            while start < keys.count {
                let end = min(keys.count, start + size)
                let albums = try catalog.albums(keys: keys[start..<end], visibleCounts: true)
                if !albums.isEmpty, !body(albums) { return true }
                start = end
            }
            return true
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }
    }

    /// 全部可见艺人,逐批;`catalogArtists()` 只给前 5,000 位。读不出来返回 `false`。
    @discardableResult
    func forEachCatalogArtistBatch(batchSize: Int = LibraryScale.maxMaterializedRows, _ body: ([Artist]) -> Bool) -> Bool {
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return false }
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            let keys = try catalog.artistKeys(visibleOnly: true).keys
            let size = Self.wholeCollectionBatchSize(batchSize)
            var start = 0
            while start < keys.count {
                let end = min(keys.count, start + size)
                let artists = try catalog.artists(keys: keys[start..<end], visibleCounts: true)
                if !artists.isEmpty, !body(artists) { return true }
                start = end
            }
            return true
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }
    }

    /// 全部可见专辑艺人,逐批;`catalogAlbumArtists()` 只给前 5,000 位。读不出来返回 `false`。
    @discardableResult
    func forEachCatalogAlbumArtistBatch(batchSize: Int = LibraryScale.maxMaterializedRows, _ body: ([Artist]) -> Bool) -> Bool {
        guard let host = catalogHost, let catalog = host.mirror.caughtUpCatalog else { return false }
        _ = host.revisions.albums
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            let browse = try catalog.albumArtistBrowse(order: .library, keeping: nil)
            let keys = browse.keys
            let size = Self.wholeCollectionBatchSize(batchSize)
            var start = 0
            while start < keys.count {
                let end = min(keys.count, start + size)
                let slice = keys[start..<end]
                let byKey = try catalog.albumArtists(keys: slice, in: browse)
                let artists = slice.compactMap { byKey[$0] }
                if !artists.isEmpty, !body(artists) { return true }
                start = end
            }
            return true
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }
    }

    /// 一位艺人 / 一张专辑 / 一张歌单的全部可见歌曲 id(播放队列、批量动作按 id 做,`play(queueIDs:)`)。
    /// nil:读不出来(不是「没有歌」)。
    func artistSongIDs(_ artistID: String, batchSize: Int = LibraryScale.maxMaterializedRows) -> [String]? {
        var ids: [String] = []
        return forEachArtistSongBatch(artistID, batchSize: batchSize) { ids.append(contentsOf: $0.map(\.id)); return true } ? ids : nil
    }

    func albumSongIDs(_ albumID: String, batchSize: Int = LibraryScale.maxMaterializedRows) -> [String]? {
        var ids: [String] = []
        return forEachAlbumSongBatch(albumID, batchSize: batchSize) { ids.append(contentsOf: $0.map(\.id)); return true } ? ids : nil
    }

    func playlistSongIDs(visibleMembersOf playlistID: String, batchSize: Int = LibraryScale.maxMaterializedRows) -> [String]? {
        var ids: [String] = []
        return forEachPlaylistSongBatch(playlistID, batchSize: batchSize) { ids.append(contentsOf: $0.map(\.id)); return true } ? ids : nil
    }

    /// 语音(Siri、快捷指令)按名字点的歌单要放的成员 id:普通歌单是它的成员 id,智能歌单是它命中的 id(后台在目录上算)。
    /// 普通歌单照歌单页上选的排序(「我喜欢」没选过时最近喜欢的在前,置顶的在最前),与车机的歌单页、点歌单直接播一样。
    /// 只看成员先后的排法只排 id;按歌曲的值排时同车机,放主线程外排好的前 5,000 首,读不出来就照歌单顺序。
    /// `shuffled` 时先后没有意义:整张歌单的成员都给(按歌曲的值排的歌单不再只剩前 5,000 首),跳过「不喜欢」的,同歌单页的随机播放。
    /// 只给 id,不取歌曲行;前 `probeLimit` 个里一首能放的都没有、而歌单又不比这长时返回 nil(同「没有可放的歌」)。
    @MainActor
    func playbackMemberIDs(
        ofPlaylistOrSmart id: String, shuffled: Bool = false, history: PlayHistoryStore = .shared, probeLimit: Int = 500,
        defaults: UserDefaults = .standard
    ) async -> [String]? {
        var ids: [String]
        if shuffled, playlists.contains(where: { $0.id == id }) {
            ids = playlistMemberIDs(id)
        } else if playlists.contains(where: { $0.id == id }) {
            let members = playlistMemberIDs(id), order = playlistDisplayOrder(id, defaults: defaults)
            if let ordered = order.memberIDs(members, pinned: pinnedSongIDs(forPlaylist: id)) {
                ids = ordered
            } else {
                ids = await playlistSongsOffTheMain(id, order: order)?.map(\.id) ?? members
            }
        } else if let smart = smartPlaylists.first(where: { $0.id == id }) {
            ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: self, history: history)
        } else {
            return nil
        }
        if shuffled { ids = ids.skippingDisliked(dislikedSongIDs) }
        guard !ids.isEmpty else { return nil }
        if ids.count > probeLimit { return ids }
        return ids.contains { visibleSong(id: $0)?.isPlayable == true } ? ids : nil
    }

    /// 本机文件源上相对路径对得上的行(身份认领用):走完整个源,不是前 5,000 首 —— 截断会让后面的歌看起来「不在库里」。
    func collectDeviceLocalPathCandidates(
        _ sourceID: String, requested: Set<String>, into index: inout IdentityResolutionIndex, present: inout Set<String>
    ) {
        var candidates: [String: [SongIdentityDeviceLocalPathMatch.Candidate]] = [:]
        var seen = Set<String>()
        forEachSourceVisibleSongBatch(sourceID) { batch in
            for song in batch where requested.contains(song.filePath) {
                candidates[song.filePath, default: []].append(Self.deviceLocalPathCandidate(song))
                seen.insert(song.id)
            }
            return true
        }
        for (path, found) in candidates { index.deviceLocalPathCandidates[path, default: []].append(contentsOf: found) }
        present.formUnion(seen)
    }

    /// 一个源里已存的、不在 `keep` 里的行(含已停用的源),走完整个源:电视单源扫描剪枝据此决定哪些歌要回滚、
    /// 要不要走剪枝那一路。只留要剪的行,不把整个源装进数组。
    func sourceStoredSongs(_ sourceID: String, notIn keep: Set<String>) -> [Song] {
        catalogHost?.flushAuthoritativeWritesSync()
        guard let catalog = catalogHost?.mirror.caughtUpCatalog else { return [] }
        var rows: [Song] = []
        try? catalog.forEachSongBatchInSource(sourceID, batchSize: 1_000) { batch in
            for song in batch where !keep.contains(song.id) && admittedOutsideTheModel(song) != nil {
                rows.append(song)
            }
            return true
        }
        return rows
    }

    /// 把一组行号按批取成歌曲(此刻的样子,同 `currentSongs`)交出去。调用方中途叫停时返回 `false`,读完返回 `true`。
    @discardableResult
    private func forEachSongBatch(
        atRowids rowids: ContiguousArray<Int32>,
        batchSize: Int,
        lookup: LibraryCatalogSongLookup,
        pendingSnapshot: [String: LibrarySongOverlay.Lookup],
        includesDisabledSources: Bool,
        stillBelongs: (Song) -> Bool,
        _ body: ([Song]) -> Bool
    ) throws -> Bool {
        let size = Self.wholeCollectionBatchSize(batchSize)
        var start = 0
        while start < rowids.count {
            let end = min(rowids.count, start + size)
            let songs = try currentBatch(
                atRowids: ContiguousArray(rowids[start..<end]), lookup: lookup, pendingSnapshot: pendingSnapshot,
                includesDisabledSources: includesDisabledSources, stillBelongs: stillBelongs
            )
            if !songs.isEmpty, !body(songs) { return false }
            start = end
        }
        return true
    }

    /// 一批行号(至多一批的上限)此刻的样子:待写登记里更新的用更新的,已删的去掉,停用源里的按 `includesDisabledSources`。
    fileprivate func currentBatch(
        atRowids slice: ContiguousArray<Int32>,
        lookup: LibraryCatalogSongLookup,
        pendingSnapshot: [String: LibrarySongOverlay.Lookup],
        includesDisabledSources: Bool,
        stillBelongs: (Song) -> Bool
    ) throws -> [Song] {
        if !includesDisabledSources {
            return try currentSongs(
                atRowids: slice, lookup: lookup, pendingSnapshot: pendingSnapshot, stillBelongs: stillBelongs
            ).songs
        }
        return try lookup.catalog.songs(rowids: slice).compactMap { row -> Song? in
            switch pendingSnapshot[row.id] ?? .unknown {
            case .deleted: return nil
            case .present(let newer): return admittedOutsideTheModel(newer)
            case .unknown, .renamed: return admittedOutsideTheModel(row)
            }
        }
    }
}

/// 一个范围里全部歌曲的游标:每次 `next()` 读下一批(至多 `LibraryScale.maxMaterializedRows` 首),上一批用完即放。
/// 调用方在两批之间可以 `await`(同步的 `forEach…Batch` 做不到);行号列表本身不受物化上限约束。
@MainActor
struct CatalogSongPager {
    private let library: MusicLibrary
    private let lookup: LibraryCatalogSongLookup
    private let rowids: ContiguousArray<Int32>
    private let includesDisabledSources: Bool
    private let batchSize: Int
    private var offset = 0
    /// 读的途中出了错:此前交出的批次有效,但集合没读完,调用方不要把它当成「就这些」。
    private(set) var failed = false

    /// nil:目录此刻答不了(不是「范围是空的」)。
    init?(library: MusicLibrary, scope: LibrarySongScope, batchSize: Int = LibraryScale.maxMaterializedRows) {
        library.observeCatalogSongs()
        guard let lookup = library.authoritativeCatalogLookup ?? library.rangeLookupOutsideTheModel else { return nil }
        do {
            rowids = try lookup.catalog.rowList(scope).rowids
        } catch {
            library.noteCatalogByIDReadFailure(error)
            return nil
        }
        self.library = library
        self.lookup = lookup
        includesDisabledSources = scope.includesDisabledSources
        self.batchSize = MusicLibrary.wholeCollectionBatchSize(batchSize)
    }

    var count: Int { rowids.count }

    /// 下一批歌曲;读完或读失败(见 `failed`)返回 nil。整批都被待写登记删掉时跳到下一批。
    mutating func next() -> [Song]? {
        while offset < rowids.count, !failed {
            let end = min(rowids.count, offset + batchSize)
            let slice = ContiguousArray(rowids[offset..<end])
            offset = end
            do {
                let songs = try library.currentBatch(
                    atRowids: slice, lookup: lookup, pendingSnapshot: lookup.pendingWrites.pendingLookups(),
                    includesDisabledSources: includesDisabledSources, stillBelongs: { _ in true }
                )
                if !songs.isEmpty { return songs }
            } catch {
                library.noteCatalogByIDReadFailure(error)
                failed = true
            }
        }
        return nil
    }
}

/// 全部可见艺人(或专辑艺人)的游标:每次 `next()` 读下一批(至多 `LibraryScale.maxMaterializedRows` 位),用完即放;
/// 两批之间调用方可以 `await`。键列表本身不受物化上限约束。
@MainActor
struct CatalogArtistPager {
    private let library: MusicLibrary
    private let catalog: LibraryCatalog
    private let keys: ContiguousArray<Int32>
    private let browse: LibraryAlbumArtistBrowse?
    private var offset = 0
    private(set) var failed = false

    /// nil:目录此刻答不了(不是「没有艺人」)。
    init?(library: MusicLibrary, albumArtists: Bool) {
        guard let host = library.catalogHost, let catalog = host.mirror.caughtUpCatalog else { return nil }
        _ = host.revisions.artists
        _ = host.revisions.albums
        _ = host.revisions.isReadable
        do {
            if albumArtists {
                let browse = try catalog.albumArtistBrowse(order: .library, keeping: nil)
                self.browse = browse
                keys = browse.keys
            } else {
                browse = nil
                keys = try catalog.artistKeys(visibleOnly: true).keys
            }
        } catch {
            library.noteCatalogByIDReadFailure(error)
            return nil
        }
        self.library = library
        self.catalog = catalog
    }

    /// 下一批艺人;读完或读失败(见 `failed`)返回 nil。
    mutating func next() -> [Artist]? {
        while offset < keys.count, !failed {
            let end = min(keys.count, offset + LibraryScale.maxMaterializedRows)
            let slice = keys[offset..<end]
            offset = end
            do {
                let artists: [Artist]
                if let browse {
                    let byKey = try catalog.albumArtists(keys: slice, in: browse)
                    artists = slice.compactMap { byKey[$0] }
                } else {
                    artists = try catalog.artists(keys: slice, visibleCounts: true)
                }
                if !artists.isEmpty { return artists }
            } catch {
                library.noteCatalogByIDReadFailure(error)
                failed = true
            }
        }
        return nil
    }
}
