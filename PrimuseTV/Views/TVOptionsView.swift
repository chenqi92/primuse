#if os(tvOS)
import SwiftUI
import PrimuseKit

/// tvOS 正在播放选项覆层，左侧保留歌曲信息，右侧按组换行并随焦点纵向滚动。
/// Apple TV 无右键,由播放页的「更多」键升起此层。
struct TVOptionsView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// 给了就显示「前往」一组:选了之后收起本层,由播放页升起货架的对应一栏。
    var onGoTo: ((TVPlayerShelfTab) -> Void)? = nil
    @AppStorage(TVTransportStyle.storageKey) private var transportStyle = TVTransportStyle.glass
    @State private var showsTransportStyles = false
    @State private var showsDSP = false
    @State private var showKaraoke = false
    /// 打开时焦点落在第一栏的第一项(喜欢这类键挪到播放页底部以后,系统自己挑的会落到中间那栏)。
    @FocusState private var focusedActionID: String?
    /// 播放页底部的评论横幅,只存本机。
    @AppStorage(SongCommentTickerPolicy.bannerEnabledKey)
    private var showsCommentTicker = SongCommentTickerPolicy.bannerEnabledByDefault
    @State private var showMedleySettings = false
    @State private var pendingMedleyIDs: [String]?
    @State private var matchTarget: TVSongMatchTarget?
    @AppStorage(TVLyricsFontLevel.storageKey)
    private var lyricsFontLevelRawValue = TVLyricsFontLevel.standard.rawValue
    /// 歌词字体(#332),和 iPhone、Mac 同一份(经 iCloud 同步)。
    @AppStorage(PlayerAppearancePreferences.lyricsFontKey)
    private var lyricsFontRawValue = PlayerTextFont.system.rawValue
    @AppStorage(LyricsFontLanguage.preferencesKey) private var languageFontsRawValue = ""
    @State private var fontLanguage: LyricsFontLanguage?

    @AppStorage(PlayerAppearancePreferences.lyricsWeightKey)
    private var lyricsWeightRawValue = PlayerLyricsWeight.automatic.rawValue
    @AppStorage(PlayerAppearancePreferences.progressThicknessKey)
    private var progressThicknessRawValue = PlayerTrackThickness.standard.rawValue
    @State private var backdropSettings = PlayerBackdropSettingsStore.shared
    @State private var albumScrapeTarget: TVSongMatchTarget?
    @State private var playbackRangeTarget: TVSongMatchTarget?

    struct Action: Identifiable {
        let id: String
        let icon: String
        let label: String
        var on: Bool = false
        let run: () -> Void
    }

    private struct OptionSection: Identifiable {
        let id: String
        let title: String
        let actions: [Action]
    }

    /// 按选单里的先后找下一种装着的;现在这种是从手机同步来、电视上没有的,也从它的位置往后找。
    /// 手机或 Mac 上导入的字体电视上没有、画的是系统字体,按一下换成系统字体,再往后轮。
    private static func nextLyricsFont(after current: PlayerTextFont, in installed: [PlayerTextFont]) -> PlayerTextFont {
        let all = PlayerTextFont.builtins
        guard let start = all.firstIndex(of: current) else { return .system }
        for offset in 1...all.count {
            let candidate = all[(start + offset) % all.count]
            if installed.contains(candidate) { return candidate }
        }
        return .system
    }

    private var sections: [OptionSection] {
        let sleepOn = store.isSleepTimerActive
        // 有声内容不给卡拉OK、歌词字号与串烧这些音乐的玩法。和播放页底部那一排重复的(喜欢、评论、歌词翻译、随机、MV)
        // 不放在这里(主人 12-13 定)。有声内容底部那排没有「喜欢」:有声书的每个文件也能加进「我喜欢」,
        // 播客单集不在曲库里,喜欢的记在播客自己那份(和手机同一份,经 iCloud 同步)。
        let isSpokenWord = store.currentItemIsSpokenWord
        let podcastEpisodeID = isSpokenWord ? store.currentPodcastEpisodeID : nil
        // 搜索或 Apple Music 专辑里点播的歌不在播放队列里,喜欢标在 iPhone 同步来的那一行上。
        let appleMusicTarget = store.currentSongID == nil ? store.appleMusicNowPlayingLikeTarget : nil
        let liked = podcastEpisodeID.map { PodcastStore.shared.isLiked(episodeID: $0) }
            ?? appleMusicTarget.map(store.isAppleMusicLiked)
            ?? (store.currentSongID.map(store.isLiked) ?? false)
        var song: [Action] = []
        if isSpokenWord {
            song.append(.init(id: "love", icon: LikeSymbolStyle.current.symbol(isLiked: liked),
                              label: liked ? PMString("ext.tv.options.loved") : PMString("ext.tv.options.love"), on: liked,
                              run: {
                                  if let podcastEpisodeID {
                                      PodcastStore.shared.toggleLiked(episodeID: podcastEpisodeID)
                                  } else if let appleMusicTarget {
                                      store.toggleAppleMusicLike(appleMusicTarget)
                                  } else if let id = store.currentSongID {
                                      store.toggleLiked(id)
                                  }
                              }))
        }
        // 不喜欢(#193):记下来并切到下一首;已经不喜欢时再点只撤销。
        if let id = store.currentSongID, !isSpokenWord, !store.isLiveRadio, store.canDislike(id) {
            let disliked = store.isDisliked(id)
            song.append(.init(id: "dislike", icon: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                              label: disliked ? String(localized: "song_undislike") : String(localized: "song_dislike"),
                              on: disliked,
                              run: { store.toggleDisliked(id) }))
        }
        // 用刮削源手动匹配这首歌的标签、封面和歌词(只改这台 Apple TV 上的曲库)。
        if store.canMatchMetadata(songID: store.currentSongID) {
            song.append(.init(id: "match", icon: "wand.and.stars", label: String(localized: "tv_scrape_match_title"), run: {
                if let id = store.currentSongID { matchTarget = TVSongMatchTarget(id: id) }
            }))
        }
        if store.currentSongID != nil, !isSpokenWord, !store.isMedleyActive {
            song.append(.init(id: "karaoke", icon: "music.mic", label: String(localized: "karaoke_title"),
                              run: { showKaraoke = true }))
        }
        if CommentAPIServerStore.shared.hasEnabledServers, store.currentSongID != nil, !isSpokenWord, !store.isLiveRadio {
            song.append(.init(id: "commentTicker", icon: showsCommentTicker ? "captions.bubble.fill" : "captions.bubble",
                              label: PMString("ext.tv.options.commentTicker"), on: showsCommentTicker,
                              run: { showsCommentTicker.toggle() }))
        }
        var lyrics: [Action] = []
        // 歌词的字重、字号、字体:按一下换下一档,和睡眠定时一样就地循环。单独放在「歌词」一栏,不混在「这首歌」里
        // (歌词翻译在播放页底部那一排)。
        if !isSpokenWord, !store.isLiveRadio {
            let weight = PlayerLyricsWeight.resolved(lyricsWeightRawValue)
            lyrics.append(.init(
                id: "lyricsWeight", icon: "bold",
                label: String(localized: "lyrics_weight") + " · " + NSLocalizedString(weight.titleKey, comment: ""),
                run: {
                    lyricsWeightRawValue = weight.next.rawValue
                    CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.lyricsWeightKey)
                }
            ))
            let level = TVLyricsFontLevel.resolved(lyricsFontLevelRawValue)
            lyrics.append(.init(
                id: "lyricsFontSize", icon: "textformat.size",
                label: String(format: String(localized: "tv_lyrics_font_size_format"), level.title),
                run: { lyricsFontLevelRawValue = level.next.rawValue }
            ))
            lyrics.append(.init(
                id: "lyricsFontLanguage", icon: "character.bubble",
                label: String(localized: "lyrics_font_language") + " · " + (fontLanguage?.title ?? String(localized: "lyrics_font_default")),
                run: {
                    let scopes: [LyricsFontLanguage?] = [nil] + LyricsFontLanguage.allCases.map(Optional.some)
                    let index = scopes.firstIndex(of: fontLanguage) ?? 0
                    fontLanguage = scopes[(index + 1) % scopes.count]
                }
            ))
            let preferences = LyricsLanguageFontPreferences(rawValue: languageFontsRawValue)
            let selected: String? = fontLanguage == nil ? lyricsFontRawValue : preferences[fontLanguage!]
            let font = PlayerTextFont(rawValue: selected ?? lyricsFontRawValue) ?? .system
            lyrics.append(.init(
                id: "lyricsFont", icon: "textformat",
                label: String(format: String(localized: "tv_lyrics_font_format"),
                              selected == nil ? String(localized: "lyrics_font_follow_default") : font.localizedTitle),
                run: {
                    let installed = PlayerTextFontLibrary.shared.installedFonts()
                    if let fontLanguage {
                        var updated = LyricsLanguageFontPreferences(rawValue: languageFontsRawValue)
                        let choices = [""] + installed.map(\.rawValue)
                        let index = choices.firstIndex(of: updated[fontLanguage] ?? "") ?? 0
                        let next = choices[(index + 1) % choices.count]
                        updated[fontLanguage] = next.isEmpty ? nil : next
                        languageFontsRawValue = updated.rawValue
                        CloudKVSSync.shared.markChanged(key: LyricsFontLanguage.preferencesKey)
                    } else {
                        lyricsFontRawValue = Self.nextLyricsFont(after: font, in: installed).rawValue
                        CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.lyricsFontKey)
                    }
                }
            ))
        }

        var playback: [Action] = []
        if !store.isLiveRadio && !store.currentItemIsSpokenWord {
            playback.append(.init(
                id: "transportStyle", icon: "playpause",
                label: String(localized: "keyboard_shortcuts_playback_section") + " · " + transportStyle.title,
                run: { showsTransportStyles = true }
            ))
            if store.engine.supportsDSP {
                playback.append(.init(id: "dsp", icon: "slider.horizontal.3",
                                      label: String(localized: "audio_effects") + " · DSP",
                                      on: TVSoundSettings.shared.profile.enabled, run: { showsDSP = true }))
            }
        }
        if !store.isLiveRadio {
            let thickness = PlayerTrackThickness.resolved(progressThicknessRawValue)
            playback.append(.init(
                id: "progressThickness", icon: "lineweight",
                label: String(localized: "player_progress_thickness") + " · " + NSLocalizedString(thickness.titleKey, comment: ""),
                run: {
                    progressThicknessRawValue = thickness.next.rawValue
                    CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.progressThicknessKey)
                }
            ))
        }
        // 背景在定时轮播封底 / 我的图片时，就地按一下换下一档间隔，边看边调。
        let backdropSource = backdropSettings.effectiveSource
        if backdropSettings.settings.rotation == .timed, backdropSource.supportsRotation,
           backdropSource == .customImages || !store.isLiveRadio {
            let interval = backdropSettings.settings.intervalSeconds
            playback.append(.init(
                id: "backdropInterval", icon: "photo.on.rectangle",
                label: String(format: String(localized: "tv_player_backdrop_interval_format"),
                              TVPlayerBackdropSettingsView.intervalTitle(interval)),
                run: {
                    let choices = PlayerBackdropSettings.intervalChoices
                    let index = choices.firstIndex(of: interval) ?? 0
                    let next = choices[(index + 1) % choices.count]
                    backdropSettings.update { $0.intervalSeconds = next }
                }
            ))
        }
        if store.isMedleyActive {
            playback.append(.init(id: "medleyFull", icon: "music.note", label: String(localized: "medley_continue_full"), run: {
                store.continueCurrentMedleySongInFull()
            }))
        } else if store.canPlayMedleyFromQueue {
            playback.append(.init(id: "medley", icon: "shuffle", label: String(localized: "medley_play_selection"), run: {
                pendingMedleyIDs = store.medleyCandidateIDs
            }))
        }
        if !isSpokenWord, !store.isLiveRadio {
            playback.append(.init(id: "medleyLength", icon: "timer", label: String(localized: "medley_segment_length"),
                                  run: { showMedleySettings = true }))
        }
        // 播放时间段:设过时一块磁贴就地开关(下面写着时间段),另一块进编辑页;
        // 没设过时只有「设置播放时间段…」。
        if let id = store.currentSongID, !isSpokenWord, !store.isLiveRadio, !store.isMedleyActive,
           let song = store.library.song(id: id), store.supportsPlaybackRange(for: song) {
            let rangeStore = SongPlaybackRangeStore.shared
            if let range = rangeStore.range(for: song) {
                playback.append(.init(
                    id: "playbackRange", icon: "selection.pin.in.out",
                    label: String(localized: "playback_range_title") + "\n" + SongPlaybackRangePolicy.rangeLabel(range),
                    on: range.isEnabled,
                    run: { rangeStore.setEnabled(!range.isEnabled, for: song) }
                ))
                playback.append(.init(id: "playbackRangeEdit", icon: "slider.horizontal.3",
                                      label: String(localized: "playback_range_edit"),
                                      run: { playbackRangeTarget = TVSongMatchTarget(id: id) }))
            } else {
                playback.append(.init(id: "playbackRangeSet", icon: "selection.pin.in.out",
                                      label: String(localized: "playback_range_set"),
                                      run: { playbackRangeTarget = TVSongMatchTarget(id: id) }))
            }
        }
        // 随机时连播(#335):一块磁贴一边,下面写着相邻那首的歌名,就地开关。
        if let id = store.currentSongID, !isSpokenWord, !store.isLiveRadio {
            for direction in ShuffleLinkDirection.allCases {
                guard let title = store.shuffleLinkNeighborTitle(id, direction) else { continue }
                let label = direction == .next
                    ? String(localized: "shuffle_link_next_long")
                    : String(localized: "shuffle_link_previous_long")
                playback.append(.init(
                    id: "shuffleLink.\(direction.rawValue)",
                    icon: direction == .next ? "forward.end" : "backward.end",
                    label: label + "\n" + title,
                    on: store.isShuffleLinked(id, direction),
                    run: { store.toggleShuffleLink(id, direction) }
                ))
            }
        }
        if store.currentItemIsAudiobook {
            let repeating = store.isRepeatingCurrentSpokenWordChapter
            playback.append(.init(
                id: "repeatChapter",
                icon: "repeat.1",
                label: String(localized: "spoken_word_repeat_chapter"),
                on: repeating,
                run: { store.toggleSpokenWordChapterRepeat() }
            ))
        }
        playback.append(.init(id: "sleep", icon: "moon.zzz.fill",
                              label: store.sleepTimerMinutes > 0
                                  ? PMString("ext.tv.options.sleepActive", store.sleepTimerMinutes)
                                  : store.sleepStopAfterItemID != nil && !isSpokenWord
                                      ? String(localized: "sleep_at_track_end")
                                      : PMString("ext.tv.options.sleepTimer"),
                              on: sleepOn,
                              run: { store.cycleSleepTimer() }))

        var goTo: [Action] = []
        if let onGoTo, !isSpokenWord, !store.isLiveRadio {
            // 与长按封面、播放页货架同一套名字和图标。
            for tab in TVPlayerShelfTab.goToDestinations
            where tab != .upNext || !store.queueUpNextIDs.isEmpty {
                goTo.append(.init(id: "goTo.\(tab.rawValue)", icon: tab.systemImage, label: tab.title, run: {
                    onGoTo(tab)
                    dismiss()
                }))
            }
        }

        return [
            OptionSection(id: "song", title: PMString("ext.tv.options.section.song"), actions: song),
            OptionSection(id: "lyrics", title: String(localized: "lyrics_title"), actions: lyrics),
            OptionSection(id: "playback", title: PMString("ext.tv.options.section.playback"), actions: playback),
            OptionSection(id: "goTo", title: PMString("ext.tv.options.section.goTo"), actions: goTo),
        ].filter { !$0.actions.isEmpty }
    }

    var body: some View {
        let np = store.nowPlaying
        let playing = store.nowPlayingItemText
        let colors = store.nowPlayingPresentationColors
        ZStack {
            TVModalDimScrim(tint: colors.primary, tint2: colors.secondary)

            GeometryReader { geometry in
                HStack(alignment: .top, spacing: 40) {
                    VStack(alignment: .leading, spacing: 0) {
                        TVEyebrow(text: PMString("ext.tv.options.eyebrow")).padding(.bottom, 20)
                        Group {
                            if store.currentPodcastEpisodeID != nil {
                                TVPodcastArtwork(url: np.coverRef.flatMap(URL.init(string:)), side: 300, radius: 18)
                            } else {
                                TVArtworkView(coverKey: np.albumID, artist: np.artist, album: np.album,
                                              songID: np.songID, coverRef: np.coverRef,
                                              tint: colors.primary, tint2: colors.secondary,
                                              glyph: np.glyph, size: 300, radius: 18)
                            }
                        }
                        Text(verbatim: playing.title).tvFont(size: 36, weight: .bold, relativeTo: .title2)
                            .foregroundStyle(TVColor.text)
                            .lineLimit(2)
                            .padding(.top, 24)
                        Text(verbatim: playing.subtitle).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                            .padding(.top, 6)
                        if !playing.detail.isEmpty {
                            Text(verbatim: playing.detail).tvFont(.meta).foregroundStyle(TVColor.textFaint)
                                .lineLimit(1)
                                .padding(.top, 4)
                        }
                        if let song = store.library.song(id: np.songID),
                           let name = song.displayAlbumArtistName(configuration: store.library.artistNameConfiguration) {
                            Text(verbatim: String(localized: "album_metadata_album_artist") + " · " + name)
                                .tvFont(.meta).foregroundStyle(TVColor.textMuted)
                                .lineLimit(2)
                                .padding(.top, 4)
                        }
                    }
                    .frame(width: 300, alignment: .leading)

                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 34) {
                            ForEach(sections) { section in
                                VStack(alignment: .leading, spacing: 16) {
                                    TVEyebrow(text: section.title)
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 22)], spacing: 22) {
                                        ForEach(section.actions) { TVPlayerOptionButton(action: $0, focusBinding: $focusedActionID) }
                                    }
                                }
                                .focusSection()
                            }
                        }
                        .padding(20)
                    }
                    .defaultFocus($focusedActionID, sections.first?.actions.first?.id)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(48)
                .frame(maxWidth: 1500, alignment: .leading)
                .frame(height: min(820, geometry.size.height - 64), alignment: .top)
                .tvPanel(radius: 28)
                .tvModalCardEntrance()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .padding(.horizontal, 60)
        }
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedleyIDs))
        .task(id: store.nowPlaying.songID) {
            if let song = store.library.song(id: store.nowPlaying.songID) {
                await store.refreshArtworkForFocusedSong(song)
            }
        }
        .onExitCommand { dismiss() }
        .onAppear {
            FullscreenPlayerEffectSync.shared.install()
            #if DEBUG
            // 截图 / 取证:TV_SCREEN=options 配 TV_SCRAPE_DEBUG=match|album 直接打开刮削面板。
            switch ProcessInfo.processInfo.environment["TV_SCRAPE_DEBUG"] {
            case "match":
                // 演示播放态(TV_SCREEN=options)不建队列,取「正在播放」那首。
                let id = store.currentSongID ?? store.nowPlaying.songID
                if !id.isEmpty { matchTarget = TVSongMatchTarget(id: id) }
            case "album":
                if !store.nowPlaying.albumID.isEmpty {
                    albumScrapeTarget = TVSongMatchTarget(id: store.nowPlaying.albumID)
                }
            default: break
            }
            #endif
        }
        .modifier(TVTransportStylePicker(showing: $showsTransportStyles))
        .tvFullScreenCover(isPresented: $showsDSP) { TVSoundView() }
        .tvFullScreenCover(isPresented: $showKaraoke) {
            TVKaraokeStageView()
        }
        .tvFullScreenCover(isPresented: $showMedleySettings) { TVMedleySettingsView() }
        .tvFullScreenCover(item: $matchTarget) { target in
            TVSongMatchView(songID: target.id).environment(store)
        }
        .tvFullScreenCover(item: $albumScrapeTarget) { target in
            TVAlbumScrapeView(albumID: target.id).environment(store)
        }
        .tvFullScreenCover(item: $playbackRangeTarget) { target in
            TVPlaybackRangeEditorView(songID: target.id).environment(store)
        }
    }
}

