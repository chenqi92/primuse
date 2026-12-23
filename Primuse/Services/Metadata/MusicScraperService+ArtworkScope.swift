import Foundation
import PrimuseKit

extension MusicScraperService {
    /// 批量刮削第二阶段(专辑封面、艺人图)的范围:这一轮的歌所属的专辑与艺人,只留 `keepsAlbum`、`keepsArtist` 要的。
    ///
    /// 「整库」只在这一轮的歌覆盖了全部可见音乐时才成立;否则专辑与艺人按这批歌的归属取,不能当成「库里前 5,000 张专辑」。
    /// 整库时分批走完全部专辑与艺人;非整库时艺人按名字对得上的也要算(它们可能排在前 5,000 位之后),所以艺人表也分批走完,
    /// 只留属于这一轮的。歌、专辑、艺人都在主线程外一批一批读,歌只累加归属、用完即放。`keepsAlbum` 逐张问,
    /// 它抛错(专辑的歌读不出来)时整个范围算没读出来。
    ///
    /// nil:读不出来(已提示)或被取消,不是「没有专辑」。
    static func artworkScope(
        of songs: [Song], orSongIDs ids: ScrapeIDList?, in library: MusicLibrary,
        keepsAlbum: @MainActor (String) async throws -> Bool, keepsArtist: @escaping @Sendable (String) -> Bool
    ) async -> (albums: [Album], artists: [Artist])? {
        guard let host = library.catalogHost else { return ([], []) }
        do {
            let targets = try await artworkScopeTargets(of: songs, orSongIDs: ids, in: library)
            guard let catalog = host.mirror.caughtUpCatalog else { throw LibraryCatalogReaderError.unavailable }
            let musicCount: Int
            if let counted = LibraryCountsModel.musicSongCount(in: library) {
                musicCount = counted
            } else {
                musicCount = try await MusicLibrary.scrapeRead { _ in try catalog.songCount(.visibleMusic) }
            }
            let isWholeVisibleLibrary = musicCount > 0 && targets.songCount >= musicCount
            let artists = try await artistsInArtworkScope(
                targets, isWholeVisibleLibrary: isWholeVisibleLibrary, catalog: catalog, keeps: keepsArtist
            )

            let albumKeys: ContiguousArray<Int32>
            let albumIDs: [String]
            if isWholeVisibleLibrary {
                albumKeys = try await MusicLibrary.scrapeRead { _ in try catalog.albumKeys(visibleOnly: true).keys }
                albumIDs = []
            } else {
                albumKeys = []
                albumIDs = targets.albumIDs.sorted()
            }
            let albumCount = isWholeVisibleLibrary ? albumKeys.count : albumIDs.count
            var albums: [Album] = []
            var start = 0
            while start < albumCount {
                let range = start..<min(albumCount, start + LibraryScale.maxMaterializedRows)
                let batch: [Album] = try await MusicLibrary.scrapeRead { _ in
                    if isWholeVisibleLibrary { return try catalog.albums(keys: albumKeys[range], visibleCounts: true) }
                    return try catalog.albums(visibleIDs: albumIDs[range])
                }
                for (index, album) in batch.enumerated() {
                    if index.isMultiple(of: artworkCheckSlice) { await Task.yield() }
                    try Task.checkCancellation()
                    if try await keepsAlbum(album.id) { albums.append(album) }
                }
                start = range.upperBound
            }
            return (albums, artists)
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled else { return nil }
            library.noteCatalogByIDReadFailure(error)
            MusicLibrary.reportWholeCollectionReadFailure("batch scrape artwork scope read")
            return nil
        }
    }

    /// 封面阶段在主线程上连着核对几张专辑(几位艺人)就让出一次。
    nonisolated static let artworkCheckSlice = 32

    /// 这张专辑有没有封面:存过专辑封面、名下有歌带着封面,或用户给它选过、传过。名下的歌在主线程外读:这一读走目录的
    /// 连接池,扫描、整库排序把连接占满时要排队,不能让主线程等。读不出来就抛错,不当成「没有封面」。
    static func albumHasArtwork(_ albumID: String, in library: MusicLibrary) async throws -> Bool {
        if MetadataAssetStore.shared.hasAlbumCover(forAlbumID: albumID) { return true }
        guard let songs = await library.albumSongsOffTheMain(albumID) else { throw LibraryCatalogReaderError.unavailable }
        if songs.contains(where: { $0.coverArtFileName?.isEmpty == false }) { return true }
        let presentation = library.artworkPresentation(for: LibraryArtworkOwner(kind: .album, id: albumID))
        return presentation.uploadedContentID != nil || presentation.selectedSong?.coverArtFileName?.isEmpty == false
    }

    /// 已经列进目标的一项此刻有没有图。专辑的歌读不出来时答没有:照常去补,那一步会先看存过的专辑封面。
    static func isArtworkAvailable(targetID: String, in assetStore: MetadataAssetStore, library: MusicLibrary) async -> Bool {
        if targetID.hasPrefix("album:") {
            return (try? await albumHasArtwork(String(targetID.dropFirst(6)), in: library)) == true
        }
        if targetID.hasPrefix("artist:") {
            return assetStore.hasArtistImage(forArtistID: String(targetID.dropFirst(7)))
        }
        return false
    }

    /// 这一轮的歌各属哪张专辑、哪位艺人。数组入口按交来的歌算;按 id 的一批一批读,只留归属。
    private static func artworkScopeTargets(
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

    /// 艺人表分批走完,全在主线程外;艺人表里没有、歌上却记着的那几位再按 id 各查一次。
    private static func artistsInArtworkScope(
        _ targets: ArtworkScopeTargets, isWholeVisibleLibrary: Bool, catalog: LibraryCatalog,
        keeps: @escaping @Sendable (String) -> Bool
    ) async throws -> [Artist] {
        try await MusicLibrary.scrapeRead { isCancelled in
            var seen = Set<String>()
            var artists: [Artist] = []
            let keys = try catalog.artistKeys(visibleOnly: true).keys
            var start = 0
            while start < keys.count {
                if isCancelled() { throw CancellationError() }
                let end = min(keys.count, start + LibraryScale.maxMaterializedRows)
                for artist in try catalog.artists(keys: keys[start..<end], visibleCounts: true) {
                    let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard isWholeVisibleLibrary || targets.artistIDs.contains(artist.id)
                            || targets.artistNames.contains(name) else { continue }
                    seen.insert(artist.id)
                    if keeps(artist.id) { artists.append(artist) }
                }
                start = end
            }
            for artistID in targets.artistIDs.sorted() where !seen.contains(artistID) {
                if isCancelled() { throw CancellationError() }
                if let artist = try catalog.visibleArtist(id: artistID), keeps(artistID) { artists.append(artist) }
            }
            return artists
        }
    }
}

/// 这一轮的歌所属的专辑与艺人(id 与名字),一批一批累加;只留归属,不留歌。
struct ArtworkScopeTargets: Sendable {
    private(set) var songCount = 0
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

    mutating func absorb(_ songs: [Song]) {
        songCount += songs.count
        albumIDs.formUnion(songs.compactMap(\.albumID))
        artistIDs.formUnion(songs.compactMap(\.artistID))
        artistNames.formUnion(
            songs.compactMap(\.artistName)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    mutating func merge(_ other: ArtworkScopeTargets) {
        songCount += other.songCount
        albumIDs.formUnion(other.albumIDs)
        artistIDs.formUnion(other.artistIDs)
        artistNames.formUnion(other.artistNames)
    }
}
