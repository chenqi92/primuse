#if os(iOS)
import SwiftUI
import AVKit
import PrimuseKit

struct FloatingLyricsRootModifier: ViewModifier {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PlayerAppearancePreferences.miniPlayerLyricsKey) private var miniLyrics = false
    @State private var consumerID = UUID()
    @State private var pictureInPicture = LyricsPictureInPicture.shared

    func body(content: Content) -> some View {
        content
            .onAppear { updateDemand() }
            .onChange(of: miniLyrics) { _, _ in updateDemand() }
            .onChange(of: scenePhase) { _, _ in updateDemand() }
            .onDisappear { FloatingLyricsService.shared.setConsumer(consumerID, active: false, player: player) }
            .sheet(isPresented: $pictureInPicture.showsPreview) {
                LyricsPictureInPictureSheet().environment(player)
            }
    }

    private func updateDemand() {
        FloatingLyricsService.shared.setConsumer(consumerID, active: miniLyrics && scenePhase == .active, player: player)
    }
}

struct MiniPlayerLyricsToggles: View {
    let inMenu: Bool
    var includesLyrics = true
    var includesArtistInGaps = true
    @AppStorage(PlayerAppearancePreferences.miniPlayerLyricsKey) private var enabled = false
    @AppStorage(PlayerAppearancePreferences.miniPlayerArtistInGapsKey) private var showsArtistInGaps = false

    private struct Shown: Equatable {
        let showsLyrics: Bool
        let enabled: Bool
        let showsArtistRow: Bool
        let showsArtistInGaps: Bool
    }

    var body: some View {
        if inMenu {
            let showsArtistRow = includesArtistInGaps && enabled
            StableMenuContent(Shown(
                showsLyrics: includesLyrics,
                enabled: includesLyrics ? enabled : false,
                showsArtistRow: showsArtistRow,
                showsArtistInGaps: showsArtistRow ? showsArtistInGaps : false
            )) { shown in
                if shown.showsLyrics { lyricsToggle }
                if shown.showsArtistRow { artistInGapsToggle }
            }
        } else {
            lyricsToggle.settingsAnchor("player.miniPlayerLyrics")
            if enabled { artistInGapsToggle }
            MiniPlayerProgressStyleToggle()
        }
    }

    private var lyricsToggle: some View {
        Toggle(isOn: $enabled) {
            Label("mini_player_show_lyrics", systemImage: "captions.bubble")
        }
        .accessibilityIdentifier("miniPlayerLyricsToggle")
    }

    private var artistInGapsToggle: some View {
        Toggle(isOn: $showsArtistInGaps) {
            Label("mini_player_show_artist_in_gaps", systemImage: "person")
        }
        .accessibilityIdentifier("miniPlayerArtistInGapsToggle")
    }
}

struct FloatingLyricsMenuItems: View {
    var item: NowPlayingMenuItem? = nil
    @Environment(AudioPlayerService.self) private var player
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var controlsStorage = ""

    private func shows(_ option: NowPlayingMenuItem) -> Bool {
        (item == nil || item == option) && NowPlayingControlLayoutCache.layout(for: controlsStorage).showsMenuItem(option)
    }

    private struct Shown: Equatable {
        let miniPlayerLyrics: Bool
        let miniPlayerArtistInGaps: Bool
        let floatingLyrics: Bool
    }

    private var shown: Shown {
        let isMusic = player.hasCurrentSong && !player.currentItemIsSpokenWord && !player.isLiveRadio
        return Shown(
            miniPlayerLyrics: isMusic && shows(.miniPlayerLyrics),
            miniPlayerArtistInGaps: isMusic && shows(.miniPlayerArtistInGaps),
            floatingLyrics: isMusic && shows(.floatingLyrics) && LyricsPictureInPicture.isSupported
                && !player.isMusicVideoPlaybackActive
        )
    }

    var body: some View {
        StableMenuContent(shown) { shown in
            if shown.miniPlayerLyrics || shown.miniPlayerArtistInGaps {
                MiniPlayerLyricsToggles(
                    inMenu: true,
                    includesLyrics: shown.miniPlayerLyrics,
                    includesArtistInGaps: shown.miniPlayerArtistInGaps
                )
            }
            if shown.floatingLyrics {
                Button { LyricsPictureInPicture.shared.showsPreview = true } label: {
                    Label("lyrics_pip_title", systemImage: "pip")
                }
                .accessibilityIdentifier("lyricsPictureInPicture")
            }
        }
    }
}

