import PrimuseKit
import SwiftUI

/// 音乐菜单按用户指定的分组和组内顺序排列，有声内容保留独立布局。
extension NowPlayingMoreMenuItems {
    @ViewBuilder
    func menuGroupSection(_ group: NowPlayingMenuGroup) -> some View {
        switch group {
        case .modes: modesSection
        case .song: songSection
        case .go: goSection
        case .playback: playbackSections
        }
    }

    // MARK: 玩法

    /// 随机、循环只在页面上点不到时出现(原来补在菜单里的那几项)。
    @ViewBuilder
    private var modesSection: some View {
        let items = visibleModeItems
        if !items.isEmpty {
            Section {
                ForEach(items, id: \.self) { item in
                    modeItem(item)
                }
            }
        }
    }

    private var visibleModeItems: [NowPlayingMenuItem] {
        let fallback = Set(snapshot.fallbackActions)
        let showsSingAlong = snapshot.hasSong && !snapshot.isSpokenWord && snapshot.shows(.singAlong)
        return snapshot.menuOrder.items(in: .modes).filter { item in
            switch item {
            case .shuffle, .shufflePreference, .repeatMode: fallback.contains(item)
            case .karaoke: snapshot.canStartKaraoke
            case .singAlong: showsSingAlong
            // 串烧进行中给「整首听完这首」，否则给开始串烧，两项不同时出现。
            case .medley: snapshot.canStartMedley && !snapshot.showsContinueMedley
            case .continueMedley: snapshot.showsContinueMedley
            default: false
            }
        }
    }

    @ViewBuilder
    private func modeItem(_ item: NowPlayingMenuItem) -> some View {
        switch item {
        case .karaoke:
            Button(action: onStartKaraoke) {
                Label(String(localized: "karaoke_title"), systemImage: "music.mic.circle")
            }
        case .singAlong:
            SingAlongMenuButton(dock: singAlongDock)
        case .medley:
            // 一步开始，不再套两层子菜单；每首时长在设置 › 播放里改。
            // 时长直接缀在标题后，一行放下，不占副标题行。
            Button(action: onStartMedley) {
                Label(snapshot.medleyPlayQueueTitle, systemImage: "rectangle.stack.badge.play")
            }
        case .continueMedley:
            Button(action: onContinueMedleySongInFull) {
                Label(String(localized: "medley_continue_full"), systemImage: "music.note")
            }
        default:
            fallbackItem(item)
        }
    }

    // MARK: 这首歌

    private var songSection: some View {
        Section {
            if snapshot.showsAddToPlaylist, !promotesAddToPlaylist, !snapshot.isPodcastEpisode {
                addToPlaylistButton(inQuickRow: false)
            }
            ForEach(snapshot.menuOrder.items(in: .song), id: \.self) { item in
                songItem(item)
            }
        }
    }

