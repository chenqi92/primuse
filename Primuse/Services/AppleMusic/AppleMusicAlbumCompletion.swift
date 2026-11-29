import Foundation
import MusicKit
import PrimuseKit

/// 专辑页用目录补全后的整张专辑。
struct AppleMusicAlbumCompletion: Equatable {
    /// 按目录曲序排好的整张专辑;资料库里有的用资料库那一行。
    // crash-pattern: allow library-array-property tracks belonging to a single Apple Music album
    let songs: [PrimuseKit.Song]
    /// 资料库里没有、只在目录里的那几首。
    // crash-pattern: allow song-id-collection-property catalog-only track IDs of a single Apple Music album
    let catalogOnlySongIDs: Set<String>
}

/// 专辑页按 Apple Music 目录补全整张专辑。怎么把目录曲目和资料库曲目对上在
/// `AppleMusicAlbumCompletionPolicy`,目录查询在 `AppleMusicCatalogNeighbors`。
extension AppleMusicLibraryService {
    /// 资料库里这张专辑只收了几首时,按目录把整张专辑排出来。专辑里有别的源的歌、
    /// 目录里找不到这张专辑、或者资料库已经收全时返回 nil,专辑页照原样显示。
    func completeAlbum(
        _ librarySongs: [PrimuseKit.Song],
        title albumTitle: String,
        artist albumArtist: String?
    ) async -> AppleMusicAlbumCompletion? {
        guard catalogPlaybackIsAvailable, !librarySongs.isEmpty,
              librarySongs.allSatisfy({ $0.sourceID == Self.systemSourceID }) else { return nil }
        guard let album = await catalogAlbum(for: librarySongs, title: albumTitle, artist: albumArtist),
              !Task.isCancelled else { return nil }
        let tracks = await AppleMusicCatalogNeighbors.tracks(of: album)
        guard !tracks.isEmpty, !Task.isCancelled else { return nil }

        let slots = AppleMusicAlbumCompletionPolicy.merge(
            catalogTracks: tracks.map(Self.catalogTrackIdentity),
            librarySongs: await libraryTrackIdentities(for: librarySongs)
        )
        let catalogOffsets = slots.compactMap { slot -> Int? in
            if case .catalog(let offset) = slot { return offset }
            return nil
        }
        guard !catalogOffsets.isEmpty, !Task.isCancelled else { return nil }
        let projected = Dictionary(
            uniqueKeysWithValues: zip(catalogOffsets, registerCatalogSongs(catalogOffsets.map { tracks[$0] }))
        )

        var seen = Set<String>()
        var catalogOnly = Set<String>()
        var songs: [PrimuseKit.Song] = []
        for slot in slots {
            let song: PrimuseKit.Song
            switch slot {
            case .library(let offset):
                song = librarySongs[offset]
            case .catalog(let offset):
                guard let catalogSong = projected[offset] else { continue }
                // 目录这一首其实在资料库里(收在别的专辑名下):照常用资料库那一行。
                if !isLibrarySong(catalogSong) { catalogOnly.insert(catalogSong.id) }
                song = catalogSong
            }
            if seen.insert(song.id).inserted { songs.append(song) }
        }
        guard !catalogOnly.isEmpty else { return nil }
        plog(
            "💿 Apple Music album completed '\(albumTitle)' library=\(librarySongs.count) "
                + "catalog=\(tracks.count) added=\(catalogOnly.count)"
        )
        return AppleMusicAlbumCompletion(songs: songs, catalogOnlySongIDs: catalogOnly)
    }

