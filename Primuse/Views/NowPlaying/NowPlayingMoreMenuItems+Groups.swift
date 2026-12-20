import PrimuseKit
import SwiftUI

/// 「更多」菜单里可以排序的四组(#611):玩法、这首歌、前往、播放与歌词。组的先后和「玩法」「这首歌」「前往」
/// 组里各项的先后按「播放页按钮 › 『更多』菜单」里的设置;有声内容一律按默认。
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
                    Label(String(localized: "start_song_radio"), systemImage: "dot.radiowaves.left.and.right")
                }
                .disabled(!snapshot.hasSong || snapshot.isStartingSongRadio)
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
            if snapshot.canDislike {
                // 不喜欢(#193): 记下来并切到下一首; 已经不喜欢时再点只撤销。
                // 心形保持「喜欢 / 取消喜欢」两态, 不叠第三态。
                Button(action: onToggleDislike) {
                    if snapshot.isCurrentDisliked {
                        Label(String(localized: "song_undislike"), systemImage: "hand.thumbsdown.fill")
                    } else {
                        Label(String(localized: "song_dislike"), systemImage: "hand.thumbsdown")
                    }
                }
            }
        case .playbackRange:
            // 播放时间段:设过时是开关加「编辑」,没设过时是「设置播放时间段…」。
            if let rangeSong = snapshot.playbackRangeSong {
                SongPlaybackRangeMenuItems(song: rangeSong, showsPlaybackRange: snapshot.showsPlaybackRange,
                                           showsClipExport: false, onEdit: onEditPlaybackRange)
            }
        case .clipExport:
            if let rangeSong = snapshot.playbackRangeSong {
                SongPlaybackRangeMenuItems(song: rangeSong, showsPlaybackRange: false,
                                           showsClipExport: snapshot.showsClipExport, onEdit: onEditPlaybackRange)
            }
        case .savedTransition:
            SaveTransitionMenuItem(request: snapshot.savedTransitionRequest, action: onSaveTransition)
        case .shuffleLink:
            if let shuffleLink = snapshot.shuffleLink {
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
    var lyricsPreferenceSections: some View {
        if snapshot.showsLyricsWeight {
            Section {
                LyricsWeightPicker().pickerStyle(.menu)
            }
        }

        if snapshot.offersTextPreferences {
            Section {
                if snapshot.shows(.lyricsFontSize) {
                    Picker(selection: $lyricsFontScale) {
                        Text("lyrics_font_small").tag(0.85)
                        Text("lyrics_font_medium").tag(1.0)
                        Text("lyrics_font_large").tag(1.2)
                        Text("lyrics_font_xlarge").tag(1.5)
                    } label: {
                        Label(String(localized: "lyrics_font_size"), systemImage: "textformat.size")
                    }
                    .pickerStyle(.menu)
                }

                if snapshot.shows(.lyricsFont) {
                    LyricsLanguageFontMenu()
                }

                if snapshot.shows(.lyricsScrollMotion) {
                    Picker(selection: $lyricsScrollMotionRawValue) {
                        ForEach(PlayerLyricsMotion.allCases) { motion in
                            Text(motion.localizedTitle).tag(motion.rawValue)
                        }
                    } label: {
                        Label(String(localized: "player_lyrics_motion"), systemImage: "arrow.up.and.down.text.horizontal")
                    }
                    .pickerStyle(.menu)
                }

                if snapshot.showsCompanionFontSize, snapshot.shows(.translationFontSize) {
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

                #if os(iOS)
                if snapshot.transcriptOffsetItemKey != nil, snapshot.shows(.transcriptOffset) {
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
                if let offsetKey = snapshot.transcriptOffsetItemKey, snapshot.shows(.transcriptOffset) {
                    transcriptOffsetMenu(key: offsetKey, delay: snapshot.transcriptOffsetItemDelay)
                }
                #endif

                #if os(iOS)
                if let delay = snapshot.lyricsTimingDelay, snapshot.shows(.lyricsTiming) {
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

                if snapshot.shows(.lyricsTranslation) {
                    // 关闭 / 系统翻译 / 智能翻译直接在这里选,不用先去设置里找翻译方式。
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
        }
    }

    /// 投放、字重、字号与翻译、动效与定时这几小节，组内顺序固定。
    @ViewBuilder
    private var playbackSections: some View {
        if snapshot.showsCastAction {
            Section {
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
        }

        lyricsPreferenceSections

        Section {
            if !snapshot.isSpokenWord, snapshot.showsLyricsMotion {
                // 系统菜单里置灰的项点不动；原生全屏下照样能拨（换了效果就生效），副标题写明现在不起作用。
                Toggle(isOn: $lyricsMotionEnabled) {
                    Label {
                        Text("immersive_lyrics_motion_title")
                        if snapshot.fullscreenEffectIsNative {
                            Text("immersive_lyrics_motion_native_note")
                        }
                    } icon: {
                        Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    }
                }
            }

            if snapshot.showsRepeatChapter {
                Toggle(isOn: Binding(
                    get: { snapshot.isRepeatingChapter },
                    set: { _ in onToggleRepeatChapter() }
                )) {
                    Label(String(localized: "spoken_word_repeat_chapter"), systemImage: "repeat.1")
                }
                .disabled(!snapshot.hasSong)
            }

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

            if snapshot.showsEqualizer {
                NowPlayingEqualizerMenu(
                    eq: equalizer,
                    bypassTitle: snapshot.equalizerBypassTitle,
                    onAdjust: onAdjustEqualizer,
                    onShowBypassNotice: onShowEqualizerBypassNotice
                )
            }

            #if os(iOS)
            if snapshot.hasSong, !snapshot.isSpokenWord, !snapshot.isPodcastEpisode,
               !snapshot.isAppleMusicMode, snapshot.castingRendererName == nil,
               snapshot.shows(.musicHaptics), MusicHapticsEngine.isHardwareSupported {
                NowPlayingMusicHapticsToggle()
            }
            #endif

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
                        snapshot.playbackRate == 1.0
                            ? String(localized: "playback_rate")
                            : String(
                                format: "%@ %.2fx",
                                String(localized: "playback_rate"),
                                snapshot.playbackRate
                            ),
                        systemImage: "speedometer"
                    )
                }
                .pickerStyle(.menu)
                .disabled(!snapshot.canChangePlaybackRate)
            }

            if snapshot.offersPlaybackRateControls, snapshot.shows(.pitch) {
                NowPlayingPitchMenuItem(
                    semitones: $pitchSemitones,
                    availability: snapshot.pitchAvailability,
                    onShowUnavailableNotice: onShowPitchNotice
                )
            }
        }
    }
}

#if os(iOS)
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