// MARK: - 歌词翻译

/// 歌词翻译:开关、译成什么、交给谁翻,以及这首歌现在翻成什么样。播放页的翻译键和设置页
/// 都打开它。电视没有系统翻译,翻译方式是离线翻译包、智能翻译与百度翻译三种;智能翻译或
/// 百度翻译没用上时这里说清楚差哪一步,并就地给出解决办法。
struct TVLyricsTranslationPanel: View {
    @Environment(TVStore.self) private var store
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.dismiss) private var dismiss
    /// 从播放页打开时,最上面先说这首歌的翻译情况。
    var showsCurrentSong = true
    @State private var settings = LyricsTranslationSettingsStore.shared
    @State private var showsLanguagePicker = false
    @State private var showsSkippedLanguagePicker = false
    @State private var showsAISettings = false
    @State private var aiSettingsRevision: UInt64 = 0
    @State private var builtInConsent: BuiltInAIConsentRequest?
    @State private var pendingRemoval: LocalLyricsTranslationModel.Pack?
    private var controller: TVLyricsTranslationController { .shared }
    private var local: LocalLyricsTranslationService { .shared }

    private var offersSmartTranslation: Bool { intelligence.shouldExposeRemoteConfiguration }
    private var usesSmartTranslation: Bool {
        offersSmartTranslation && settings.mode == .intelligentWithSystemFallback
    }
    private var usesBaidu: Bool { settings.mode == .baidu }
    private var targetCodes: [String] {
        LyricsTranslationSettingsStore.tvTargetLanguages(intelligent: usesSmartTranslation || usesBaidu)
    }
    private var target: String {
        LyricsTranslationSettingsStore.target(settings.targetLanguageCode, within: targetCodes)
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    if showsCurrentSong { currentSongSection }
                    preferencesSection
                    if settings.isEnabled, usesSmartTranslation { smartSection }
                    if settings.isEnabled, usesBaidu { baiduSection }
                    if settings.isEnabled { offlineSection }
                }
                .frame(maxWidth: 1240, alignment: .leading)
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
                .frame(maxWidth: .infinity)
            }
            .disabled(pendingRemoval != nil)

            if let pendingRemoval {
                removalConfirmation(pendingRemoval)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .foregroundStyle(TVColor.text)
        .animation(.easeInOut(duration: 0.2), value: pendingRemoval)
        .onExitCommand {
            if pendingRemoval != nil {
                pendingRemoval = nil
            } else {
                dismiss()
            }
        }
        .task { await local.refreshAvailability() }
        .builtInAIConsentSheet($builtInConsent)
        .tvFullScreenCover(isPresented: $showsLanguagePicker) {
            TVLyricsTranslationLanguagePicker(codes: targetCodes, selected: target) { code in
                settings.targetLanguageCode = code
            }
        }
        .tvFullScreenCover(isPresented: $showsSkippedLanguagePicker) {
            TVLyricsTranslationSkippedLanguagesPicker(target: target)
        }
        .tvFullScreenCover(isPresented: $showsAISettings, onDismiss: {
            // 在智能功能里换了服务、开了内置 AI 或允许了发送:这首歌按新的设置重翻。
            if intelligence.settingsStore.revision != aiSettingsRevision {
                controller.retranslateCurrentLyrics()
            }
        }) {
            TVAISettingsView().environment(intelligence)
        }
        .accessibilityIdentifier("tv.lyricsTranslation.panel")
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text("lyrics_translation_title").tvFont(.pageTitle)
                if showsCurrentSong, !store.nowPlaying.title.isEmpty {
                    Text(verbatim: store.nowPlayingItemText.title)
                        .tvFont(.body)
                        .foregroundStyle(TVColor.textMuted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            TVPillButton(title: String(localized: "done"), systemImage: "xmark") { dismiss() }
        }
        .padding(.bottom, 28)
    }

    // MARK: 这首歌

    @ViewBuilder
    private var currentSongSection: some View {
        let songID = store.currentSongID
        TVAISection(title: PMString("ext.tv.options.section.song")) {
            if !settings.isEnabled {
                TVAINoteRow(
                    icon: "character.bubble",
                    tint: TVColor.textFaint,
                    text: String(localized: "lyrics_translation_off_status")
                )
            } else if !controller.hasLyrics(forSongID: songID) {
                TVAINoteRow(icon: "text.quote", tint: TVColor.textFaint, text: String(localized: "no_lyrics"))
            } else {
                let activity = controller.activitySongID == songID ? controller.activity : .idle
                TVAINoteRow(
                    icon: activity.systemImage,
                    tint: activity.tint,
                    text: activity.statusText ?? String(localized: "lyrics_translation_preparing")
                )
                if case .needsModel(let pack) = activity {
                    TVAIDivider()
                    packRow(pack)
                }
                if let issue = controller.intelligentIssue, controller.activitySongID == songID {
                    TVAIDivider()
                    TVAINoteRow(icon: issue.systemImage, tint: TVColor.warn, text: issue.explanation)
                    if case .notReady(let readiness) = issue {
                        fixRow(for: readiness)
                    }
                }
            }
        }
    }

    // MARK: 设置

    private var preferencesSection: some View {
        TVAISection(title: String(localized: "lyrics_translation_preferences_section")) {
            TVAIToggleRow(
                icon: "character.bubble",
                title: String(localized: "lyrics_translation_enabled"),
                isOn: Binding(
                    get: { settings.isEnabled },
                    set: { enabled in
                        if enabled { settings.targetLanguageCode = target }
                        settings.isEnabled = enabled
                    }
                )
            )
            .accessibilityIdentifier("tv.lyricsTranslation.enabled")
            TVAIDivider()
            TVAIToggleRow(
                icon: "text.bubble",
                title: String(localized: "lyrics_bundled_translation_shown"),
                isOn: Binding(
                    get: { settings.showsBundledTranslations },
                    set: { settings.showsBundledTranslations = $0 }
                )
            )
            .accessibilityIdentifier("tv.lyricsTranslation.bundled")
            if settings.isEnabled {
                TVAIDivider()
                TVAIActionRow(
                    icon: "globe",
                    title: String(localized: "lyrics_translation_target"),
                    value: Self.languageName(target)
                ) {
                    showsLanguagePicker = true
                }
                .accessibilityIdentifier("tv.lyricsTranslation.target")
                TVAIDivider()
                TVAIActionRow(
                    icon: "text.badge.xmark",
                    title: String(localized: "lyrics_translation_skipped_languages"),
                    value: LyricsTranslationSettingsStore.skippedLanguagesSummary(
                        settings.skippedSourceLanguageCodes,
                        targetLanguageCode: target,
                        displayName: { Self.languageName($0) }
                    )
                ) {
                    showsSkippedLanguagePicker = true
                }
                .accessibilityIdentifier("tv.lyricsTranslation.skippedLanguages")
                TVAIDivider()
                TVAIActionRow(
                    icon: modeIcon,
                    title: String(localized: "lyrics_translation_mode"),
                    value: modeTitle,
                    trailing: "arrow.left.arrow.right"
                ) {
                    cycleMode()
                }
                .accessibilityIdentifier("tv.lyricsTranslation.mode")
                TVAIDivider()
                TVAINoteRow(
                    icon: "info.circle",
                    tint: TVColor.textFaint,
                    text: modeFooter
                )
            }
        }
    }

    /// 能选的方式:离线翻译包、(这个地区有智能服务时)智能翻译、百度翻译。电视上 `.system` 就是离线翻译包。
    private var offeredModes: [LyricsTranslationMode] {
        offersSmartTranslation ? [.system, .intelligentWithSystemFallback, .baidu] : [.system, .baidu]
    }

    private var currentMode: LyricsTranslationMode {
        usesSmartTranslation ? .intelligentWithSystemFallback : (usesBaidu ? .baidu : .system)
    }

    private var modeTitle: String {
        switch currentMode {
        case .intelligentWithSystemFallback: String(localized: "lyrics_translation_mode_smart")
        case .baidu: String(localized: "lyrics_translation_mode_baidu")
        case .system: String(localized: "lyrics_translation_mode_offline")
        }
    }

    private var modeIcon: String {
        switch currentMode {
        case .intelligentWithSystemFallback: "sparkles"
        case .baidu: "character.bubble"
        case .system: "character.book.closed"
        }
    }

    private var modeFooter: String {
        switch currentMode {
        case .intelligentWithSystemFallback: String(localized: "lyrics_translation_tv_mode_smart_footer")
        case .baidu: String(localized: "lyrics_translation_tv_mode_baidu_footer")
        case .system: String(localized: "lyrics_translation_tv_mode_offline_footer")
        }
    }

    /// 点一下换到下一种方式。
    private func cycleMode() {
        let modes = offeredModes
        let index = modes.firstIndex(of: currentMode) ?? 0
        setMode(modes[(index + 1) % modes.count])
    }

    private func setMode(_ mode: LyricsTranslationMode) {
        // 离线翻译包只覆盖几种语言:换回它时目标语言跟着落到它能译的那几种里。
        let codes = LyricsTranslationSettingsStore.tvTargetLanguages(intelligent: mode != .system)
        let newTarget = LyricsTranslationSettingsStore.target(settings.targetLanguageCode, within: codes)
        if newTarget != settings.targetLanguageCode { settings.targetLanguageCode = newTarget }
        settings.mode = mode
    }

    // MARK: 百度翻译

    /// 电视上不填 APP ID 和密钥(遥控器输长串太累):用 iPhone、iPad 或 Mac 上填好的那一份,
    /// 经 iCloud 钥匙串同步过来,或者随扫码直传带过来。
    private var baiduSection: some View {
        TVAISection(title: String(localized: "lyrics_translation_mode_baidu")) {
            let account = BaiduTranslateAccount.shared
            if let masked = account.maskedAppID {
                TVAINoteRow(
                    icon: "checkmark.circle.fill",
                    tint: TVColor.ok,
                    text: String(format: String(localized: "baidu_translate_status_ready_format"), masked)
                )
                if let lastError = account.lastError {
                    TVAIDivider()
                    TVAINoteRow(icon: "exclamationmark.circle", tint: TVColor.warn, text: lastError)
                }
            } else {
                TVAINoteRow(
                    icon: "exclamationmark.circle",
                    tint: TVColor.warn,
                    text: String(localized: "baidu_translate_tv_needs_setup")
                )
                TVAIDivider()
                TVAIActionRow(
                    icon: "arrow.clockwise",
                    title: String(localized: "baidu_translate_tv_check_again")
                ) {
                    account.reload()
                    controller.retranslateCurrentLyrics()
                }
            }
            TVAIDivider()
            TVAINoteRow(
                icon: "info.circle",
                tint: TVColor.textFaint,
                text: String(localized: "baidu_translate_privacy_footer")
            )
        }
        .onAppear { BaiduTranslateAccount.shared.reload() }
    }

    // MARK: 智能翻译

    private var smartSection: some View {
        TVAISection(title: String(localized: "lyrics_translation_mode_smart")) {
            let readiness = intelligence.lyricsAITranslationReadiness
            if readiness == .ready {
                TVAINoteRow(
                    icon: "checkmark.circle.fill",
                    tint: TVColor.ok,
                    text: String(localized: "lyrics_translation_ai_ready")
                )
            } else {
                TVAINoteRow(
                    icon: "exclamationmark.circle",
                    tint: TVColor.warn,
                    text: TVLyricsTranslationController.IntelligentIssue.notReady(readiness).explanation
                )
                fixRow(for: readiness)
            }
            TVAIDivider()
            TVAIActionRow(
                icon: "arrow.triangle.branch",
                title: String(localized: "ai_route_label"),
                subtitle: String(localized: "ai_settings_title")
            ) {
                openAISettings()
            }
            .accessibilityIdentifier("tv.lyricsTranslation.aiSettings")
        }
    }

    /// 智能翻译差的那一步,就地解决。
    @ViewBuilder
    private func fixRow(for readiness: LyricsAITranslationReadiness) -> some View {
        switch readiness {
        case .needsBuiltInConsent:
            TVAIDivider()
            TVAIActionRow(
                icon: "hand.raised",
                title: String(localized: "ai_consent_pending_action")
            ) {
                builtInConsent = BuiltInAIConsentRequest {
                    TVLyricsTranslationController.shared.retranslateCurrentLyrics()
                }
            }
        case .needsRemoteConsent:
            TVAIDivider()
            TVAIActionRow(
                icon: "paperplane",
                title: String(localized: "lyrics_translation_ai_allow_sending")
            ) {
                do {
                    try intelligence.grantRemoteConsent()
                } catch {
                    return
                }
                controller.retranslateCurrentLyrics()
            }
        case .noService:
            TVAIDivider()
            TVAIActionRow(
                icon: "sparkles",
                title: String(localized: "ai_settings_title")
            ) {
                openAISettings()
            }
        case .ready, .regionUnavailable:
            EmptyView()
        }
    }

    private func openAISettings() {
        aiSettingsRevision = intelligence.settingsStore.revision
        showsAISettings = true
    }

    // MARK: 离线翻译包

    private var offlineSection: some View {
        TVAISection(title: String(localized: "lyrics_translation_local_section")) {
            let packs = LocalLyricsTranslationModel.Pack.allCases.filter {
                local.modelState(for: $0) != .unsupportedSystem
            }
            if packs.isEmpty {
                TVAINoteRow(
                    icon: "info.circle",
                    tint: TVColor.textFaint,
                    text: String(localized: "lyrics_translation_offline_unavailable_system")
                )
            }
            ForEach(Array(packs.enumerated()), id: \.element) { index, pack in
                if index > 0 { TVAIDivider() }
                packRow(pack)
            }
            // 翻译包下不来(App Store 那边暂时不给)时,能换智能翻译就给一键换过去。
            if offersSmartTranslation, currentMode == .system,
               packs.contains(where: { local.modelState(for: $0) == .failed }) {
                TVAIDivider()
                TVAIActionRow(
                    icon: "sparkles",
                    title: String(localized: "lyrics_translation_offline_failed_try_smart"),
                    trailing: "arrow.left.arrow.right"
                ) {
                    setMode(.intelligentWithSystemFallback)
                }
            }
            TVAIDivider()
            TVAINoteRow(
                icon: "info.circle",
                tint: TVColor.textFaint,
                text: String(localized: "lyrics_translation_tv_offline_footer")
            )
        }
    }

    private func packRow(_ pack: LocalLyricsTranslationModel.Pack) -> some View {
        let state = local.modelState(for: pack)
        let status: String
        let trailing: String
        switch state {
        case .ready:
            status = String(localized: "lyrics_translation_local_ready")
            trailing = "trash"
        case .downloading(let fraction):
            status = fraction.formatted(.percent.precision(.fractionLength(0)))
            trailing = "hourglass"
        case .failed:
            status = local.modelFailureReason(for: pack) ?? String(localized: "lyrics_translation_local_retry")
            trailing = "arrow.clockwise"
        case .notDownloaded, .unsupportedSystem:
            status = String(
                format: String(localized: "lyrics_translation_local_download_size_format"),
                ByteCountFormatter.string(fromByteCount: pack.approximateDownloadBytes, countStyle: .file)
            )
            trailing = "arrow.down.circle"
        }
        return TVAIActionRow(
            icon: "character.book.closed",
            title: String(localized: String.LocalizationValue(pack.pairsKey)),
            value: status,
            trailing: trailing
        ) {
            switch state {
            case .notDownloaded, .failed:
                local.downloadModel(pack)
            case .ready:
                pendingRemoval = pack
            case .downloading, .unsupportedSystem:
                break
            }
        }
        .accessibilityIdentifier("tv.lyricsTranslation.pack.\(pack.rawValue)")
    }

    private func removalConfirmation(_ pack: LocalLyricsTranslationModel.Pack) -> some View {
        ZStack {
            TVColor.bg.opacity(0.62).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                Text("lyrics_translation_local_remove_confirm").tvFont(.sectionTitle)
                Text(verbatim: String(localized: String.LocalizationValue(pack.pairsKey)))
                    .tvFont(.body)
                    .foregroundStyle(TVColor.textMuted)
                HStack(spacing: 18) {
                    TVPillButton(
                        title: String(localized: "lyrics_translation_local_remove"),
                        systemImage: "trash",
                        style: .solid
                    ) {
                        pendingRemoval = nil
                        Task { await local.removeModel(pack) }
                    }
                    TVPillButton(title: String(localized: "cancel"), systemImage: "xmark") {
                        pendingRemoval = nil
                    }
                }
            }
            .padding(36)
            .frame(width: 780, alignment: .leading)
            .tvPanel(radius: 22)
        }
    }

    static func languageName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }
}

