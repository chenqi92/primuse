#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import PrimuseKit

extension CarPlaySceneDelegate {
    var playbackSpace: ListeningSpace {
        let player = AppServices.shared.playerService
        if player.isLiveRadio { return .radio }
        return player.currentListeningSpace ?? .music
    }

    func visiblePlaybackActions() -> [CarPlayNowPlayingAction] {
        let player = AppServices.shared.playerService
        let space = playbackSpace
        return layout.visibleNowPlayingButtons(for: space, supportsPlaybackRate: offersPlaybackRateControls)
            .filter { action in
                if space == .radio && action == .voiceBoost {
                    if layout.customRadioButtons != nil { return player.canToggleCurrentRadioVoiceEnhancement }
                    return Self.shouldShowLiveRadioVoiceBoostButton(
                        minimal: layout.minimalNowPlaying, isLiveRadio: player.isLiveRadio,
                        canToggleVoiceEnhancement: player.canToggleCurrentRadioVoiceEnhancement
                    )
                }
                return true
            }
    }

    func canPerformPlaybackAction(_ action: CarPlayNowPlayingAction, song: Song) -> Bool {
        let player = AppServices.shared.playerService
        let library = AppServices.shared.musicLibrary
        switch action {
        case .restart, .restartChapter: return player.playbackCapabilities.canSeek
        case .addToPlaylist:
            return NowPlayingLibraryActions.libraryRowID(for: song, library: library) != nil
                && !CarPlayPlaylistTarget.choices(in: library).isEmpty
        case .suggestLess:
            return NowPlayingLibraryActions.libraryRowID(for: song, library: library) != nil
                || (song.sourceID == AppleMusicLibraryService.systemSourceID && AppleMusicLibraryService.isCatalogItemID(song.filePath))
        case .voiceBoost: return player.isLiveRadio ? player.canToggleCurrentRadioVoiceEnhancement : !player.isSystemMediaPlaybackActive
        case .smartSpeed: return !player.isSystemMediaPlaybackActive
        case .lastStation:
            return CarPlayListeningShortcuts.lastStation(in: AppServices.shared.radioStationsStore.stations,
                                                        excluding: player.currentRadioStation?.id) != nil
        case .favoriteStation: return player.currentRadioStation != nil
        case .skipEpisode: return player.hasNextBookItem
        case .markPlayed: return !SpokenWordStore.shared.isFinished(songID: song.id)
        case .resumeMusic: return player.carPlayMusicMemory != nil || library.musicSongCount > 0
        case .resumeBook:
            return (LibraryCountsModel.spokenWordBookCount(in: library) ?? 0) > 0 ||
                CarPlayCatalogLists.shared.spokenWordShelf(.books, in: library)?.books.isEmpty == false
        default: return true
        }
    }

    func isPlaybackActionSelected(_ action: CarPlayNowPlayingAction) -> Bool {
        let player = AppServices.shared.playerService
        let library = AppServices.shared.musicLibrary
        switch action {
        case .favoriteStation:
            guard let station = player.currentRadioStation else { return false }
            return CarPlaySettingsStore.shared.favoriteStationIDs.contains(station.id)
        case .voiceBoost: return player.currentEffectiveVoiceBoostEnabled
        case .smartSpeed: return player.currentEffectiveSmartSpeedLevel.isEnabled
        case .sleepAfterChapter:
            return player.isSleepOptionArmed(.endOfChapter) || player.sleepStopAfterSongID == player.currentSong?.id && player.currentSong != nil
        case .suggestLess:
            guard let song = player.currentSong else { return false }
            return recommendationsReduced(for: song, library: library)
        case .addToPlaylist:
            guard let id = layout.quickPlaylistID, let song = player.currentSong,
                  let row = NowPlayingLibraryActions.libraryRowID(for: song, library: library) else { return false }
            return library.contains(songID: row, inPlaylist: id)
        case .bookmark:
            guard let song = player.currentSong else { return false }
            return SpokenWordStore.shared.bookmarks(forSongID: song.id).contains { abs($0.position - player.currentTime) < 2 }
        default: return false
        }
    }

