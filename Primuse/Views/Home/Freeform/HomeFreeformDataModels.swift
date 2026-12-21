#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit
import SwiftUI

enum HomeFreeformText {
    static func string(_ key: String) -> String {
        HomeDiscoveryText.string(key)
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: string(key), arguments: arguments)
    }

    static func presetTitle(_ preset: HomeFreeformPreset) -> String {
        string(preset.titleKey)
    }
}

extension Color {
    init?(freeformHex raw: String?) {
        guard let raw else { return nil }
        let cleaned = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

/// 内置动态区块的「查看全部」跳转目标(跨 iOS 与 macOS 通用)。
enum HomeFreeformBuiltinDestination: String, Hashable, Identifiable, Sendable {
    case recentlyAddedAlbums
    case recentlyAddedSongs
    case recentlyPlayed
    case playlists
    case quickAccess
    case musicVideos
    case radio
    case audiobooks
    case podcasts

    var id: String { rawValue }
}

/// 首页导航栈上的自由区块跳转路由。
enum HomeFreeformNavigationRoute: Hashable, Identifiable {
    case slice(HomeFreeformSliceDestination)
    case album(Album)
    case artist(Artist)
    case playlist(Playlist)
    case smartPlaylist(SmartPlaylist)
    case builtin(HomeFreeformBuiltinDestination)

    var id: String {
        switch self {
        case .slice(let d): "slice:\(d.id)"
        case .album(let a): "album:\(a.id)"
        case .artist(let a): "artist:\(a.id)"
        case .playlist(let p): "playlist:\(p.id)"
        case .smartPlaylist(let s): "smart:\(s.id)"
        case .builtin(let b): "builtin:\(b.rawValue)"
        }
    }
}

/// 自由区块点击「查看全部」或分类磁贴时打开的切片目标。
enum HomeFreeformSliceDestination: Hashable, Identifiable {
    case ruleSlice(
        title: String,
        group: SmartPlaylistRuleGroup,
        sortOrder: HomeFreeformSortOrder,
        granularity: HomeFreeformContentGranularity,
        tintHex: String?
    )
    case genreSlice(
        genreID: String,
        genreName: String,
        sortOrder: HomeFreeformSortOrder,
        granularity: HomeFreeformContentGranularity
    )
    case folderSlice(
        encodedFolderID: String,
        folderTitle: String,
        sortOrder: HomeFreeformSortOrder,
        granularity: HomeFreeformContentGranularity
    )
    case artistSlice(
        artistID: String,
        artistName: String,
        sortOrder: HomeFreeformSortOrder,
        granularity: HomeFreeformContentGranularity
    )
    case blockAll(HomeFreeformBlock)

    var id: String {
        switch self {
        case .ruleSlice(let title, let group, let sort, let granularity, _):
            return "rule:\(title):\(group.id):\(sort.rawValue):\(granularity.rawValue)"
        case .genreSlice(let id, _, let sort, let granularity):
            return "genre:\(id):\(sort.rawValue):\(granularity.rawValue)"
        case .folderSlice(let id, _, let sort, let granularity):
            return "folder:\(id):\(sort.rawValue):\(granularity.rawValue)"
        case .artistSlice(let id, _, let sort, let granularity):
            return "artist:\(id):\(sort.rawValue):\(granularity.rawValue)"
        case .blockAll(let block):
            return "block:\(block.id)"
        }
    }

    var displayTitle: String {
        switch self {
        case .ruleSlice(let title, _, _, _, _): title
        case .genreSlice(_, let genreName, _, _): genreName
        case .folderSlice(_, let folderTitle, _, _): folderTitle
        case .artistSlice(_, let artistName, _, _): artistName
        case .blockAll(let block): HomeFreeformDataResolver.defaultTitle(for: block)
        }
    }
}

/// 自由首页 8 种展示组件统一消费的卡片/行数据项。
struct HomeFreeformCardItem: Identifiable {
    enum Payload {
        case song(Song)
        case album(Album)
        case artist(Artist)
        case playlist(Playlist, songCount: Int)
        case smartPlaylist(SmartPlaylist, songCount: Int)
        case radio(RadioStation)
        case audiobook(bookID: String, title: String)
        case podcastShow(showID: String, title: String, artworkURL: URL?)
        case listeningIntent(ListeningIntent)
        case slice(HomeFreeformSliceDestination, songIDs: [String]) // crash-pattern: allow song-id-collection-property bounded up to 300 playable preview song IDs for a freeform slice tile
    }

    let id: String
    let title: String
    let subtitle: String
    let badge: String?
    let tintHex: String?
    let symbolName: String
    // crash-pattern: allow library-array-property bounded up to 4 representative songs used solely to render tile/collage cover art
    let coverSongs: [Song]
    var remoteArtworkURL: URL? = nil
    let payload: Payload
}

/// 单个自由区块在后台求值完成后的有界展示快照。
struct HomeFreeformResolvedBlock {
    let headerTitle: String
    let headerSubtitle: String
    let iconName: String
    let tintHex: String?
    let items: [HomeFreeformCardItem]
    // crash-pattern: allow song-id-collection-property bounded up to 300 playable song IDs for one-tap block playback
    let playableSongIDs: [String]
    let totalCount: Int
    let builtinDestination: HomeFreeformBuiltinDestination?
    let viewAllSlice: HomeFreeformSliceDestination?
}

/// iOS 与 macOS 首页快照向自由区块解析器提供的轻量输入上下文。
struct HomeFreeformSnapshotContext {
    struct AlbumTile {
        let album: Album
        let artworkSong: Song?
    }

    struct PlaylistTile: Hashable {
        let playlist: Playlist
        let songCount: Int
    }

    enum QuickEntry {
        case liked(Playlist)
        case album(Album)
        case artist(Artist)
        case playlist(PlaylistTile)
        case book(id: String)

        var id: String {
            switch self {
            case .liked: "playlist:\(MusicLibrary.likedSongsPlaylistID)"
            case .album(let album): "album:\(album.id)"
            case .artist(let artist): "artist:\(artist.id)"
            case .playlist(let tile): "playlist:\(tile.playlist.id)"
            case .book(let id): "book:\(id)"
            }
        }
    }

    var forYouResults: [MusicDiscoveryResult] = []
    // crash-pattern: allow library-array-property bounded top 30 recently played songs passed from Home snapshot
    var recentSongs: [Song] = []
    var recentlyAddedAlbums: [AlbumTile] = []
    // crash-pattern: allow library-array-property bounded top 60 recently added songs passed from Home snapshot
    var recentlyAddedSongs: [Song] = []
    var topArtists: [Artist] = []
    var playlists: [PlaylistTile] = []
    var quickEntries: [QuickEntry] = []

    init() {}

    #if os(iOS)
    /// 首页可能还保留着上次的快照，隐藏后不能等下次快照刷新才撤下卡片。
    @MainActor var visiblePlaylistTiles: [PlaylistTile] {
        playlists.filter {
            let id = $0.playlist.id
            return id != MusicLibrary.likedSongsPlaylistID
                && !PlaylistHiddenState.shared.isHidden(PlaylistGrouping.reference(id: id))
        }
    }

    init(iosSnapshot: HomeView.HomeSnapshot) {
        self.forYouResults = iosSnapshot.forYouResults
        self.recentSongs = iosSnapshot.recentSongs
        self.recentlyAddedAlbums = iosSnapshot.recentlyAddedAlbums.map {
            AlbumTile(album: $0.album, artworkSong: $0.artworkSong)
        }
        self.recentlyAddedSongs = iosSnapshot.recentlyAddedSongs
        self.topArtists = iosSnapshot.topArtists
        self.playlists = iosSnapshot.playlists.map {
            PlaylistTile(playlist: $0.playlist, songCount: $0.songCount)
        }
        self.quickEntries = iosSnapshot.quickItems.map { item in
            switch item {
            case .liked(let liked): .liked(liked)
            case .album(let album): .album(album)
            case .artist(let artist): .artist(artist)
            case .playlist(let tile): .playlist(PlaylistTile(playlist: tile.playlist, songCount: tile.songCount))
            case .book(let id): .book(id: id)
            }
        }
    }
    #endif

    #if os(macOS)
    init(macSnapshot: MacHomeDashboardSnapshot) {
        self.forYouResults = macSnapshot.recommendationResults
        self.recentlyAddedAlbums = macSnapshot.recentlyAddedAlbums.map {
            AlbumTile(album: $0, artworkSong: nil)
        }
        self.topArtists = macSnapshot.artists
    }
    #endif
}

@MainActor
enum HomeFreeformPlaybackCoordinator {
    static func playSongIDs(
        _ ids: [String],
        startingWith chosenSong: Song? = nil,
        shuffled: Bool = false,
        player: AudioPlayerService
    ) {
        guard !ids.isEmpty else { return }
        if let chosenSong, !shuffled, let index = ids.firstIndex(of: chosenSong.id) {
            player.shuffleEnabled = false
            SiriMediaInteractionDonor.donate(song: chosenSong)
            Task {
                await player.play(
                    queueIDs: ids,
                    startingAt: index,
                    order: .rotatedToStart,
                    playableOnly: false
                )
            }
            return
        }
        player.shuffleEnabled = shuffled
        if let chosenSong {
            SiriMediaInteractionDonor.donate(song: chosenSong)
        }
        Task {
            await player.play(queueIDs: ids, order: shuffled ? .shuffled : .asGiven)
        }
    }

    static func playItem(
        _ item: HomeFreeformCardItem,
        within blockPlayableIDs: [String],
        shuffled: Bool = false,
        library: MusicLibrary,
        player: AudioPlayerService,
        radioStore: RadioStationsStore
    ) {
        switch item.payload {
        case .song(let song):
            let queue = blockPlayableIDs.isEmpty ? [song.id] : blockPlayableIDs
            playSongIDs(queue, startingWith: song, shuffled: shuffled, player: player)

        case .slice(_, let songIDs):
            playSongIDs(songIDs, shuffled: shuffled, player: player)

        case .album(let album):
            Task {
                guard let reader = PlaybackCatalogAccess.reader(for: library),
                      let ids = try? await reader.read({ catalog -> [String] in
                          let rows = try catalog.albumSongRowList(albumID: album.id).rowids
                          return try catalog.songs(rowids: rows).map(\.id)
                      }), !ids.isEmpty else { return }
                playSongIDs(ids, shuffled: shuffled, player: player)
            }

        case .artist(let artist):
            Task {
                guard let reader = PlaybackCatalogAccess.reader(for: library),
                      let ids = try? await reader.read({ catalog -> [String] in
                          let rows = try catalog.artistSongRowList(artistID: artist.id).rowids
                          return try catalog.songs(rowids: Array(rows.prefix(300))).map(\.id)
                      }), !ids.isEmpty else { return }
                playSongIDs(ids, shuffled: shuffled, player: player)
            }

        case .playlist(let playlist, _):
            let removed = library.locallyRemovedMirrorSongs(in: playlist.id)
            let ids = library.songIDs(forPlaylist: playlist.id).filter { !removed.contains($0) }
            playSongIDs(ids, shuffled: shuffled, player: player)

        case .smartPlaylist(let smart, _):
            Task {
                let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
                playSongIDs(ids, shuffled: shuffled, player: player)
            }

        case .listeningIntent(let intent):
            Task {
                await ListeningIntentService.shared.play(intent, player: player, library: library)
            }

        case .radio(let station):
            if player.currentRadioStation?.id == station.id, player.isPlaying || player.isLoading {
                player.pause()
            } else {
                SiriMediaInteractionDonor.donate(station: station)
                let stations = radioStore.stations
                Task { _ = await player.play(station: station, within: stations) }
            }

        case .audiobook(let bookID, _):
            Task {
                guard let reader = PlaybackCatalogAccess.reader(for: library),
                      let ids = try? await reader.read({ catalog -> [String] in
                          let rows = try catalog.bookRowList(bookID: bookID).rowids
                          return try catalog.songs(rowids: rows).map(\.id)
                      }), !ids.isEmpty else { return }
                playSongIDs(ids, shuffled: false, player: player)
            }

        case .podcastShow(let showID, _, _):
            let episodes = PodcastStore.shared.episodes(forShowID: showID)
            if let latest = episodes.first {
                PodcastPlaybackLauncher.play(latest, continuing: Array(episodes.dropFirst()), player: player) { _ in }
            }
        }
    }
}
#endif
