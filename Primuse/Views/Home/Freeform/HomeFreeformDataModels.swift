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
    case topArtists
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

    /// 首页预设和手选歌单的标题都可以改名。只认完整的「我喜欢」，不把带其他筛选条件的分类算进来。
    @MainActor var isLikedSongs: Bool {
        switch self {
        case .ruleSlice(_, let group, _, _, _):
            guard !group.isExcluded, group.subgroups.isEmpty, group.rules.count == 1,
                  let rule = group.rules.first, rule.field == .isFavorite else { return false }
            switch rule.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return rule.op == .equals
            case "false", "0", "no": return rule.op == .notEquals
            default: return false
            }
        case .blockAll(let block):
            guard case .playlist(let id, _) = block.source else { return false }
            return id == MusicLibrary.likedSongsPlaylistID
        default:
            return false
        }
    }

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

/// 打开一次区块面板:改的是哪一套方案、哪一块,`block` 为空是新增一块。
/// 面板开着的时候正在用的方案可能被别的设备换掉,存的时候按这里记的编号找,不写进别的方案。
struct HomeBlockSheetRequest: Identifiable {
    let id = UUID()
    let schemeID: String
    let block: HomeFreeformBlock?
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
        /// 资料库里的播客节目(自己的文件、Audiobookshelf 这类媒体服务的播客库)。
        case libraryPodcastShow(showID: String)
        case listeningIntent(ListeningIntent)
        case slice(HomeFreeformSliceDestination, songIDs: [String]) // crash-pattern: allow song-id-collection-property bounded up to 300 playable preview song IDs for a freeform slice tile
    }

    var id: String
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
///
/// 卡片的编号在这里错开:老歌单里可能存着重复的歌,精选组里同一张专辑也能放两遍,
/// 两张卡片编号一样时横滑和网格会把它们当成一张,留下空格子。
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

    init(
        headerTitle: String, headerSubtitle: String, iconName: String, tintHex: String?,
        items: [HomeFreeformCardItem], playableSongIDs: [String], totalCount: Int,
        builtinDestination: HomeFreeformBuiltinDestination?, viewAllSlice: HomeFreeformSliceDestination?
    ) {
        self.headerTitle = headerTitle
        self.headerSubtitle = headerSubtitle
        self.iconName = iconName
        self.tintHex = tintHex
        self.items = StoredItemIdentity.distinct(items, by: \.id)
        self.playableSongIDs = playableSongIDs
        self.totalCount = totalCount
        self.builtinDestination = builtinDestination
        self.viewAllSlice = viewAllSlice
    }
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
    var topArtistsAreRanked = true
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
        self.topArtistsAreRanked = false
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

        case .slice(let destination, let songIDs):
            playTrackableSongIDs(songIDs, containerID: sliceResumeID(destination), shuffled: shuffled, player: player)

        case .album(let album):
            let containerID = "\(PlaylistResumeTracking.freeformContainerPrefix)album:\(album.id)"
            Task {
                guard let reader = PlaybackCatalogAccess.reader(for: library),
                      let ids = try? await reader.read({ catalog -> [String] in
                          let rows = try catalog.albumSongRowList(albumID: album.id).rowids
                          return try catalog.songs(rowids: rows).map(\.id)
                      }), !ids.isEmpty else { return }
                playTrackableSongIDs(ids, containerID: containerID, shuffled: shuffled, player: player)
            }

        case .artist(let artist):
            let containerID = "\(PlaylistResumeTracking.freeformContainerPrefix)artist:\(artist.id)"
            Task {
                guard let reader = PlaybackCatalogAccess.reader(for: library),
                      let ids = try? await reader.read({ catalog -> [String] in
                          let rows = try catalog.artistSongRowList(artistID: artist.id).rowids
                          return try catalog.songs(rowids: Array(rows.prefix(300))).map(\.id)
                      }), !ids.isEmpty else { return }
                playTrackableSongIDs(ids, containerID: containerID, shuffled: shuffled, player: player)
            }

        case .playlist(let playlist, _):
            let removed = library.locallyRemovedMirrorSongs(in: playlist.id)
            let ids = library.songIDs(forPlaylist: playlist.id).filter { !removed.contains($0) }
            playTrackableSongIDs(ids, containerID: playlist.id, shuffled: shuffled, player: player)

        case .smartPlaylist(let smart, _):
            Task {
                let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
                playTrackableSongIDs(ids, containerID: smart.id, shuffled: shuffled, player: player)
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

        case .libraryPodcastShow(let showID):
            // 和节目页的「播放」同一个起点与顺序;读这档节目的期间又点了别的就不抢。
            let request = player.queueRequestToken
            Task {
                let found = await SpokenWordCatalogShelf.resolveBookSongs(id: showID, preferred: .localPodcasts, in: library)
                guard let found, request == player.queueRequestToken else { return }
                let queue = LocalPodcastPlayback.queue(
                    for: found.book, songs: found.songs, settings: LocalPodcastShowSettingsStore.shared.settings(for: showID)
                )
                if !queue.isEmpty { await player.play(queue: queue, startingAt: 0) }
            }
        }
    }
}

// MARK: - 「播客」区块

extension HomeFreeformDataResolver {
    /// 「播客」区块的卡片:订阅的节目在前(先后同订阅列表),资料库里的节目按最新一集接在后面,一共至多 `limit` 张。
    static func podcastItems(
        subscribed: [PodcastShow], library shows: [HomeLibraryPodcastShow], limit: Int, tintHex: String?
    ) -> [HomeFreeformCardItem] {
        let counts = HomePodcastShelfPolicy.split(subscribed: subscribed.count, library: shows.count, limit: limit)
        let fallbackSubtitle = String(localized: "listening_space_podcast")
        let subscribedItems = subscribed.prefix(counts.subscribed).map { show -> HomeFreeformCardItem in
            HomeFreeformCardItem(
                id: "podcast:\(show.id)", title: show.title, subtitle: show.author ?? fallbackSubtitle,
                badge: nil, tintHex: tintHex, symbolName: "antenna.radiowaves.left.and.right",
                coverSongs: [], remoteArtworkURL: show.artworkURL,
                payload: .podcastShow(showID: show.id, title: show.title, artworkURL: show.artworkURL)
            )
        }
        let libraryItems = shows.prefix(counts.library).map { show -> HomeFreeformCardItem in
            let author = show.newestEpisode.albumArtistName ?? show.newestEpisode.artistName
            return HomeFreeformCardItem(
                id: "libraryPodcast:\(show.id)", title: show.title, subtitle: author ?? fallbackSubtitle,
                badge: nil, tintHex: tintHex, symbolName: "antenna.radiowaves.left.and.right",
                coverSongs: [show.newestEpisode],
                payload: .libraryPodcastShow(showID: show.id)
            )
        }
        return subscribedItems + libraryItems
    }

    /// 「播客」区块另外要跟着变的:订阅是启动后才从盘上读进来的,资料库节目在后台读好才有。
    /// 视图求值时调,登记对两者的观察;别的区块不算,免得跟着曲库重画。
    static func podcastRevision(for block: HomeFreeformBlock, library: MusicLibrary) -> String {
        guard block.source == .dynamicFeed(.podcasts) else { return "" }
        let model = HomeLibraryPodcastShows.shared(for: library)
        model.follow()
        return "\(PodcastStore.shared.isLoaded):\(PodcastStore.shared.shows.hashValue):\(model.generation)"
    }
}
#endif