    func playbackActionTitle(_ action: CarPlayNowPlayingAction) -> String {
        if action == .suggestLess && isPlaybackActionSelected(action) { return String(localized: "carplay_restore_recommendations") }
        if action == .addToPlaylist, let id = layout.quickPlaylistID,
           let playlist = AppServices.shared.musicLibrary.playlists.first(where: { $0.id == id }) {
            return String(localized: "add_to_playlist") + " · " + playlist.name
        }
        if action == .smartSpeed {
            return String(localized: "spoken_word_smart_speed") + " · " +
                NSLocalizedString(AppServices.shared.playerService.currentEffectiveSmartSpeedLevel.titleKey, comment: "")
        }
        return NSLocalizedString(action.titleKey, comment: "")
    }

    func performListeningAction(_ action: CarPlayNowPlayingAction, song: Song) {
        let player = AppServices.shared.playerService
        switch action {
        case .resumeMusic: activateListeningSpace(.music)
        case .resumeBook: activateListeningSpace(.spokenWord)
        case .restart: player.seek(to: 0, startPlaying: player.isPlaying ? true : nil)
        case .songRadio: startSongRadio(from: song)
        case .addToPlaylist: addToQuickPlaylist(song)
        case .suggestLess:
            Task { [weak self] in
                await self?.toggleRecommendations(for: song, library: AppServices.shared.musicLibrary)
                self?.refreshNowPlayingButtons()
            }
        case .bookmark: _ = player.addSpokenWordBookmark()
        case .chapters: pushChapterList()
        case .restartChapter:
            if let index = player.currentChapterIndex { player.seekToChapter(at: index) }
            else {
                player.seek(to: 0, startPlaying: player.isPlaying ? true : nil)
                player.rememberSpokenWordPosition(force: true)
            }
        case .sleepAfterChapter:
            if isPlaybackActionSelected(action) { player.cancelSleep() }
            else if player.currentChapterIndex == nil { player.scheduleSleepAtTrackEnd() }
            else { player.scheduleSleepAtChapterEnd() }
        case .voiceBoost: player.toggleVoiceBoostForCurrentItem()
        case .smartSpeed: _ = player.cycleSmartSpeedLevelForCurrentItem()
        case .markPlayed:
            if PodcastPlaybackSong.isEpisode(song) { player.markCurrentPodcastEpisodePlayed() }
            else if player.hasNextBookItem {
                PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = song.id
                SpokenWordStore.shared.markFinished(true, songIDs: [song.id])
                player.skipToNextBookItem()
            } else {
                player.pause()
                SpokenWordStore.shared.markFinished(true, songIDs: [song.id])
            }
        case .skipEpisode: player.skipToNextBookItem()
        case .podcastShows:
            if let show = PodcastStore.shared.episode(id: song.id)?.show { pushPodcastShow(show.id) }
            else { pushPodcasts() }
        case .favoriteStation:
            if let station = player.currentRadioStation { CarPlaySettingsStore.shared.toggleFavoriteStation(station.id) }
        case .stationList: browseListeningSpace(.radio)
        case .lastStation:
            let stations = AppServices.shared.radioStationsStore.stations
            if let last = CarPlayListeningShortcuts.lastStation(in: stations, excluding: player.currentRadioStation?.id) {
                play(station: last, within: stations)
            }
        default: return
        }
        refreshNowPlayingButtons()
    }

    func recommendationsReduced(for song: Song, library: MusicLibrary) -> Bool {
        if let id = NowPlayingLibraryActions.libraryRowID(for: song, library: library), library.isDisliked(songID: id) { return true }
        return song.sourceID == AppleMusicLibraryService.systemSourceID &&
            AppServices.shared.appleMusicLibrary.dislikedCatalogIDs.contains(song.filePath)
    }

