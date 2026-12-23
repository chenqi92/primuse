import Foundation
import PrimuseKit

/// 批量刮削第二阶段(专辑封面、艺人图)的范围。
///
/// 整串留在内存里的只有目标的 id(`artworkTargetIDs`,续跑认的就是它);专辑、艺人一页一页在主线程外读,用完即放,
/// 不随曲库变大。有没有封面按一小组专辑一起核对,不逐张各读一次。
extension MusicScraperService {
    /// 一次一起核对几张专辑。
    nonisolated static let artworkCheckSlice = 32
    /// 一次核对的专辑名下合起来多少首:超过的另起一组,一张很大的专辑自己一组。
    nonisolated static let artworkCheckSongs = 1_000
    /// 补封面时一次取几个目标。
    nonisolated static let artworkTargetPage = 500

    nonisolated static func albumArtworkTargetID(_ albumID: String) -> String { "album:\(albumID)" }

    nonisolated static func artistArtworkTargetID(_ artistID: String) -> String { "artist:\(artistID)" }

    // MARK: 挑目标

    /// 新的一轮要补的目标 id:这一轮的歌所属的专辑在前、艺人在后。`includingCovered`:已经有图的也算(重新刮削)。
    ///
    /// nil:读不出来(已提示)或被取消,不是「没有要补的」。
    static func artworkTargets(
        of songs: [Song], orSongIDs ids: ScrapeIDList?, in library: MusicLibrary, includingCovered: Bool
    ) async -> [String]? {
        guard library.catalogHost != nil else { return [] }
        do {
            var pager = try await ArtworkScopePager(of: songs, orSongIDs: ids, in: library)
            var targetIDs: [String] = []
            while let albums = try await pager.nextAlbums() {
                for slice in artworkCheckSlices(of: albums) {
                    var covered = Set<String>()
                    if !includingCovered { covered = try await albumsWithArtwork(slice.map(\.id), in: library) }
                    for album in slice where !covered.contains(album.id) { targetIDs.append(albumArtworkTargetID(album.id)) }
                }
            }
            while let artists = try await pager.nextArtists() {
                let missing: [String] = try await MusicLibrary.scrapeRead { _ in
                    artists
                        .filter { includingCovered || !MetadataAssetStore.shared.hasArtistImage(forArtistID: $0.id) }
                        .map { MusicScraperService.artistArtworkTargetID($0.id) }
                }
                targetIDs.append(contentsOf: missing)
            }
            return targetIDs
        } catch {
            reportArtworkReadFailure(error, "batch scrape artwork scope read", in: library)
            return nil
        }
    }

    /// 取消不算读失败,不提示。
    private static func reportArtworkReadFailure(_ error: Error, _ what: String, in library: MusicLibrary) {
        guard !(error is CancellationError), !Task.isCancelled else { return }
        library.noteCatalogByIDReadFailure(error)
        MusicLibrary.reportWholeCollectionReadFailure(what)
    }

    // MARK: 有没有封面

    /// 按张数和名下的歌数分组,先后不变。
    nonisolated static func artworkCheckSlices(of albums: [Album]) -> [ArraySlice<Album>] {
        var slices: [ArraySlice<Album>] = []
        var start = 0
        var songs = 0
        for index in albums.indices {
            let count = albums[index].songCount
            if index > start, index - start >= artworkCheckSlice || songs + count > artworkCheckSongs {
                slices.append(albums[start..<index])
                start = index
                songs = 0
            }
            songs += count
        }
        if start < albums.count { slices.append(albums[start..<albums.count]) }
        return slices
    }

    /// 这张专辑有没有封面,规则同 `albumsWithArtwork`。读不出来就抛错,不当成「没有封面」。
    static func albumHasArtwork(_ albumID: String, in library: MusicLibrary) async throws -> Bool {
        try await albumsWithArtwork([albumID], in: library).contains(albumID)
    }

