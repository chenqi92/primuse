import PrimuseKit
import SwiftUI

/// 「最近播放」里的一张卡,首页那一块与「全部」页共用。
struct RecentPlaybackTile: Identifiable, Hashable, Sendable {
    enum Content: Hashable, Sendable {
        case song(Song), album(Album), playlist(Playlist), smartPlaylist(SmartPlaylist), artist(Artist)

        var title: String {
            switch self {
            case .song(let value): value.title
            case .album(let value): value.title
            case .playlist(let value): value.name
            case .smartPlaylist(let value): value.name
            case .artist(let value): value.name
            }
        }

        var kindTitle: LocalizedStringKey {
            switch self {
            case .song: "tab_songs"
            case .album: "album_label"
            case .playlist, .smartPlaylist: "tab_playlists"
            case .artist: "artist_label"
            }
        }
    }

    let id: String
    let content: Content
    /// 最近一次放的时候;启动时先摆的那一份(还对不上记录)没有。
    let playedAt: Date?

    /// 是一首歌时就是这首歌(离线模式按它筛)。
    var song: Song? {
        if case .song(let song) = content { return song }
        return nil
    }
}

/// 首页「最近播放」那一块与「全部」页共用的取条目办法,排法本身是 `RecentPlaybackHistory.merging(recorded:heard:songsOnly:limit:)`:
/// 听歌记录里认得出、能放的音乐(连同它的专辑)与明确入口记下的(`RecentPlaybackStore`)排在一起,再按 id 换成卡片。
/// 两处只是读法不同:那一块照旧在 body 里按 id 读(`sectionTiles`);「全部」页在 `.task` 里读,
/// 歌、专辑、艺人都在主线程外一次读完(`pageTiles`)。
@MainActor
enum RecentPlaybackTiles {
    /// 按 id 换成卡片内容的几样。
    struct Lookup {
        let song: @MainActor (String) -> Song?
        let album: @MainActor (String) -> Album?
        let artist: @MainActor (String) -> Artist?
        let playlist: @MainActor (String) -> Playlist?
        let smartPlaylist: @MainActor (String) -> SmartPlaylist?
    }

    /// 这几条听歌记录里认得出、能放的音乐;`resolve` 给出记录对应的本机那首歌。
    static func heard(
        _ entries: some Sequence<PlayHistoryStore.Entry>, player: AudioPlayerService, resolve: (PlayHistoryStore.Entry) -> Song?
    ) -> [RecentPlaybackHistory.HeardSong] {
        entries.compactMap { entry in
            guard let song = resolve(entry), song.isPlayable, player.listeningSpace(of: song) == .music else { return nil }
            return RecentPlaybackHistory.HeardSong(songID: song.id, albumID: song.albumID, playedAt: entry.playedAt)
        }
    }

    /// 排好的条目换成卡片,换不出来的(删了、源停用了、不再算音乐)跳过,至多 `limit` 张;够了就不再往下换。
    static func tiles(
        _ items: [RecentPlaybackItem], limit: Int, player: AudioPlayerService, lookup: Lookup
    ) -> [RecentPlaybackTile] {
        var tiles: [RecentPlaybackTile] = []
        for item in items where tiles.count < limit {
            if let content = content(of: item, player: player, lookup: lookup) {
                tiles.append(RecentPlaybackTile(id: item.id, content: content, playedAt: item.playedAt))
            }
        }
        return tiles
    }

    private static func content(
        of item: RecentPlaybackItem, player: AudioPlayerService, lookup: Lookup
    ) -> RecentPlaybackTile.Content? {
        switch item.kind {
        case .song:
            lookup.song(item.entityID).flatMap { $0.isPlayable && player.listeningSpace(of: $0) == .music ? .song($0) : nil }
        case .album:
            lookup.album(item.entityID).map(RecentPlaybackTile.Content.album)
        case .playlist:
            lookup.playlist(item.entityID).map(RecentPlaybackTile.Content.playlist)
                ?? lookup.smartPlaylist(item.entityID).map(RecentPlaybackTile.Content.smartPlaylist)
        case .artist:
            lookup.artist(item.entityID).map(RecentPlaybackTile.Content.artist)
        }
    }
}

// MARK: - 首页那一块