    func toggleRecommendations(for song: Song, library: MusicLibrary) async {
        let player = AppServices.shared.playerService
        guard player.currentSong?.id == song.id else { return }
        let disliked = recommendationsReduced(for: song, library: library)
        let catalog = song.sourceID == AppleMusicLibraryService.systemSourceID && AppleMusicLibraryService.isCatalogItemID(song.filePath)
        let appleMusic = AppServices.shared.appleMusicLibrary
        if let id = NowPlayingLibraryActions.libraryRowID(for: song, library: library) {
            library.setDisliked(songID: id, isDisliked: !disliked)
            if catalog { appleMusic.setCatalogDisliked(false, itemID: song.filePath) }
        } else if catalog {
            appleMusic.setCatalogDisliked(!disliked, itemID: song.filePath)
        } else { return }
        if !disliked { await player.next() }
    }

    private func addToQuickPlaylist(_ song: Song) {
        let library = AppServices.shared.musicLibrary
        let choices = CarPlayPlaylistTarget.choices(in: library)
        if let id = layout.quickPlaylistID, choices.contains(where: { $0.id == id }) {
            append(song, to: id)
            return
        }
        let items = choices.prefix(CPListTemplate.maximumItemCount).map { playlist -> CPListItem in
            let item = CPListItem(text: playlist.name, detailText: nil, image: Self.symbolImage("music.note.list"))
            let id = playlist.id
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.append(song, to: id)
                    self?.interfaceController?.popTemplate(animated: true, completion: nil)
                    completion()
                }
            }
            return item
        }
        safePush(CPListTemplate(title: String(localized: "add_to_playlist"), sections: [CPListSection(items: items)]), label: "Playlist")
    }

    private func append(_ song: Song, to id: String) {
        let library = AppServices.shared.musicLibrary
        guard AppServices.shared.playerService.currentSong?.id == song.id,
              CarPlayPlaylistTarget.choices(in: library).contains(where: { $0.id == id }),
              let row = NowPlayingLibraryActions.libraryRowID(for: song, library: library),
              !library.contains(songID: row, inPlaylist: id) else { return }
        library.add(songID: row, toPlaylist: id)
    }

    private func pushChapterList() {
        let player = AppServices.shared.playerService
        let rows = player.spokenWordContentsRows(live: true)
        guard !rows.isEmpty else { return }
        let template = CPListTemplate(title: String(localized: "chapters_title"), sections: [])
        let current = rows.firstIndex { if case .current = $0.state { return true }; return false } ?? 0
        let size = max(1, CPListTemplate.maximumItemCount - 2)
        fillChapters(template, rows: rows, start: current / size * size, size: size, bookID: player.currentBookID)
        safePush(template, label: "Chapters")
    }

    /// 车上的目录没有序号列:章节名里拿掉的序号写回来,和车机「正在播放」、手机锁屏写的是同一行。
    static func chapterItem(_ row: SpokenWordContentsRow) -> CPListItem {
        let item = CPListItem(text: row.line, detailText: row.duration.map { ChapterTimeFormatter.string(from: $0) })
        if case .current = row.state { item.isPlaying = true }
        return item
    }

    private func fillChapters(_ template: CPListTemplate, rows: [SpokenWordContentsRow], start: Int, size: Int, bookID: String?) {
        func page(_ offset: Int) -> CPListItem {
            let lower = start + offset
            let title = "\((lower + 1).formatted())–\(min(rows.count, lower + size).formatted())"
            let item = CPListItem(text: title, detailText: nil, image: Self.symbolImage(offset < 0 ? "chevron.up" : "chevron.down"))
            item.handler = { [weak self, weak template] _, completion in
                Task { @MainActor in
                    if let template { self?.fillChapters(template, rows: rows, start: lower, size: size, bookID: bookID) }
                    completion()
                }
            }
            return item
        }
        var items: [CPListItem] = start > 0 ? [page(-size)] : []
        for row in rows.dropFirst(start).prefix(size) {
            let item = Self.chapterItem(row)
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    let player = AppServices.shared.playerService
                    if player.currentItemIsAudiobook, player.currentBookID == bookID {
                        player.openSpokenWordContentsRow(row)
                        self?.pushNowPlayingIfNeeded()
                    }
                    completion()
                }
            }
            items.append(item)
        }
        if start + size < rows.count { items.append(page(size)) }
        template.updateSections([CPListSection(items: items)])
    }
}
#endif
