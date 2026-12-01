import Foundation
import PrimuseKit

extension MusicScraperService {
    /// 批量刮削第二阶段(专辑封面、艺人图)的范围:这一轮交来的歌所属的专辑与艺人。
    ///
    /// 「整库」只在交来的歌覆盖了全部可见音乐时才成立;曲库比 5,000 首大时,一批 5,000 首只是其中一部分,
    /// 它的专辑与艺人按这批歌的归属取,不能当成「库里前 5,000 张专辑」。整库时分批走完全部专辑与艺人,
    /// 非整库时艺人按名字对得上的也要算(它们可能排在前 5,000 位之后),所以艺人表也分批走完,只留属于这一轮的。
    static func artworkScope(of songs: [Song], in library: MusicLibrary) -> (albums: [Album], artists: [Artist]) {
        var targets = ArtworkScopeTargets()
        targets.absorb(songs)
        return artworkScope(targets: targets, in: library)
    }

    /// 同 `artworkScope(of:in:)`,范围由一批一批累加出来的专辑 / 艺人归属给(整张歌单不装进数组)。
    static func artworkScope(targets: ArtworkScopeTargets, in library: MusicLibrary) -> (albums: [Album], artists: [Artist]) {
        let musicCount = library.catalogMusicSongCount()
        let isWholeVisibleLibrary = musicCount > 0 && targets.songCount >= musicCount
        let targetAlbumIDs = targets.albumIDs
        let targetArtistIDs = targets.artistIDs
        let targetArtistNames = targets.artistNames
        var albums: [Album] = []
        if isWholeVisibleLibrary {
            library.forEachCatalogAlbumBatch { albums.append(contentsOf: $0); return true }
        } else {
            albums = targetAlbumIDs.sorted().compactMap { library.visibleAlbum(id: $0) }
        }
        var seenArtistIDs = Set<String>()
        var artists: [Artist] = []
        library.forEachCatalogArtistBatch { batch in
            for artist in batch {
                let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard isWholeVisibleLibrary || targetArtistIDs.contains(artist.id) || targetArtistNames.contains(name) else { continue }
                seenArtistIDs.insert(artist.id)
                artists.append(artist)
            }
            return true
        }
        for artistID in targetArtistIDs.sorted() where !seenArtistIDs.contains(artistID) {
            if let artist = library.visibleArtist(id: artistID) { artists.append(artist) }
        }
        return (albums, artists)
    }
}

/// 这一轮交来的歌所属的专辑与艺人(id 与名字),一批一批累加;只留归属,不留歌。
struct ArtworkScopeTargets {
    private(set) var songCount = 0
    private(set) var albumIDs = Set<String>()
    private(set) var artistIDs = Set<String>()
    private(set) var artistNames = Set<String>()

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
}