extension RecentPlaybackTiles {
    /// 首页那一块:听歌记录看最近 `sectionHistoryWindow` 条,排好的至多 `RecentPlaybackHistory.limit` 条,
    /// 在 body 里按 id 读(那一块原有的读法,条数小)。`history`、`recorded` 只有测试换。
    static func sectionTiles(
        songsOnly: Bool, limit: Int, library: MusicLibrary, player: AudioPlayerService,
        history: PlayHistoryStore = .shared, recorded: [RecentPlaybackItem] = RecentPlaybackStore.shared.items
    ) -> [RecentPlaybackTile] {
        let heardSongs = heard(history.entries.prefix(RecentPlaybackHistory.sectionHistoryWindow), player: player) {
            history.resolvedSong(for: $0, in: library)
        }
        let items = RecentPlaybackHistory.merging(
            recorded: recorded, heard: heardSongs, songsOnly: songsOnly, limit: RecentPlaybackHistory.limit
        )
        let playlists = Dictionary(library.playlists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return tiles(items, limit: limit, player: player, lookup: Lookup(
            song: { library.visibleSong(id: $0) },
            album: { library.visibleAlbum(id: $0) },
            artist: { library.visibleArtist(id: $0) ?? library.visibleAlbumArtist(id: $0) },
            playlist: { playlists[$0] },
            smartPlaylist: { id in library.smartPlaylists.first { $0.id == id } }
        ))
    }
}

// MARK: - 「全部」页

extension RecentPlaybackTiles {
    /// 「全部」页什么时候重读:切了类型,最近播放(明确入口、听歌记录、补认出的对应、分类)变了,曲库或歌单变了,
    /// 离线模式开关或离线状态变了。在 body 里取,登记的观察就是这些。
    struct PageKey: Equatable, Sendable {
        let songsOnly: Bool
        let recorded: [RecentPlaybackItem]
        let history: UInt64
        let resolution: Int
        let classification: Int
        let songs: MusicLibrary.VisibleSongsVersion
        /// 曲库目录的修订号(歌、成员、整份);没开目录时 nil。
        let catalog: [UInt64]?
        let isReadable: Bool
        let playlists: Int
        let isOfflineModeActive: Bool
        /// 离线模式关着时恒为 0:那时不按离线状态筛,下载完成不用重读。
        let offlineRevision: Int
    }

    static func pageKey(songsOnly: Bool, library: MusicLibrary, sourceManager: SourceManager) -> PageKey {
        let history = PlayHistoryStore.shared
        let revisions = library.catalogHost?.revisions
        let offline = sourceManager.isGlobalOfflineMode
        return PageKey(
            songsOnly: songsOnly,
            recorded: RecentPlaybackStore.shared.items,
            history: history.playCountsVersion,
            resolution: history.resolutionRevision,
            classification: history.classificationRevision,
            songs: library.visibleSongsVersion,
            catalog: revisions.map { [$0.songs, $0.membership, $0.everything] },
            isReadable: revisions?.isReadable == true,
            playlists: library.playlistCollectionRevision,
            isOfflineModeActive: offline,
            offlineRevision: offline ? sourceManager.offlineAudioSnapshotRevision : 0
        )
    }

    /// 「全部」页:听歌记录看最近 `pageHistoryWindow` 条,至多 `pageLimit` 张。歌(连同补认出的候选)、专辑、艺人、
    /// 歌单各在主线程外一次读完,主线程上只排序、对表;body 不按 id 读曲库(视图 body 同步读目录会被看门狗杀,
    /// 见 `CatalogSongsReader`)。nil:曲库目录此刻答不了。`history`、`recorded` 只有测试换。
    static func pageTiles(
        songsOnly: Bool, library: MusicLibrary, player: AudioPlayerService,
        history: PlayHistoryStore = .shared, recorded: [RecentPlaybackItem] = RecentPlaybackStore.shared.items
    ) async -> [RecentPlaybackTile]? {
        let entries = Array(history.entries.prefix(RecentPlaybackHistory.pageHistoryWindow))
        let candidates = history.resolvedHistoryCandidates
        var songIDs: [String] = []
        var seen = Set<String>()
        for entry in entries {
            if seen.insert(entry.songID).inserted { songIDs.append(entry.songID) }
            for id in candidates[entry.songID] ?? [] where seen.insert(id).inserted { songIDs.append(id) }
        }
        for item in recorded where item.kind == .song && seen.insert(item.entityID).inserted { songIDs.append(item.entityID) }
        guard let read = await library.visibleSongsOffTheMain(ids: songIDs, limit: songIDs.count) else { return nil }
        let songs = Dictionary(read.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // 同 `PlayHistoryStore.resolvedSong(for:in:)`:先认记录里的 id,再认补认出的候选。
        let heardSongs = heard(entries, player: player) { entry in
            songs[entry.songID] ?? candidates[entry.songID]?.lazy.compactMap { songs[$0] }.first
        }
        // 多排一截:明确入口记下的有可能已经换不出来(删了、停用了),截掉之后仍凑得满一页。
        let items = RecentPlaybackHistory.merging(
            recorded: recorded, heard: heardSongs, songsOnly: songsOnly,
            limit: RecentPlaybackHistory.pageLimit + RecentPlaybackHistory.limit
        )
        let albumIDs = items.filter { $0.kind == .album }.map(\.entityID)
        let artistIDs = items.filter { $0.kind == .artist }.map(\.entityID)
        guard let collections = await library.visibleCollectionsOffTheMain(albumIDs: albumIDs, artistIDs: artistIDs),
              let listed = await library.playlistsOffTheMain() else { return nil }
        let playlists = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let smartPlaylists = library.smartPlaylists
        return tiles(items, limit: RecentPlaybackHistory.pageLimit, player: player, lookup: Lookup(
            song: { songs[$0] },
            album: { collections.albums[$0] },
            artist: { collections.artists[$0] },
            playlist: { playlists[$0] },
            smartPlaylist: { id in smartPlaylists.first { $0.id == id } }
        ))
    }
}