    @ViewBuilder
    private func songItem(_ item: NowPlayingMenuItem) -> some View {
        switch item {
        case .scrape:
            if !snapshot.isSpokenWord, snapshot.showsScrape {
                Button(action: onScrape) {
                    Label(String(localized: "scrape_song"), systemImage: "wand.and.stars")
                }
                .disabled(!snapshot.hasSong || snapshot.isScrapingCurrentSong)
            }
        case .reloadLyrics:
            if snapshot.canReloadLyricsFromSource {
                Button(action: onReloadLyricsFromSource) {
                    Label(
                        String(localized: snapshot.isSpokenWord
                            ? "transcript_reload_from_server"
                            : "lyrics_reload_from_source"),
                        systemImage: "arrow.clockwise.circle"
                    )
                }
                .disabled(snapshot.isReloadingLyricsFromSource)
            }
        case .songRadio:
            if !snapshot.isSpokenWord, snapshot.showsSongRadio {
                Button(action: onStartSongRadio) {
                    Label(
                        String(localized: snapshot.isStartingSongRadio ? "song_radio_cancel" : "start_song_radio"),
                        systemImage: "dot.radiowaves.left.and.right"
                    )
                }
                .disabled(!snapshot.hasSong)
            }
        case .similarSongs:
            if !snapshot.isSpokenWord, snapshot.showsSimilarSongs {
                Button(action: onShowSimilarSongs) {
                    Label(String(localized: "similar_songs"), systemImage: "sparkles")
                }
                .disabled(!snapshot.hasSong)
            }
        case .comments:
            if !snapshot.isSpokenWord, snapshot.showsComments {
                Button(action: onShowComments) {
                    Label(String(localized: "comments_view_action"), systemImage: "bubble.left.and.text.bubble.right")
                }
                .disabled(!snapshot.hasSong)
            }
        case .dislike:
            if snapshot.song.canDislike {
                // 不喜欢(#193): 记下来并切到下一首; 已经不喜欢时再点只撤销。
                // 心形保持「喜欢 / 取消喜欢」两态, 不叠第三态。
                Button(action: onToggleDislike) {
                    if snapshot.song.isDisliked {
                        Label(String(localized: "song_undislike"), systemImage: "hand.thumbsdown.fill")
                    } else {
                        Label(String(localized: "song_dislike"), systemImage: "hand.thumbsdown")
                    }
                }
            }
        case .playbackRange:
            // 播放时间段:设过时是开关加「编辑」,没设过时是「设置播放时间段…」。
            if snapshot.song.offersPlaybackRange {
                SongPlaybackRangeMenuItems(currentSong: playbackRangeSong, showsPlaybackRange: snapshot.showsPlaybackRange,
                                           showsClipExport: false, onEdit: onEditPlaybackRange)
            }
        case .clipExport:
            if snapshot.song.offersPlaybackRange {
                SongPlaybackRangeMenuItems(currentSong: playbackRangeSong, showsPlaybackRange: false,
                                           showsClipExport: snapshot.showsClipExport, onEdit: onEditPlaybackRange)
            }
        case .savedTransition:
            if snapshot.song.offersSavedTransition { SaveTransitionMenuItem(action: onSaveTransition) }
        case .shuffleLink:
            if let shuffleLink = snapshot.song.shuffleLink {
                ShuffleLinkMenu(state: shuffleLink, setLinked: onSetShuffleLink)
            }
        case .editTags:
            // Apple Music 的歌写不进源,改的标签存在 Primuse(只限资料库里有的那一行)。
            if !snapshot.isPodcastEpisode, snapshot.showsTagEditor {
                Button(action: onEditTags) {
                    Label(String(localized: "tag_editor_menu"), systemImage: "tag")
                }
                .disabled(!snapshot.hasSong)
            }
        case .editLyrics:
            if !snapshot.isPodcastEpisode, snapshot.showsLyricsEditor {
                Button(action: onEditLyrics) {
                    Label(String(localized: "lyrics_editor_menu"), systemImage: "quote.bubble")
                }
                .disabled(!snapshot.hasSong)
            }
        case .exportText:
            if !snapshot.isSpokenWord, !snapshot.textExportFormats.isEmpty {
                LyricsExportMenu(formats: snapshot.textExportFormats, isTranscript: false, onExport: onExportText)
            }
        default:
            EmptyView()
        }
    }

    // MARK: 前往