    /// 这几张专辑里已经有封面的:存过专辑封面、名下有歌带着封面,或用户给它选过、传过。查文件、读歌都在主线程外
    /// (目录的连接池被扫描、整库排序占满时要排队,不能让主线程等),一组只读一次。读不出来就抛错,不当成「没有封面」。
    static func albumsWithArtwork(_ albumIDs: [String], in library: MusicLibrary) async throws -> Set<String> {
        var covered: Set<String> = try await MusicLibrary.scrapeRead { _ in
            Set(albumIDs.filter { MetadataAssetStore.shared.hasAlbumCover(forAlbumID: $0) })
        }
        try Task.checkCancellation()
        let open = albumIDs.filter { !covered.contains($0) }
        guard !open.isEmpty else { return covered }
        guard let songs = await library.albumSongsOffTheMain(open) else { throw LibraryCatalogReaderError.unavailable }
        try Task.checkCancellation()

        // 专辑 id → 用户给它选的那首歌。
        var chosen: [String: SongIdentity] = [:]
        for albumID in open {
            if songs[albumID]?.contains(where: { $0.coverArtFileName?.isEmpty == false }) == true {
                covered.insert(albumID)
                continue
            }
            guard let override = library.artworkOverride(for: LibraryArtworkOwner(kind: .album, id: albumID)) else { continue }
            if case .uploaded = LibraryArtworkOverridePolicy.resolve(override: override, resolvedSongID: nil, eligibleSongIDs: []) {
                covered.insert(albumID)
            } else if override.mode == .selectedSong, let identity = override.selectedSongIdentity, !identity.songID.isEmpty {
                chosen[albumID] = identity
            }
        }
        // 选的那首只有还在这张专辑里才算数,平常上面已经读到它了;这里补的是刚挪进来、目录还没提交的,和排在 5,000 首之后的。
        // 先按 id 读;按 id 不在的(别的设备上选的、本机换过 id 的)再按身份认。
        guard !chosen.isEmpty else { return covered }
        var songIDs = chosen.mapValues(\.songID)
        var chosenSongs = try await songsForCoverIDs(Array(songIDs.values), in: library)
        let readIDs = Set(chosenSongs.map(\.id))
        let renamed = try await chosenSongsUnderNewIDs(chosen.filter { !readIDs.contains($0.value.songID) }, in: library)
        if !renamed.isEmpty {
            let read = try await songsForCoverIDs(Array(renamed.values), in: library)
            chosenSongs += read
            songIDs.merge(renamed) { _, new in new }
        }
        for song in chosenSongs where song.coverArtFileName?.isEmpty == false {
            if let albumID = song.albumID, songIDs[albumID] == song.id { covered.insert(albumID) }
        }
        return covered
    }

    private static func songsForCoverIDs(_ ids: [String], in library: MusicLibrary) async throws -> [Song] {
        guard let songs = await library.visibleSongsOffTheMain(ids: ids, limit: ids.count) else { throw LibraryCatalogReaderError.unavailable }
        return songs
    }