    /// 正在放的目录曲所在的专辑曲库里一首都没有时,「前往专辑」打开的那张
    /// (ID 规则见 `AppleMusicCatalogAlbumIdentity`)。曲库里的歌、没有专辑名、
    /// 或者现在放不了目录曲时返回 nil,入口照旧不出现。
    func catalogAlbum(forCatalogOnlySong song: PrimuseKit.Song) -> PrimuseKit.Album? {
        guard song.sourceID == Self.systemSourceID,
              catalogPlaybackIsAvailable,
              !isLibrarySong(song) else { return nil }
        let title = (song.albumTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return PrimuseKit.Album(
            id: AppleMusicCatalogAlbumIdentity.albumID(seedItemID: song.filePath),
            title: title,
            artistName: song.albumArtistName ?? song.artistName,
            year: song.year,
            genre: song.genre,
            coverArtPath: song.coverArtFileName,
            sourceID: Self.systemSourceID
        )
    }

    /// 搜索结果里的目录专辑点进去打开的那张(ID 规则见 `AppleMusicCatalogAlbumIdentity`)。
    func catalogAlbum(for album: MusicKit.Album) -> PrimuseKit.Album {
        PrimuseKit.Album(
            id: AppleMusicCatalogAlbumIdentity.albumID(catalogAlbumID: album.id.rawValue),
            title: album.title,
            artistName: album.artistName,
            year: album.releaseDate.map { Calendar.current.component(.year, from: $0) },
            genre: album.genreNames.first,
            coverArtPath: album.artwork?.url(width: 600, height: 600)?.absoluteString,
            songCount: album.trackCount,
            sourceID: Self.systemSourceID
        )
    }

    /// 上面两种专辑的整张曲目:按种子歌或专辑自己的目录 ID 找到目录里那张专辑,
    /// 全部曲目按曲序排好;其中恰好在资料库里的用资料库那一行。
    func catalogAlbumSongs(for album: PrimuseKit.Album) async -> AppleMusicAlbumCompletion? {
        guard catalogPlaybackIsAvailable,
              let catalogAlbum = await catalogMusicKitAlbum(for: album),
              !Task.isCancelled else { return nil }
        let tracks = await AppleMusicCatalogNeighbors.tracks(of: catalogAlbum)
        guard !tracks.isEmpty, !Task.isCancelled else { return nil }
        var seen = Set<String>()
        let songs = registerCatalogSongs(tracks).filter { seen.insert($0.id).inserted }
        plog("💿 Apple Music catalog album '\(catalogAlbum.title)' tracks=\(songs.count)")
        return AppleMusicAlbumCompletion(
            songs: songs,
            catalogOnlySongIDs: Set(songs.filter { !isLibrarySong($0) }.map(\.id))
        )
    }

    private func catalogMusicKitAlbum(for album: PrimuseKit.Album) async -> MusicKit.Album? {
        if let albumID = AppleMusicCatalogAlbumIdentity.catalogAlbumID(fromAlbumID: album.id) {
            let request = MusicCatalogResourceRequest<MusicKit.Album>(
                matching: \.id,
                equalTo: MusicItemID(albumID)
            )
            return try? await request.response().items.first
        }
        guard let seedID = AppleMusicCatalogAlbumIdentity.seedItemID(fromAlbumID: album.id),
              let seed = await catalogMusicKitSong(forItemID: seedID),
              !Task.isCancelled else { return nil }
        return try? await seed.with([.albums]).albums?.first
    }

    /// 这张专辑在目录里是哪一张。先按资料库曲目的目录 ID 找它所在的专辑,
    /// 曲目都没带目录 ID 时再按专辑名和艺人搜。
    private func catalogAlbum(
        for songs: [PrimuseKit.Song],
        title: String,
        artist: String?
    ) async -> MusicKit.Album? {
        for song in songs.prefix(3) {
            guard !Task.isCancelled else { return nil }
            guard let catalogSong = await catalogMusicKitSong(for: song) else { continue }
            if let album = try? await catalogSong.with([.albums]).albums?.first,
               AppleMusicAlbumCompletionPolicy.albumTitlesMatch(album.title, title) {
                return album
            }
        }
        let artistName = artist ?? songs.first?.albumArtistName ?? songs.first?.artistName ?? ""
        guard !Task.isCancelled else { return nil }
        return await AppleMusicCatalogNeighbors.album(matchingTitle: title, artist: artistName)
    }
}
