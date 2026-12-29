#if os(iOS)
import Foundation
import PrimuseKit

extension ListeningSpace {
    var carPlayTransportContent: NowPlayingSkipControlsPolicy.Content {
        switch self {
        case .music: .music
        case .spokenWord: .audiobook
        case .radio: .liveRadio
        case .podcast: .podcast
        case .ambient: .other
        }
    }
}

@MainActor
enum CarPlayPlaylistTarget {
    static func choices(in library: MusicLibrary) -> [Playlist] {
        library.playlists.filter { $0.allowsManualSongMembership && $0.id != MusicLibrary.dislikedSongsPlaylistID }
    }
}

extension AudioPlayerService {
    /// 单独点播的一首歌不能顶掉手机保存的整张歌单，车机往返时仍要能接着听这首。
    func rememberSingleSongForCarPlay() {
        guard !remembersMusicQueue, !isInstallingMedleyQueue, currentListeningSpace == .music,
              let song = currentSong, library?.visibleSong(id: song.id)?.isPlayable == true else { return }
        let time = isPlaying ? interpolatedTime() : currentTime
        let snapshot = PlaybackSessionSnapshot(
            queueSongIDs: [song.id], currentSongID: song.id, currentIndex: 0, currentTime: max(0, time.isFinite ? time : 0),
            duration: song.duration, wasPlaying: false, shuffleEnabled: false, shuffledIndices: [],
            shufflePosition: 0, repeatMode: repeatMode, isAtTrackEnd: isAtTrackEnd, remembersMusicQueue: false
        )
        musicSessionMemoryStore.saveCarPlaySingle(.init(snapshot: snapshot, title: song.title,
            subtitle: song.artistName, coverRef: song.coverArtFileName, songID: song.id, sourceID: song.sourceID, savedAt: Date()))
    }

    var carPlayMusicMemory: MusicSessionMemoryStore.Memory? {
        if let single = musicSessionMemoryStore.carPlaySingle, let song = library?.visibleSong(id: single.songID),
           song.isPlayable, listeningSpace(of: song) == .music { return single }
        return hasPlayableRememberedMusicSession ? musicSessionMemoryStore.memory : nil
    }

    func resumeCarPlayMusic(startPlayback: Bool = true) async -> Bool {
        guard let saved = carPlayMusicMemory else { return false }
        if saved.snapshot.remembersMusicQueue == false {
            return await restoreMusicQueueMemory(saved, startPlayback: startPlayback, preservingSavedQueue: true)
        }
        return await resumeMusicSession(startPlayback: startPlayback)
    }
}

/// 入口只保存内容类型。点击时重新取进度和音源状态，避免恢复车机上一次绘制时的旧队列。
@MainActor
enum CarPlayListeningShortcuts {
    enum Destination {
        case current
        case music
        case shelf(String, podcast: Bool)
        case podcastQueue
        case episode(PodcastEpisode)
        case station(RadioStation)
        case browse
    }

    struct Entry {
        let space: ListeningSpace
        let destination: Destination
        var detail: String? = nil
        var playing = false
        var artwork: CarPlayContentArtwork? = nil

        var item: CarPlayHomeItem {
            let title: String
            if case .browse = destination {
                title = space.title
            } else {
                switch space {
                case .music: title = String(localized: "carplay_resume_music")
                case .spokenWord: title = String(localized: "intent_continue_book_title")
                case .podcast: title = String(localized: "carplay_resume_podcast")
                case .radio: title = String(localized: "carplay_resume_radio")
                case .ambient: title = space.title
                }
            }
            return CarPlayHomeItem(id: "resume." + space.rawValue, title: title, subtitle: detail,
                                   symbol: space.systemImage, artwork: artwork, playing: playing, target: .listeningSpace(space))
        }
    }

    static func items(_ configuration: CarPlayLayoutConfiguration, resolve: (ListeningSpace) -> Entry?) -> [CarPlayHomeItem] {
        guard configuration.blocks.contains(where: { $0.kind == .shortcuts && $0.isVisible }) else { return [] }
        return configuration.shortcutOrder.compactMap { space in
            configuration.hiddenShortcutSpaces.contains(space) ? nil : resolve(space)?.item
        }
    }

    static func items(_ configuration: CarPlayLayoutConfiguration) -> [CarPlayHomeItem] {
        items(configuration, resolve: entry)
    }

    static func entry(_ space: ListeningSpace) -> Entry? {
        entry(space, library: AppServices.shared.musicLibrary, player: AppServices.shared.playerService, lists: .shared)
    }