/// 迷你条的长按菜单。单独一个视图:菜单弹出时才读喜欢状态、找专辑和艺人,
/// 迷你条平时跟着播放器刷新不用顺带算这些。
///
/// 后台每写回一首别的歌,能不能标「不喜欢」、专辑和艺人都要重查一遍:先算成 `Shown`,显示的没变,
/// 开着的菜单就不重建(见 `StableMenuContent`)。要用的歌、专辑、艺人点下去再取。
struct MiniPlayerMenuItems: View {
    let libraryActions: NowPlayingLibraryActions
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(\.openLibraryDestination) private var openLibraryDestination
    @Environment(\.presentSleepTimer) private var presentSleepTimer

    private struct Shown: Equatable {
        struct SleepChoice: Equatable {
            let option: SleepTimerOption
            let title: String
            let isArmed: Bool
        }

        var songID: String?
        var isLiveRadio = false
        var isLiked = false
        var isSavingLike = false
        /// 标没标「不喜欢」;不给这一项时为 nil。
        var isDisliked: Bool?
        var offersLibraryLinks = false
        var albumID: String?
        var artistID: String?
        var sleepChoices: [SleepChoice] = []
        var sleepSummary: String?
        var isSleepTimerActive = false
    }

    private var shown: Shown {
        guard let song = player.currentSong else { return Shown() }
        let offersLinks = openLibraryDestination != nil && !player.currentItemIsSpokenWord && !player.isLiveRadio
        // 和播放页的睡眠定时同一组选项:电台只有分钟数,有声多出本章、本集、整本。
        let sleepOptions = SleepTimerOptionPolicy.options(
            for: player.currentListeningSpace ?? .music, hasChapters: player.hasChapters
        )
        let sleepChoices = sleepOptions.map {
            Shown.SleepChoice(option: $0, title: sleepOptionTitle($0), isArmed: player.isSleepOptionArmed($0))
        }
        return Shown(
            songID: song.id,
            isLiveRadio: player.isLiveRadio,
            isLiked: isLiked(song),
            isSavingLike: libraryActions.isBusy,
            isDisliked: player.canDislikeCurrentSong ? library.isDisliked(songID: song.id) : nil,
            offersLibraryLinks: offersLinks,
            albumID: offersLinks ? currentAlbum?.id : nil,
            artistID: offersLinks ? currentArtist?.id : nil,
            sleepChoices: sleepChoices,
            sleepSummary: SleepTimerStatusText.summary(player),
            isSleepTimerActive: player.isSleepTimerActive
        )
    }

    private var currentAlbum: Album? {
        guard let song = player.currentSong else { return nil }
        return library.linkedAlbum(for: song) ?? CatalogAlbumNavigation.fallbackCatalogAlbum(for: song, in: library)
    }

    private var currentArtist: Artist? {
        player.currentSong.flatMap { library.linkedArtists(for: $0).first }
    }

    var body: some View {
        #if DEBUG
        let _ = MiniPlayerSwipeProbe.menuBodyEvaluated()
        #endif
        StableMenuContent(shown) { shown in
            if shown.songID != nil {
                Section { FloatingLyricsMenuItems() }
                Section { feedbackItems(shown) }
                if shown.offersLibraryLinks {
                    Section { libraryItems(shown) }
                }
                Section { sleepMenu(shown) }
            }
        }
    }

    @ViewBuilder
    private func feedbackItems(_ shown: Shown) -> some View {
        if !shown.isLiveRadio {
            Button { toggleLike() } label: {
                if shown.isLiked {
                    Label(String(localized: "a11y_unlike"), systemImage: LikeSymbolStyle.current.filled)
                } else {
                    Label(String(localized: "a11y_like"), systemImage: LikeSymbolStyle.current.outline)
                }
            }
            .disabled(shown.isSavingLike)
        }
        if let isDisliked = shown.isDisliked {
            // 不喜欢(#193):记下来并切到下一首;已经不喜欢时再点只撤销。
            Button { player.toggleDislikeForCurrentSong() } label: {
                if isDisliked {
                    Label(String(localized: "song_undislike"), systemImage: "hand.thumbsdown.fill")
                } else {
                    Label(String(localized: "song_dislike"), systemImage: "hand.thumbsdown")
                }
            }
        }
    }

    @ViewBuilder
    private func libraryItems(_ shown: Shown) -> some View {
        ShowCurrentSongInLibraryButton()
        if shown.albumID != nil {
            Button { if let album = currentAlbum { openLibraryDestination?(.album(album)) } } label: {
                Label(String(localized: "go_to_album"), systemImage: "square.stack")
            }
        }
        if shown.artistID != nil {
            Button { if let artist = currentArtist { openLibraryDestination?(.artist(artist)) } } label: {
                Label(String(localized: "go_to_artist"), systemImage: "music.mic")
            }
        }
    }