/// 「不翻译的语言」:按一下勾上或取消,勾上的语言歌词保持原文。目标语言本来就不翻译,不列出来。
struct TVLyricsTranslationSkippedLanguagesPicker: View {
    let target: String
    @State private var settings = LyricsTranslationSettingsStore.shared
    @Environment(\.dismiss) private var dismiss

    private var codes: [String] {
        let listed = LyricsTranslationSettingsStore.availableTargetLanguages.map(\.code)
        let extra = settings.skippedSourceLanguageCodes.filter { !listed.contains($0) }
        return (listed + extra).filter {
            !LyricTranslationGroupingPolicy.representsSameTranslationLanguage($0, target)
        }
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 24) {
                        Text("lyrics_translation_skipped_languages").tvFont(.pageTitle)
                        Spacer(minLength: 0)
                        TVPillButton(title: String(localized: "done"), systemImage: "xmark") { dismiss() }
                    }
                    .padding(.bottom, 28)
                    TVAISection(title: String(localized: "lyrics_translation_skipped_languages_section")) {
                        ForEach(Array(codes.enumerated()), id: \.element) { index, code in
                            if index > 0 { TVAIDivider() }
                            let isSkipped = settings.isSourceLanguageSkipped(code)
                            TVAIActionRow(
                                icon: "globe",
                                title: TVLyricsTranslationPanel.languageName(code),
                                trailing: isSkipped ? "checkmark" : "circle",
                                tint: isSkipped ? TVColor.brand : TVColor.text
                            ) {
                                settings.setSourceLanguage(code, skipped: !isSkipped)
                            }
                        }
                        TVAIDivider()
                        TVAINoteRow(
                            icon: "info.circle",
                            tint: TVColor.textFaint,
                            text: String(localized: "lyrics_translation_skipped_languages_footer")
                        )
                    }
                }
                .frame(maxWidth: 1000, alignment: .leading)
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(TVColor.text)
        .onExitCommand { dismiss() }
    }
}

/// 「翻译为」的选择页:一屏列出能选的语言,选中即返回。
struct TVLyricsTranslationLanguagePicker: View {
    let codes: [String]
    let selected: String
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 24) {
                        Text("lyrics_translation_target").tvFont(.pageTitle)
                        Spacer(minLength: 0)
                        TVPillButton(title: String(localized: "done"), systemImage: "xmark") { dismiss() }
                    }
                    .padding(.bottom, 28)
                    TVAISection(title: String(localized: "lyrics_translation_target_language")) {
                        ForEach(Array(codes.enumerated()), id: \.element) { index, code in
                            if index > 0 { TVAIDivider() }
                            let isSelected = LyricTranslationGroupingPolicy
                                .representsSameTranslationLanguage(code, selected)
                            TVAIActionRow(
                                icon: "globe",
                                title: TVLyricsTranslationPanel.languageName(code),
                                trailing: isSelected ? "checkmark" : "circle",
                                tint: isSelected ? TVColor.brand : TVColor.text
                            ) {
                                onSelect(code)
                                dismiss()
                            }
                        }
                    }
                }
                .frame(maxWidth: 1000, alignment: .leading)
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(TVColor.text)
        .onExitCommand { dismiss() }
    }
}
#endif