    static func entry(_ space: ListeningSpace, library: MusicLibrary, player: AudioPlayerService,
                      lists: CarPlayCatalogLists) -> Entry? {
        if player.currentListeningSpace == space, let song = player.currentSong {
            let detail: String?
            let artwork: CarPlayContentArtwork?
            switch space {
            case .radio:
                detail = player.currentRadioStation?.name
                artwork = player.currentRadioStation.flatMap(CarPlayContentArtwork.stationLogo)
            case .spokenWord:
                let names = player.spokenWordNames
                detail = summary(names?.title, names?.part)
                // 与车机书架一样取整本书的首章，换章时保留同一张书封。
                if let first = player.currentSpokenWordBook?.items.first, first.id != song.id {
                    artwork = .songReference(id: first.id, coverRef: nil)
                } else {
                    artwork = .song(song)
                }
            case .podcast:
                let text = player.nowPlayingItemText
                detail = summary(text.title, text.subtitle)
                artwork = .song(song)
            default:
                detail = summary(song.title, song.artistName)
                artwork = .song(song)
            }
            return Entry(space: space, destination: .current, detail: detail, playing: player.isPlaying, artwork: artwork)
        }
        switch space {
        case .music:
            if let saved = player.carPlayMusicMemory {
                return Entry(space: space, destination: .music, detail: summary(saved.title, saved.subtitle),
                             artwork: .songReference(id: saved.songID, coverRef: saved.coverRef))
            }
            guard library.musicSongCount > 0 else { return nil }
        case .spokenWord:
            let shelf = lists.spokenWordShelf(.books, in: library)
            if let book = latestBook(shelf) {
                let cover = shelf?.coverSongsByBookID[book.id].map(CarPlayContentArtwork.song)
                    ?? book.items.first.map { .songReference(id: $0.id, coverRef: nil) }
                return Entry(space: space, destination: .shelf(book.id, podcast: false),
                             detail: summary(SpokenWordBookSupport.title(of: book), SpokenWordBookSupport.chapterPosition(book)),
                             artwork: cover)
            }
            guard shelf?.books.isEmpty == false || (LibraryCountsModel.spokenWordBookCount(in: library) ?? 0) > 0 else { return nil }
        case .podcast:
            let podcasts = PodcastStore.shared
            let shelf = lists.spokenWordShelf(.localPodcasts, in: library)
            let local = latestBook(shelf)
            let feed = podcasts.mostRecentInProgress
            if let saved = player.rememberedPodcastQueueSummary,
               let date = PodcastQueueMemoryStore.shared.memory?.savedAt,
               date.timeIntervalSinceReferenceDate >= (feed?.updatedAt ?? .distantPast).timeIntervalSinceReferenceDate,
               date.timeIntervalSinceReferenceDate >= (local?.lastListenedAt ?? .distantPast).timeIntervalSinceReferenceDate,
               let lead = podcasts.episode(id: saved.lead.id).map({ PodcastPlaybackSong.song(for: $0.episode, show: $0.show) })
                   ?? library.visibleSong(id: saved.lead.id) {
                return Entry(space: space, destination: .podcastQueue, detail: summary(saved.lead.title, saved.lead.subtitle),
                             artwork: .song(lead))
            }
            if let feed, feed.updatedAt.timeIntervalSinceReferenceDate >= (local?.lastListenedAt ?? .distantPast).timeIntervalSinceReferenceDate {
                return episodeEntry(feed.episode, show: feed.show)
            }
            if let local {
                return Entry(space: space, destination: .shelf(local.id, podcast: true),
                             detail: summary(local.resumeItem?.title, local.title),
                             artwork: local.resumeItemID.map { .songReference(id: $0, coverRef: nil) })
            }
            guard !podcasts.shows.isEmpty || shelf?.books.isEmpty == false || LibraryCountsModel.hasLocalPodcastEpisodes(in: library) else { return nil }
        case .radio:
            let stations = AppServices.shared.radioStationsStore.stations
            if let station = lastStation(in: stations) {
                return Entry(space: space, destination: .station(station), detail: station.name,
                             artwork: .stationLogo(station))
            }
            guard !stations.isEmpty else { return nil }
        case .ambient: return nil
        }
        return Entry(space: space, destination: .browse)
    }

    static func episodeEntry(_ episode: PodcastEpisode, show: PodcastShow) -> Entry {
        Entry(space: .podcast, destination: .episode(episode), detail: summary(episode.title, show.title),
              artwork: .song(PodcastPlaybackSong.song(for: episode, show: show)))
    }

    static func lastStation(in stations: [RadioStation], excluding id: String? = nil) -> RadioStation? {
        stations.lazy.filter { $0.id != id && $0.lastPlayedAt != nil }.max {
            ($0.lastPlayedAt ?? .distantPast) < ($1.lastPlayedAt ?? .distantPast)
        }
    }

    private static func latestBook(_ shelf: CarPlaySpokenWordShelf?) -> SpokenWordBook? {
        shelf?.books.lazy.filter { $0.canContinue }.max {
            ($0.lastListenedAt ?? .distantPast) < ($1.lastListenedAt ?? .distantPast)
        }
    }

    private static func summary(_ first: String?, _ second: String?) -> String {
        [first, second == first ? nil : second].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
#endif