    private func sleepMenu(_ shown: Shown) -> some View {
        Menu {
            ForEach(shown.sleepChoices, id: \.option) { choice in
                Button { player.applySleepOption(choice.option) } label: {
                    if choice.isArmed {
                        Label(choice.title, systemImage: "checkmark")
                    } else {
                        Text(verbatim: choice.title)
                    }
                }
            }
            // 自定义时长、到几点停、计时结束播完这首,都在定时面板里。
            if let presentSleepTimer {
                Button { presentSleepTimer() } label: {
                    Label(String(localized: "sleep_timer_custom_menu"), systemImage: "slider.horizontal.3")
                }
            }
            if shown.isSleepTimerActive {
                Button(String(localized: "cancel_timer"), role: .destructive) { player.cancelSleep() }
            }
        } label: {
            Label {
                Text("sleep_timer")
                if let summary = shown.sleepSummary {
                    Text(verbatim: summary)
                }
            } icon: {
                Image(systemName: shown.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz")
            }
        }
    }

    private func sleepOptionTitle(_ option: SleepTimerOption) -> String {
        switch option {
        case .minutes(let minutes):
            "\(minutes) " + String(localized: "minutes")
        case .endOfTrack:
            player.currentListeningSpace?.playbackFamily == .spokenWord
                ? String(localized: "sleep_at_item_end")
                : String(localized: "sleep_at_track_end")
        case .endOfChapter:
            String(localized: "sleep_at_chapter_end")
        case .endOfBook:
            String(localized: "sleep_at_book_end")
        }
    }

    /// 和播放页的心形一样:播客单集记在播客自己的喜欢里,别的进「我喜欢」。
    /// 搜索里点播的 Apple Music 歌先加进资料库、同步进曲库,再标在那一行上。
    private func isLiked(_ song: Song) -> Bool {
        if PodcastPlaybackSong.isEpisode(song) { return PodcastStore.shared.isLiked(episodeID: song.id) }
        return NowPlayingLibraryActions.isLiked(song, library: library)
    }

    private func toggleLike() {
        guard let song = player.currentSong else { return }
        let desired = !isLiked(song)
        if PodcastPlaybackSong.isEpisode(song) {
            PMHaptics.likeToggled(isLiked: desired)
            player.toggleLikeForCurrentPodcastEpisode()
            return
        }
        let actions = libraryActions
        let library = library
        Task {
            if await actions.perform(.like(desired), song: song, library: library) {
                PMHaptics.likeToggled(isLiked: desired)
            }
        }
    }
}

private struct LyricsPictureInPictureSheet: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var consumerID = UUID()
    @State private var pictureInPicture = LyricsPictureInPicture.shared
    private let service = FloatingLyricsService.shared

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                LyricsPictureInPicturePreview()
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(service.presentation.current ?? service.title)
                Button {
                    if pictureInPicture.isActive { pictureInPicture.stop() }
                    else { pictureInPicture.start() }
                } label: {
                    Label(pictureInPicture.isActive ? "lyrics_pip_stop" : "lyrics_pip_start",
                          systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!pictureInPicture.isActive && (!pictureInPicture.isPossible || pictureInPicture.isStarting || !service.isAvailable))
                .accessibilityIdentifier("lyricsPictureInPictureStart")
            }
            .padding(24)
            .navigationTitle("lyrics_pip_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("done") { dismiss() } } }
            .alert("lyrics_pip_title", isPresented: Binding(
                get: { pictureInPicture.errorMessage != nil }, set: { if !$0 { pictureInPicture.errorMessage = nil } }
            )) {
                Button("done", role: .cancel) { pictureInPicture.errorMessage = nil }
            } message: { Text(pictureInPicture.errorMessage ?? "") }
        }
        .presentationDetents([.medium, .large])
        .onAppear { updateDemand() }
        .onChange(of: scenePhase) { _, _ in updateDemand() }
        .onDisappear { service.setConsumer(consumerID, active: false, player: player) }
    }

    private func updateDemand() {
        service.setConsumer(consumerID, active: scenePhase == .active, player: player)
    }
}

private struct LyricsPictureInPicturePreview: UIViewRepresentable {
    func makeUIView(context: Context) -> LyricsSampleBufferView {
        let view = LyricsSampleBufferView()
        LyricsPictureInPicture.shared.attach(view)
        return view
    }
    func updateUIView(_ uiView: LyricsSampleBufferView, context: Context) {}
    static func dismantleUIView(_ uiView: LyricsSampleBufferView, coordinator: ()) {
        LyricsPictureInPicture.shared.detach(uiView)
    }
}
#endif