    /// 选的那首按 id 不在时,它在本机是哪一首:专辑 id → 本机的歌 id,认不出的不给。它在不在这张专辑里由调用方核对。
    ///
    /// 前 5,000 首已经读过、都没有封面,所以先问目录整张专辑有没有哪一首带着封面(一句,只给一个 id):没有就不用认,
    /// 几乎总是停在这里。有的才在主线程外按路径与标题找候选,一次一张专辑,至多 5,000 行;候选多到取不全时算认不出。
    private static func chosenSongsUnderNewIDs(
        _ choices: [String: SongIdentity], in library: MusicLibrary
    ) async throws -> [String: String] {
        guard !choices.isEmpty else { return [:] }
        // 刚入库、目录还没提交的歌这里读不到:等它们提交,至多 2 秒。
        if let writes = library.catalogHost?.pendingWrites, writes.pendingCount > 0 {
            _ = await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2))
        }
        guard let lookup = library.authoritativeCatalogLookup ?? library.rangeLookupOutsideTheModel
        else { throw LibraryCatalogReaderError.unavailable }
        var songIDs: [String: String] = [:]
        // 本机移除过、在停用的源里的:原来那首还在,只是看不见,不另找一首顶替。
        for (albumID, identity) in choices where library.deviceLocalExcludedSongsByID[identity.songID] == nil {
            try Task.checkCancellation()
            let rows: [Song] = try await MusicLibrary.scrapeRead { _ in
                guard try lookup.song(id: identity.songID) == nil,
                      let coverID = try lookup.catalog.preferredArtworkSongID(albumID: albumID),
                      try lookup.song(id: coverID)?.coverArtFileName?.isEmpty == false else { return [] }
                let candidates = try lookup.catalog.identityCandidateSongs(
                    .everything, paths: Set([identity.filePath].filter { !$0.isEmpty }),
                    titles: Set([identity.title].filter { !$0.isEmpty })
                )
                return candidates.isComplete ? candidates.songs : []
            }
            let admitted = library.admittingStoredSongs(rows).compactMap { $0 }
            if let match = localMatch(of: identity, among: admitted, in: library) { songIDs[albumID] = match.id }
        }
        return songIDs
    }

    /// 规则与先后同界面上认自选封面的那首(`MusicLibrary.artworkPresentation(for:)`):本机文件按相对路径,再是同一个
    /// 云账号下的同一路径,最后是标题、时长与艺人;`rows` 是库内顺序,对得上的取头一首。
    private static func localMatch(of identity: SongIdentity, among rows: [Song], in library: MusicLibrary) -> Song? {
        guard !rows.isEmpty else { return nil }
        let samePath = identity.filePath.isEmpty ? [] : rows.filter { $0.filePath == identity.filePath }
        let localSources = library.deviceLocalSourceIDsProvider?() ?? []
        let localFiles = samePath.filter { localSources.contains($0.sourceID) }.map {
            SongIdentityDeviceLocalPathMatch.Candidate(songID: $0.id, title: $0.title, duration: $0.duration)
        }
        if let id = SongIdentityDeviceLocalPathMatch.match(identity, among: localFiles) { return samePath.first { $0.id == id } }
        if let account = identity.cloudAccountID,
           let song = samePath.first(where: { library.sourceIdentityResolver?($0.sourceID) == account }) { return song }
        guard !identity.title.isEmpty else { return nil }
        return rows.first {
            $0.title == identity.title && abs($0.duration - identity.duration) < 1.0
                && (identity.artistName == nil || $0.artistName == identity.artistName)
        }
    }

    // MARK: 一页一页补

    /// 一页目标(至多 `artworkTargetPage` 个)此刻的样子:要去搜封面的专辑,其余当场就有结论的各有几个。三者加起来就是这一页。
    ///
    /// 艺人只看音乐源给的头像在不在:Apple 目录里的歌手照片只在显示时现取、不存盘,批量补全不去取。已经不在库里的专辑
    /// 看存过的封面,重新刮削时换不成新的,算没有。`skipsCovered`:续跑的目标是上次挑的,这段时间里已经有了封面的不再搜。
    /// nil:读不出来(已提示)或被取消。
    static func artworkTargetBatch(
        _ targetIDs: [String], in library: MusicLibrary, overwriteCover: Bool, skipsCovered: Bool
    ) async -> (albums: [Album], available: Int, unavailable: Int)? {
        do {
            let albumIDs = targetIDs.filter { $0.hasPrefix("album:") }.map { String($0.dropFirst(6)) }
            let found = try await albumsStillVisible(albumIDs, in: library)
            var batch: (albums: [Album], available: Int, unavailable: Int) = try await MusicLibrary.scrapeRead { _ in
                var byTarget = Dictionary(
                    found.map { (MusicScraperService.albumArtworkTargetID($0.id), $0) }, uniquingKeysWith: { first, _ in first }
                )
                var albums: [Album] = []
                var available = 0
                for targetID in targetIDs {
                    if let album = byTarget.removeValue(forKey: targetID) {
                        albums.append(album)
                    } else if MusicScraperService.hasStoredArtwork(targetID: targetID, overwriteCover: overwriteCover) {
                        available += 1
                    }
                }
                return (albums, available, targetIDs.count - albums.count - available)
            }
            guard skipsCovered else { return batch }
            var missing: [Album] = []
            for slice in artworkCheckSlices(of: batch.albums) {
                let covered = try await albumsWithArtwork(slice.map(\.id), in: library)
                missing.append(contentsOf: slice.filter { !covered.contains($0.id) })
            }
            batch.available += batch.albums.count - missing.count
            batch.albums = missing
            return batch
        } catch {
            reportArtworkReadFailure(error, "batch scrape artwork target read", in: library)
            return nil
        }
    }

    /// 不用联网就有结论的目标有没有图。
    nonisolated private static func hasStoredArtwork(targetID: String, overwriteCover: Bool) -> Bool {
        if targetID.hasPrefix("album:") {
            return !overwriteCover && MetadataAssetStore.shared.hasAlbumCover(forAlbumID: String(targetID.dropFirst(6)))
        }
        if targetID.hasPrefix("artist:") {
            return MetadataAssetStore.shared.hasArtistImage(forArtistID: String(targetID.dropFirst(7)))
        }
        return false
    }

    /// 这些专辑里此刻还在库里的。这一阶段能走几个小时,目录偶尔有一会儿答不了:隔一两秒再读两次,还是不行才算读不出来。
    private static func albumsStillVisible(_ ids: [String], in library: MusicLibrary) async throws -> [Album] {
        guard !ids.isEmpty, let host = library.catalogHost else { return [] }
        var failures = 0
        while true {
            do {
                guard let catalog = host.mirror.caughtUpCatalog else { throw LibraryCatalogReaderError.unavailable }
                return try await MusicLibrary.scrapeRead { _ in try catalog.albums(visibleIDs: ids) }
            } catch {
                failures += 1
                guard failures < 3 else { throw error }
                try await Task.sleep(for: .seconds(failures))
            }
        }
    }

    #if DEBUG
    /// 测试用:把整个范围一次收齐。真的一轮不收成数组,只留目标的 id(`artworkTargets`)。
    static func artworkScope(
        of songs: [Song], orSongIDs ids: ScrapeIDList?, in library: MusicLibrary,
        keepsAlbum: @MainActor (String) async throws -> Bool, keepsArtist: @escaping @Sendable (String) -> Bool
    ) async -> (albums: [Album], artists: [Artist])? {
        guard library.catalogHost != nil else { return ([], []) }
        do {
            var pager = try await ArtworkScopePager(of: songs, orSongIDs: ids, in: library)
            var albums: [Album] = []
            while let page = try await pager.nextAlbums() {
                for album in page {
                    let keeps = try await keepsAlbum(album.id)
                    if keeps { albums.append(album) }
                }
            }
            var artists: [Artist] = []
            while let page = try await pager.nextArtists() { artists.append(contentsOf: page.filter { keepsArtist($0.id) }) }
            return (albums, artists)
        } catch {
            reportArtworkReadFailure(error, "batch scrape artwork scope read", in: library)
            return nil
        }
    }
    #endif
}