    @ViewBuilder
    private var goSection: some View {
        if snapshot.isSpokenWord || snapshot.isPodcastEpisode {
            spokenGoSection
        } else {
            Section {
                ForEach(snapshot.menuOrder.items(in: .go), id: \.self) { item in
                    goItem(item)
                }
                if snapshot.canOpenPodcastShow {
                    Button(action: onOpenPodcastShow) {
                        Label(String(localized: "podcast_go_to_show"), systemImage: "rectangle.stack")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func goItem(_ item: NowPlayingMenuItem) -> some View {
        switch item {
        case .showInLibrary:
            if snapshot.shows(.showInLibrary) {
                ShowCurrentSongInLibraryButton()
            }
        case .songInfo:
            if snapshot.showsSongInfo {
                Button(action: onShowSongInfo) {
                    Label(String(localized: "song_info"), systemImage: "info.circle")
                }
                .disabled(!snapshot.hasSong)
            }
        case .goToAlbum:
            if snapshot.canOpenAlbum {
                Button(action: onOpenAlbum) {
                    Label(String(localized: "go_to_album"), systemImage: "square.stack")
                }
            }
        case .goToArtist:
            if snapshot.canOpenArtist {
                Button(action: onOpenArtist) {
                    Label(String(localized: "go_to_artist"), systemImage: "music.mic")
                }
            }
        case .openInAppleMusic:
            if snapshot.appleMusicCatalogURL != nil {
                Button(action: onOpenInAppleMusic) {
                    Label(
                        String(localized: "apple_music_open_in_app"),
                        systemImage: "arrow.up.right.square"
                    )
                }
            }
        default:
            EmptyView()
        }
    }

    /// 有声书、播客的「前往」:单集详情、节目、章节与书，顺序固定。
    private var spokenGoSection: some View {
        Section {
            if snapshot.shows(.showInLibrary) {
                ShowCurrentSongInLibraryButton()
            }
            if snapshot.isPodcastEpisode {
                if snapshot.canOpenPodcastEpisode {
                    Button(action: onOpenBook) {
                        Label(String(localized: "podcast_player_episode_details"), systemImage: "info.circle")
                    }
                }
            } else if snapshot.showsSongInfo {
                Button(action: onShowSongInfo) {
                    Label(String(localized: "song_info"), systemImage: "info.circle")
                }
                .disabled(!snapshot.hasSong)
            }

            if snapshot.canOpenPodcastShow {
                Button(action: onOpenPodcastShow) {
                    Label(String(localized: "podcast_go_to_show"), systemImage: "rectangle.stack")
                }
            }

            if snapshot.isSpokenWord {
                if snapshot.hasChapterList {
                    Button(action: onShowChapterList) {
                        Label(
                            String(localized: "spoken_word_chapters_and_bookmarks"),
                            systemImage: "list.bullet.indent"
                        )
                    }
                }
                if snapshot.canOpenBook {
                    Button(action: onOpenBook) {
                        Label(String(localized: "spoken_word_go_to_book"), systemImage: "books.vertical")
                    }
                }
            } else if snapshot.canOpenAlbum {
                Button(action: onOpenAlbum) {
                    Label(String(localized: "go_to_album"), systemImage: "square.stack")
                }
            }

            if snapshot.canOpenArtist, !snapshot.isSpokenWord {
                Button(action: onOpenArtist) {
                    Label(String(localized: "go_to_artist"), systemImage: "music.mic")
                }
            }

            if snapshot.appleMusicCatalogURL != nil {
                Button(action: onOpenInAppleMusic) {
                    Label(
                        String(localized: "apple_music_open_in_app"),
                        systemImage: "arrow.up.right.square"
                    )
                }
            }

        }
    }

    // MARK: 播放与歌词

    @ViewBuilder
    private var playbackSections: some View {
        if snapshot.isSpokenWord {
            if snapshot.showsCastAction { Section { castButton } }
            lyricsPreferenceSections
            Section {
                if snapshot.showsRepeatChapter {
                    Toggle(isOn: Binding(
                        get: { snapshot.isRepeatingChapter },
                        set: { _ in onToggleRepeatChapter() }
                    )) {
                        Label(String(localized: "spoken_word_repeat_chapter"), systemImage: "repeat.1")
                    }
                    .disabled(!snapshot.hasSong)
                }
                playbackItem(.sleepTimer)
                playbackItem(.equalizer)
                playbackItem(.playbackRate)
                playbackItem(.pitch)
            }
        } else {
            ForEach(snapshot.menuOrder.playbackSections, id: \.self) { items in
                Section {
                    ForEach(items) { item in
                        playbackItem(item)
                    }
                }
            }
        }
    }

    @ViewBuilder
    func playbackItem(_ item: NowPlayingMenuItem) -> some View {
        switch item {
        case .lyrics, .queue, .orientation:
            if snapshot.fallbackActions.contains(item) { fallbackItem(item) }
        #if os(iOS)
        case .miniPlayerLyrics, .miniPlayerArtistInGaps, .floatingLyrics:
            FloatingLyricsMenuItems(item: item)
        #endif
        case .fullScreenEffect:
            if snapshot.columnOverflow.effect {
                Button(action: onShowEffectPicker) {
                    Label(String(localized: "fullscreen_effect_settings_title"), systemImage: "viewfinder.rectangular")
                }
            }
        case .lockControls:
            if snapshot.columnOverflow.lock {
                Button(action: onLockControls) {
                    Label(String(localized: "immersive_lock_controls"), systemImage: "lock")
                }
            }
        case .cast:
            if snapshot.showsCastAction { castButton }
        case .lyricsWeight, .lyricsFontSize, .lyricsFont, .lyricsScrollMotion,
             .translationFontSize, .lyricsTiming, .lyricsTranslation:
            if snapshot.offersTextPreferences && snapshot.shows(item) {
                lyricsPreferenceItem(item)
            }
        case .lyricsMotion:
            if !snapshot.isSpokenWord, snapshot.showsLyricsMotion {
                NowPlayingLyricsMotionToggle(fullscreenEffectIsNative: snapshot.fullscreenEffectIsNative)
            }
        case .sleepTimer:
            if snapshot.showsSleepTimer {
                Button(action: onShowSleepTimer) {
                    Label {
                        Text(snapshot.isSleepTimerActive ? "sleep_timer_active" : "sleep_timer")
                        if let summary = snapshot.sleepTimerSummary {
                            Text(verbatim: summary)
                        }
                    } icon: {
                        Image(systemName: snapshot.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz")
                    }
                }
            }
        case .equalizer:
            if snapshot.showsEqualizer {
                NowPlayingEqualizerMenu(
                    eq: equalizer,
                    bypassTitle: snapshot.equalizerBypassTitle,
                    onAdjust: { onOpenAudioPanel(.equalizer) },
                    onShowBypassNotice: onShowEqualizerBypassNotice
                )
            }
        case .audioEffects:
            if snapshot.showsAudioEffects {
                Button { onOpenAudioPanel(.effects) } label: {
                    Label("audio_effects", systemImage: "waveform.badge.plus")
                }
            }
        #if os(iOS)
        case .mixWithOthers:
            if snapshot.hasSong, !snapshot.isSpokenWord, !snapshot.isPodcastEpisode, snapshot.shows(item) {
                NowPlayingMixWithOthersToggle()
            }
        case .musicHaptics:
            if snapshot.hasSong, !snapshot.isSpokenWord, !snapshot.isPodcastEpisode,
               !snapshot.isAppleMusicMode, snapshot.castingRendererName == nil,
               snapshot.shows(.musicHaptics), MusicHapticsEngine.isHardwareSupported {
                NowPlayingMusicHapticsToggle()
            }
        #endif
        case .playbackRate:
            if snapshot.offersPlaybackRateControls, snapshot.shows(.playbackRate) {
                Picker(selection: $playbackRate) {
                    Text("0.5×").tag(Float(0.5))
                    Text("0.75×").tag(Float(0.75))
                    Text(String(localized: "playback_rate_normal")).tag(Float(1.0))
                    Text("1.25×").tag(Float(1.25))
                    Text("1.5×").tag(Float(1.5))
                    Text("1.75×").tag(Float(1.75))
                    Text("2.0×").tag(Float(2.0))
                } label: {
                    Label(
                        SongSpeedPitchText.speedRowTitle(
                            rate: snapshot.playbackRate, isOnlyForThisSong: snapshot.isSpeedOnlyForThisSong
                        ),
                        systemImage: "speedometer"
                    )
                }
                .pickerStyle(.menu)
                .disabled(!snapshot.canChangePlaybackRate)
                // 「只用于这首歌」跟在升降调后面;升降调那一项没摆出来时跟着速度。
                if !snapshot.shows(.pitch) {
                    SongSpeedPitchMenuItem(availability: snapshot.pitchAvailability, onShowUnavailableNotice: onShowPitchNotice)
                }
            }
        case .pitch:
            if snapshot.offersPlaybackRateControls, snapshot.shows(.pitch) {
                NowPlayingPitchMenuItem(
                    semitones: $pitchSemitones,
                    availability: snapshot.pitchAvailability,
                    onShowUnavailableNotice: onShowPitchNotice
                )
                SongSpeedPitchMenuItem(availability: snapshot.pitchAvailability, onShowUnavailableNotice: onShowPitchNotice)
            }
        #if os(iOS)
        case .carousel:
            if snapshot.hasSong, !snapshot.isSpokenWord, !snapshot.isPodcastEpisode, snapshot.shows(.carousel) {
                Button {
                    NotificationCenter.default.post(name: .primuseOpenNowPlayingCarouselSettings, object: nil)
                } label: {
                    Label(String(localized: "player_carousel_title"), systemImage: "rectangle.3.group")
                }
                .accessibilityIdentifier("nowPlaying.menu.carouselSettings")
            }
        #endif
        default:
            EmptyView()
        }
    }

    private var castButton: some View {
        Button(action: onShowCastPicker) {
            if let rendererName = snapshot.castingRendererName {
                Label(
                    String(
                        format: String(localized: "cast_casting_to_format"),
                        rendererName
                    ),
                    systemImage: "airplayaudio"
                )
            } else {
                Label(String(localized: "cast_to_device"), systemImage: "airplayaudio")
            }
        }
        .disabled(!snapshot.hasSong || snapshot.isAppleMusicMode)
    }

    /// 精简歌词页和有声内容的文字设置保留独立布局。
    @ViewBuilder
    var lyricsPreferenceSections: some View {
        if snapshot.showsLyricsWeight {
            Section { lyricsPreferenceItem(.lyricsWeight) }
        }
        if snapshot.offersTextPreferences {
            Section {
                let items: [NowPlayingMenuItem] = [
                    .lyricsFontSize, .lyricsFont, .lyricsScrollMotion, .translationFontSize,
                    .transcriptOffset, .lyricsTiming, .lyricsTranslation,
                ]
                ForEach(items) { item in
                    if snapshot.shows(item) { lyricsPreferenceItem(item) }
                }
            }
        }
    }

    @ViewBuilder
    private func lyricsPreferenceItem(_ item: NowPlayingMenuItem) -> some View {
        switch item {
        case .lyricsWeight:
            LyricsWeightPicker().pickerStyle(.menu)
        case .lyricsFontSize:
            Picker(selection: $lyricsFontScale) {
                Text("lyrics_font_small").tag(0.85)
                Text("lyrics_font_medium").tag(1.0)
                Text("lyrics_font_large").tag(1.2)
                Text("lyrics_font_xlarge").tag(1.5)
            } label: {
                Label(String(localized: "lyrics_font_size"), systemImage: "textformat.size")
            }
            .pickerStyle(.menu)
        case .lyricsFont:
            LyricsLanguageFontMenu()
        case .lyricsScrollMotion:
            NowPlayingLyricsScrollMotionPicker()
        case .translationFontSize:
            if snapshot.showsCompanionFontSize {
                Picker(selection: $lyricsTranslationFontScale) {
                    Text("lyrics_translation_font_follow").tag(0.0)
                    Text("lyrics_font_small").tag(0.85)
                    Text("lyrics_font_medium").tag(1.0)
                    Text("lyrics_font_large").tag(1.2)
                    Text("lyrics_font_xlarge").tag(1.5)
                } label: {
                    Label(String(localized: "lyrics_translation_font_size"), systemImage: "character.textbox")
                }
                .pickerStyle(.menu)
            }
        case .transcriptOffset:
            #if os(iOS)
            if snapshot.transcriptOffsetItemKey != nil {
                // 打开底部那块「文字稿时间」(#423):一下 0.1 秒,也能直接输入。
                Button { onAdjustLyricsTiming() } label: {
                    Label {
                        Text("transcript_offset_title")
                        Text(verbatim: SpokenWordTranscriptOffsetRow.valueText(snapshot.transcriptOffsetItemDelay))
                    } icon: {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                }
            }
            #else
            if let offsetKey = snapshot.transcriptOffsetItemKey {
                transcriptOffsetMenu(key: offsetKey, delay: snapshot.transcriptOffsetItemDelay)
            }
            #endif
        #if os(iOS)
        case .lyricsTiming:
            if let delay = snapshot.lyricsTimingDelay {
                Button { onAdjustLyricsTiming() } label: {
                    Label {
                        Text("lyrics_timing_title")
                        if delay != 0 {
                            Text(verbatim: SpokenWordTranscriptOffsetRow.valueText(delay))
                        }
                    } icon: {
                        Image(systemName: "ruler")
                    }
                }
            }
        #endif
        case .lyricsTranslation:
            translationMenu
        default:
            EmptyView()
        }
    }

    private var translationMenu: some View {
        Menu {
            Picker(selection: Binding<LyricsTranslationMode?>(
                get: {
                    guard snapshot.isLyricsTranslationEnabled else { return nil }
                    return snapshot.lyricsTranslationMode == .intelligentWithSystemFallback
                        && !snapshot.offersSmartLyricsTranslation
                        ? .system : snapshot.lyricsTranslationMode
                },
                set: { onSelectLyricsTranslation($0) }
            )) {
                Text("lyrics_translation_mode_off").tag(LyricsTranslationMode?.none)
                Text("lyrics_translation_mode_system")
                    .tag(LyricsTranslationMode?.some(.system))
                if snapshot.offersSmartLyricsTranslation {
                    Text("lyrics_translation_mode_smart")
                        .tag(LyricsTranslationMode?.some(.intelligentWithSystemFallback))
                }
                if snapshot.offersBaiduLyricsTranslation {
                    Text("lyrics_translation_mode_baidu")
                        .tag(LyricsTranslationMode?.some(.baidu))
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)

            if snapshot.lyricsHaveBundledTranslations {
                Section {
                    Toggle(isOn: Binding(
                        get: { snapshot.showsBundledLyricsTranslations },
                        set: { onSetBundledLyricsTranslationsShown($0) }
                    )) {
                        Text("lyrics_bundled_translation_shown")
                    }
                }
            }
        } label: {
            Label(
                String(localized: "lyrics_translation_title"),
                systemImage: snapshot.isLyricsTranslationEnabled
                    ? "character.bubble.fill"
                    : "character.bubble"
            )
        }
    }
}

extension NowPlayingMoreMenuSnapshot {
    /// 跟着正在放的这首、它在曲库里那一行和队列里下一首走的几样。
    ///
    /// 后台批量刮削、扫描换掉的正是这些行，而这份快照一变，开着的菜单就重建、弹回顶部（REQ-451）：只收菜单要显示的结论，
    /// 不收 `Song`。同一首歌换了标签、封面，算出来要是同一份；要用歌的资料时点下去再取。
    struct CurrentSong: Equatable {
        var id: String?
        /// 曲库里有这一行。播客单集、Apple Music 目录里点播的没有。
        var isInLibrary = false
        /// CUE 整轨里的一轨，能只从本机移除这一轨。
        var offersCueRemoval = false
        var canDeleteSourceFile = false
        /// 曲库里的音乐才能标「不喜欢」（#193）。
        var canDislike = false
        var isDisliked = false
        /// 可能设得了播放时间段或导出片段；Apple Music、电台不行。
        var offersPlaybackRange = false
        /// 有没有到下一首的过渡可存（#519）；没有下一首、不是音乐时没有。
        var offersSavedTransition = false
        /// 「随机时连播」（#335）；有声内容、Apple Music、电台，或这首没有专辑曲序可依时为 nil。
        var shuffleLink: ShuffleLinkMenuState?
    }
}

extension NowPlayingMoreMenuSnapshot.CurrentSong {
    /// `hidden` 是用户在「更多」菜单里关掉的、页面上已经摆着的项：不给，也不为它们去查曲库。
    @MainActor
    static func shown(
        player: AudioPlayerService, library: MusicLibrary, sourcesStore: SourcesStore,
        hidden: Set<NowPlayingMenuItem> = []
    ) -> Self {
        guard let playing = player.currentSong else { return Self() }
        let stored = library.song(id: playing.id)
        let row = stored ?? playing
        let isSpokenWord = player.currentItemIsSpokenWord && !player.isLiveRadio
        let isOwnMusic = !isSpokenWord && !player.isAppleMusicMode && !player.isLiveRadio
        return Self(
            id: playing.id,
            isInLibrary: stored != nil,
            offersCueRemoval: !hidden.contains(.delete) && stored != nil && SourceFileDeletionPolicy.isFileSegment(row),
            canDeleteSourceFile: !hidden.contains(.delete) && SourceFileDeletionPolicy.shouldShowDeleteAction(
                for: row, source: sourcesStore.source(id: row.sourceID)
            ),
            canDislike: !hidden.contains(.dislike) && player.canDislikeCurrentSong,
            isDisliked: library.isDisliked(songID: playing.id),
            offersPlaybackRange: !player.isAppleMusicMode && !player.isLiveRadio,
            offersSavedTransition: !hidden.contains(.savedTransition) && !isSpokenWord
                && player.savedTransitionEditorRequest() != nil,
            shuffleLink: isOwnMusic && !hidden.contains(.shuffleLink)
                ? ShuffleLinkMenuState(songID: playing.id, library: library) : nil
        )
    }
}

/// 「歌词动效」。系统菜单里置灰的项点不动；原生全屏下照样能拨（换了效果就生效），副标题写明现在不起作用。
///
/// 它和下面「歌词滚动」的设置键带点号，别处写一次设置就重算：各自单独一个视图，不放在整份菜单上（见 `StableMenuContent`）。
private struct NowPlayingLyricsMotionToggle: View {
    let fullscreenEffectIsNative: Bool
    @AppStorage(ImmersiveLyricsMotionSettings.storageKey)
    private var isEnabled = ImmersiveLyricsMotionSettings.defaultValue

    private struct Shown: Equatable {
        let isEnabled: Bool
        let fullscreenEffectIsNative: Bool
    }

    var body: some View {
        StableMenuContent(Shown(isEnabled: isEnabled, fullscreenEffectIsNative: fullscreenEffectIsNative)) { shown in
            Toggle(isOn: $isEnabled) {
                Label {
                    Text("immersive_lyrics_motion_title")
                    if shown.fullscreenEffectIsNative {
                        Text("immersive_lyrics_motion_native_note")
                    }
                } icon: {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                }
            }
        }
    }
}

/// 歌词页换句时整份滚动还是层叠弹性,和设置 › 歌词里同一个键。
private struct NowPlayingLyricsScrollMotionPicker: View {
    @AppStorage(PlayerAppearancePreferences.lyricsMotionKey)
    private var motionRawValue = PlayerLyricsMotion.defaultValue.rawValue

    var body: some View {
        StableMenuContent(motionRawValue) { _ in
            Picker(selection: $motionRawValue) {
                ForEach(PlayerLyricsMotion.allCases) { motion in
                    Text(motion.localizedTitle).tag(motion.rawValue)
                }
            } label: {
                Label(String(localized: "player_lyrics_motion"), systemImage: "arrow.up.and.down.text.horizontal")
            }
            .pickerStyle(.menu)
        }
    }
}

#if os(iOS)
private struct NowPlayingMixWithOthersToggle: View {
    @Environment(AudioPlayerService.self) private var player

    /// 开着没有；这会儿用不上（电台、Apple Music、投放）时为 nil。
    private var isOn: Bool? {
        guard !player.isLiveRadio, !player.isAppleMusicMode, !player.isCastingMode else { return nil }
        return player.playbackSettings.mixesWithOtherAudio
    }

    var body: some View {
        StableMenuContent(isOn) { isOn in
            if isOn != nil {
                @Bindable var settings = player.playbackSettings
                let item = NowPlayingMenuItem.mixWithOthers
                Toggle(isOn: $settings.mixesWithOtherAudio) {
                    Label(item.editorTitleKey, systemImage: item.editorSymbol)
                }
                .menuActionDismissBehavior(.disabled)
            }
        }
    }
}

private struct NowPlayingMusicHapticsToggle: View {
    @Environment(PlaybackSettingsStore.self) private var playbackSettings

    var body: some View {
        @Bindable var settings = playbackSettings
        Toggle(isOn: $settings.musicHapticsEnabled) {
            Label("music_haptics_title", systemImage: "iphone.radiowaves.left.and.right")
        }
        .disabled(settings.outputMode != .effects)
    }
}
#endif