/// 这一轮的歌所属的专辑与艺人,一页一页给,一页至多 `LibraryScale.maxMaterializedRows` 个,都在主线程外读。
///
/// 「整库」只在这一轮的歌覆盖了全部可见音乐时才成立,那时只拿行号,不攒归属;否则按这批歌的归属取,不能当成「库里前
/// 5,000 张专辑」。艺人按名字对得上的也算(同名的可能排在任何位置),所以艺人表总是走完。读不出来就抛错。
@MainActor
struct ArtworkScopePager {
    private let catalog: LibraryCatalog
    /// nil:整库。
    private let targets: ArtworkScopeTargets?
    /// 整库时的专辑行号;非整库时是空的,专辑按 `albumIDs` 取。
    private let albumKeys: ContiguousArray<Int32>
    private let albumIDs: [String]
    /// 走到艺人才读:核对专辑可能要好一会儿。
    private var artistKeys: ContiguousArray<Int32>?
    private var albumOffset = 0
    private var artistOffset = 0

    init(of songs: [Song], orSongIDs ids: ScrapeIDList?, in library: MusicLibrary) async throws {
        guard let catalog = library.catalogHost?.mirror.caughtUpCatalog else { throw LibraryCatalogReaderError.unavailable }
        self.catalog = catalog
        if try await Self.coversAllVisibleMusic(songs, orSongIDs: ids, in: library, catalog: catalog) {
            targets = nil
            albumKeys = try await MusicLibrary.scrapeRead { _ in try catalog.albumKeys(visibleOnly: true).keys }
            albumIDs = []
        } else {
            let read = try await Self.readTargets(of: songs, orSongIDs: ids, in: library)
            targets = read
            albumKeys = []
            albumIDs = try await MusicLibrary.scrapeRead { _ in read.albumIDs.sorted() }
        }
    }

    var isWholeVisibleLibrary: Bool { targets == nil }

    /// 下一页专辑;走完为 nil。
    mutating func nextAlbums() async throws -> [Album]? {
        try Task.checkCancellation()
        let catalog = self.catalog, keys = self.albumKeys, ids = self.albumIDs, isWhole = isWholeVisibleLibrary
        let count = isWhole ? keys.count : ids.count
        guard albumOffset < count else { return nil }
        let range = albumOffset..<min(count, albumOffset + LibraryScale.maxMaterializedRows)
        albumOffset = range.upperBound
        let page: [Album] = try await MusicLibrary.scrapeRead { _ in
            if isWhole { return try catalog.albums(keys: keys[range], visibleCounts: true) }
            return try catalog.albums(visibleIDs: ids[range])
        }
        return page
    }

    /// 艺人表下一页里属于这一轮的(可能一位都没有);走完为 nil。表里就是全部可见的艺人,没列出来的按 id 也查不到
    /// (`LibraryCatalog.visibleArtist(id:)` 是同一个口径),不再逐位另查。
    mutating func nextArtists() async throws -> [Artist]? {
        try Task.checkCancellation()
        let catalog = self.catalog, targets = self.targets
        let keys: ContiguousArray<Int32>
        if let known = artistKeys {
            keys = known
        } else {
            keys = try await MusicLibrary.scrapeRead { _ in try catalog.artistKeys(visibleOnly: true).keys }
            artistKeys = keys
        }
        guard artistOffset < keys.count else { return nil }
        let range = artistOffset..<min(keys.count, artistOffset + LibraryScale.maxMaterializedRows)
        artistOffset = range.upperBound
        let page: [Artist] = try await MusicLibrary.scrapeRead { _ in
            try catalog.artists(keys: keys[range], visibleCounts: true).filter { targets?.includes($0) ?? true }
        }
        return page
    }

    /// 这一轮的歌是不是覆盖了全部可见音乐。只数其中的音乐:选了一批有声书章节,首数再多也不是整库。
    /// 计数模型可能还没跟上,只拿它排除明显不够的;够的再按目录一批一批核对 id,不读整首歌。
    private static func coversAllVisibleMusic(
        _ songs: [Song], orSongIDs ids: ScrapeIDList?, in library: MusicLibrary, catalog: LibraryCatalog
    ) async throws -> Bool {
        // 本机移除过的歌要看整首才认得出,目录里也许还有它那一行:按归属取,不把它的专辑带进来。
        guard library.deviceLocalExcludedSongIdentities.isEmpty else { return false }
        let list = ids ?? .memory(songs.map(\.id))
        if let counted = LibraryCountsModel.musicSongCount(in: library), list.count < counted { return false }
        let musicCount = try await MusicLibrary.scrapeRead { _ in try catalog.songCount(.visibleMusic) }
        guard musicCount > 0, list.count >= musicCount else { return false }
        var selected = 0
        var offset = 0
        while offset < list.count {
            try Task.checkCancellation()
            let range = offset..<min(list.count, offset + MusicLibrary.scrapeBatchSize)
            guard ids == nil || VisibleSongIDPager.failsReadAt?(offset) != true, let batch = await list.ids(in: range)
            else { throw LibraryCatalogReaderError.unavailable }
            selected += try await MusicLibrary.scrapeRead { _ in try catalog.songIDs(batch, inScope: .visibleMusic).count }
            offset = range.upperBound
        }
        return selected >= musicCount
    }

    /// 这一轮的歌各属哪张专辑、哪位艺人。数组入口按交来的歌算;按 id 的一批一批读,只留归属。
    private static func readTargets(
        of songs: [Song], orSongIDs ids: ScrapeIDList?, in library: MusicLibrary
    ) async throws -> ArtworkScopeTargets {
        guard let ids else { return await ArtworkScopeTargets.offTheMain(songs) }
        var targets = ArtworkScopeTargets()
        var offset = 0
        while offset < ids.count {
            try Task.checkCancellation()
            guard let batch = await library.scrapeSongBatch(ids, at: offset) else { throw LibraryCatalogReaderError.unavailable }
            targets.merge(await ArtworkScopeTargets.offTheMain(batch.songs))
            offset += MusicLibrary.scrapeBatchSize
        }
        return targets
    }
}

/// 这一轮的歌所属的专辑与艺人(id 与名字),一批一批累加;只留归属,不留歌。
struct ArtworkScopeTargets: Sendable {
    private(set) var albumIDs = Set<String>()
    private(set) var artistIDs = Set<String>()
    private(set) var artistNames = Set<String>()

    /// 一批歌(几千首)的归属,在主线程外算。
    static func offTheMain(_ songs: [Song]) async -> ArtworkScopeTargets {
        await Task.detached(priority: .userInitiated) {
            var targets = ArtworkScopeTargets()
            targets.absorb(songs)
            return targets
        }.value
    }

    /// 歌上记着这位艺人的 id,或名字对得上(不分大小写、去掉首尾空白)。
    func includes(_ artist: Artist) -> Bool {
        artistIDs.contains(artist.id) || artistNames.contains(Self.nameKey(artist.name))
    }

    mutating func absorb(_ songs: [Song]) {
        albumIDs.formUnion(songs.compactMap(\.albumID))
        artistIDs.formUnion(songs.compactMap(\.artistID))
        artistNames.formUnion(songs.compactMap(\.artistName).map(Self.nameKey).filter { !$0.isEmpty })
    }

    mutating func merge(_ other: ArtworkScopeTargets) {
        albumIDs.formUnion(other.albumIDs)
        artistIDs.formUnion(other.artistIDs)
        artistNames.formUnion(other.artistNames)
    }

    private static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
