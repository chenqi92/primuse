#if os(tvOS)
import Intents
import SwiftUI
import PrimuseKit

private var tvDebugShowsEffectPicker: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "effectPicker"
    #else
    false
    #endif
}

private var tvDebugShowsThemePicker: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "themePicker"
    #else
    false
    #endif
}

/// 截图:TV_SCREEN=playerBackdrop 直接打开「播放页背景」。
private var tvDebugShowsBackdropSettings: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "playerBackdrop"
    #else
    false
    #endif
}

/// 截图:TV_SCREEN=diagnostics 直接打开「诊断报告」。
private var tvDebugShowsDiagnostics: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "diagnostics"
    #else
    false
    #endif
}

/// 截图:TV_SCREEN=scrobble 直接打开「听歌记录」。
private var tvDebugShowsScrobbleSettings: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "scrobble"
    #else
    false
    #endif
}

/// 截图 / 取证:TV_SCREEN=settings 配 TV_SCRAPE_DEBUG=settings 直接打开刮削设置。
private var tvDebugShowsScraperSettings: Bool {
    #if DEBUG
    ProcessInfo.processInfo.environment["TV_SCRAPE_DEBUG"] == "settings"
    #else
    false
    #endif
}

struct TVSettingsView: View {
    @State private var replayGain = TVReplayGainSettings.shared
    @AppStorage(PlayerAppearancePreferences.showsReplayGainBadgeKey)
    private var showsReplayGainBadge = PlayerAppearancePreferences.showsReplayGainBadgeByDefault
    @AppStorage(TVRemoteShortcutPreferences.multiPressEnabledKey)
    private var remoteMultiPressShortcutsEnabled = TVRemoteShortcutPreferences.multiPressEnabledDefault
    @AppStorage(TVRemoteShortcutPreferences.triplePressEnabledKey)
    private var remoteTriplePressShortcutEnabled = TVRemoteShortcutPreferences.triplePressEnabledDefault
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    @AppStorage(WordLyricsDiscoveryPreferences.enabledKey)
    private var exploresWordLyrics = WordLyricsDiscoveryPreferences.enabledByDefault
    @AppStorage(WordLyricsDiscoveryPreferences.showsActivityKey)
    private var showsActivity = WordLyricsDiscoveryPreferences.showsActivityByDefault
    @Environment(TVStore.self) private var store
    @Environment(TVAppearanceState.self) private var appearanceState
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onNavigate: (TVRoot.Tab) -> Void = { _ in }
    @AppStorage("tvAutoSync") private var autoSync = true
    /// 与 iOS / macOS 同一个键、同一个默认值。CloudKit 在账号退出或切换时会把它
    /// 强制关掉,Apple TV 上必须有地方能再打开。
    @AppStorage(CloudSyncChannel.masterDefaultsKey) private var iCloudSyncEnabled = true
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.colorModeKey)
    private var themeColorModeRawValue = AppThemePreferences.colorMode().rawValue
    @AppStorage(AppThemePreferences.coverDrivenAmbientKey)
    private var coverDrivenAmbient = AppThemePreferences.defaultCoverDrivenAmbient
    @AppStorage(AppThemePreferences.ambientStrengthKey)
    private var ambientStrength = AppThemePreferences.defaultAmbientStrength
    @AppStorage(FullscreenPlayerEffect.storageKey)
    private var immersiveEffectRawValue = FullscreenPlayerEffect.defaultValue.rawValue
    @AppStorage(ImmersiveLyricsMotionSettings.storageKey)
    private var lyricsMotionEnabled = ImmersiveLyricsMotionSettings.defaultValue
    @AppStorage(MissingArtworkStyle.storageKey) private var missingArtworkStyle = MissingArtworkStyle.standard.rawValue
    @State private var showsDefaultArtworkPicker = false
    @AppStorage(PlayerAppearancePreferences.animatedArtworkEnabledKey)
    private var animatedArtworkEnabled = PlayerAppearancePreferences.animatedArtworkEnabledByDefault
    /// 和 iPhone、Mac 同一个键,经 iCloud 键值同步(启动时在 App 里登记)。
    @AppStorage(PlayerAppearancePreferences.simulatesWordLyricsKey)
    private var simulatesWordLyrics = PlayerAppearancePreferences.simulatesWordLyricsByDefault
    @AppStorage(PlayerAppearancePreferences.showsLyricsInterludeKey)
    private var showsLyricsInterlude = PlayerAppearancePreferences.showsLyricsInterludeByDefault
    @AppStorage(PlayerAppearancePreferences.showsLyricsInterludeAlwaysKey)
    private var showsLyricsInterludeAlways = PlayerAppearancePreferences.showsLyricsInterludeAlwaysByDefault
    @AppStorage(PlayerAppearancePreferences.showsAlbumInSubtitleKey)
    private var showsAlbumInSubtitle = PlayerAppearancePreferences.showsAlbumInSubtitleByDefault
    @AppStorage(TVStore.autoContinueSimilarKey) private var autoContinueSimilar = true
    @AppStorage(TVStore.previousRestartsCurrentSongKey) private var previousRestartsCurrentSong = true
    @AppStorage(TVStore.spokenWordSmartRewindEnabledKey)
    private var spokenWordSmartRewind = SpokenWordSmartRewindPolicy.enabledByDefault
    @AppStorage(TVStore.spokenWordSmartRewindLimitKey)
    private var spokenWordSmartRewindLimit = SpokenWordSmartRewindPolicy.defaultLimit
    @AppStorage(TVStore.shufflePreferenceKey) private var shufflePreferenceRawValue = ShufflePreference.defaultValue.rawValue
    @AppStorage(TVAudioEngine.matchSongSampleRateKey) private var matchSongSampleRate = false
    @AppStorage(TVHomeSceneRow.nightSleepTimerKey) private var nightSceneSleepTimer = true
    @AppStorage(LibraryReviewPreferences.enabledKey)
    private var ratingsAndCommentsEnabled = false
    @AppStorage(DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
    private var showsDislikedPlaylist = DislikedSongsPlaylistPolicy.showsInPlaylistListByDefault
    @AppStorage(LikeSymbolStyle.storageKey) private var likeSymbolStyle = LikeSymbolStyle.defaultValue
    @AppStorage(ServerSearchFeatureSettings.enabledKey)
    private var serverSearchEnabled = false
    @State private var showsEffectPicker = tvDebugShowsEffectPicker
    @State private var showsThemePicker = tvDebugShowsThemePicker
    @State private var showsAppIconPicker = false
    @State private var showsHiddenAppIcons = false
    @State private var iconEasterEgg = AppIconEasterEggTrigger()
    @State private var showsAISettings = false
    @State private var showsDiagnostics = tvDebugShowsDiagnostics
    /// 诊断模式开着时「诊断报告」那一行写「已启用」,提醒还在多记日志。
    @State private var diagnosticModeActive = FileLogger.isDiagnosticModeActive
    @State private var siriAuthorization = TVSiriAuthorizationRuntime.status
    @State private var showsMetadata = false
    /// 删逐字对齐模型前先确认，和 iPhone、Mac 一样：删了要重新下载。
    @State private var confirmsWordAlignmentModelRemoval = false
    @State private var showsScraperSettings = tvDebugShowsScraperSettings
    @State private var showsScrobbleSettings = tvDebugShowsScrobbleSettings
    @State private var showsCommentSettings = false
    @State private var showsMedleySettings = false
    @State private var showsTabBarSettings = false
    @State private var showsHomeSectionsSettings = false
    @AppStorage(TVHomeSectionConfiguration.storageKey) private var homeSectionsRawValue = ""
    @State private var showsBackdropSettings = tvDebugShowsBackdropSettings
    @State private var backdropSettings = PlayerBackdropSettingsStore.shared
    @State private var showsBackdropCache = false
    @State private var backdropCache = TVAlbumBackdropCache.shared
    @AppStorage(TVTabBarConfiguration.storageKey) private var tabBarConfigurationRawValue = ""
    @State private var isSyncing = false
    @State private var syncMsg: String?
    @State private var artistNameSettings = ArtistNameSettingsStore.shared
    @AppStorage(GenreSplitPreference.storageKey) private var genreSeparatorsRaw = 0

    private func genreSeparatorBinding(_ option: GenreSeparatorOptions) -> Binding<Bool> {
        Binding(
            get: { GenreSeparatorOptions(rawValue: genreSeparatorsRaw).contains(option) },
            set: { isOn in
                var options = GenreSeparatorOptions(rawValue: genreSeparatorsRaw)
                if isOn { options.insert(option) } else { options.remove(option) }
                genreSeparatorsRaw = options.rawValue
            }
        )
    }
    @State private var translationSettings = LyricsTranslationSettingsStore.shared
    @State private var romanizationSettings = LyricsRomanizationSettingsStore.shared
    @State private var googleRomanizationAccount = GoogleCloudRomanizationAccount.shared
    @State private var showsTranslationPanel = false
    @State private var appleMusic = TVAppleMusicCatalog()
    /// 焦点停在哪一行。行在得到焦点时写它,只有右栏的说明卡读它:整页 body 不随焦点重算。
    @State private var focusContext = TVSettingsFocusContext()

    private var immersiveEffect: FullscreenPlayerEffect {
        FullscreenPlayerEffect(rawValue: immersiveEffectRawValue) ?? .defaultValue
    }

    private var version: String { TVSettingsAppInfo.version }
    private var build: String { TVSettingsAppInfo.build }
    private var osVersion: String { TVSettingsAppInfo.osVersion }
    private var libraryStat: String { store.libraryStatText }
    private var syncValue: String {
        if isSyncing { return PMString("ext.tv.settings.syncing") }
        if let syncMsg { return syncMsg }
        // 总开关关着时别再写「点按拉取最新曲库」—— 点了也不会拉。
        return iCloudSyncEnabled
            ? PMString("ext.tv.settings.tapToPull")
            : PMString("ext.tv.settings.syncDisabled")
    }
    private var artistRulesValue: String {
        PMString(
            "artist_name_settings_tv_summary",
            artistNameSettings.configuration.separators.count,
            artistNameSettings.configuration.protectedNames.count
        )
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            // 只有左栏滚动;右栏(遥控提示 + 焦点这一项的说明)固定在屏幕上。
            // 左右留白放在滚动区里面,面板的阴影不会被滚动区裁掉。
            HStack(alignment: .top, spacing: 0) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(PMString("ext.tv.settings.eyebrow"))
                            .tvFont(.pageTitle)
                            .foregroundStyle(TVColor.text)
                            .padding(.bottom, 24)
                        settingsSection(String(localized: "sync")) {
                            toggleRow(
                                "icloud",
                                PMString("ext.tv.settings.icloudSyncEnabled"),
                                note: .app("icloud_sync_footer"),
                                kind: .library,
                                isOn: $iCloudSyncEnabled
                            )
                                .onChange(of: iCloudSyncEnabled) { _, value in
                                    // 只改偏好不生效:引擎要跟着起停,与 iOS 的
                                    // CloudSyncSettingsView 做同一件事。
                                    syncMsg = nil   // 上一次的结果对新状态不再成立
                                    Task { await store.setCloudSyncEnabled(value) }
                                }
                            settingDivider
                            navRow(
                                "icloud.fill",
                                PMString("ext.tv.settings.icloudSync"),
                                syncValue,
                                trailing: "arrow.clockwise",
                                note: .app("tv_settings_context_sync_now"),
                                kind: .library,
                                action: sync
                            )
                            settingDivider
                            toggleRow(
                                "arrow.triangle.2.circlepath",
                                PMString("ext.tv.settings.autoSync"),
                                note: .app("tv_settings_context_auto_sync"),
                                kind: .library,
                                isOn: $autoSync
                            )
                        }
                        settingsSection(String(localized: "appearance")) {
                            appearanceRow()
                            settingDivider
                            navRow("app", String(localized: "app_icon"),
                                   AppIconService.shared.availableOptions.first {
                                       $0.id == AppIconService.shared.currentIconID
                                   }?.displayName ?? String(localized: "icon_default"),
                                   note: .app("tv_settings_context_app_icon"),
                                   kind: .appIcon) {
                                showsAppIconPicker = true
                            }
                            settingDivider
                            navRow(
                                "paintpalette.fill",
                                PMString("ext.tv.settings.themeColor"),
                                currentThemeTitle,
                                note: .app("tv_settings_context_theme_color"),
                                kind: .themeColor,
                                action: { showsThemePicker = true }
                            )
                            settingDivider
                            toggleRow(
                                "photo.on.rectangle.angled",
                                PMString("ext.tv.settings.coverColor"),
                                note: .app("tv_settings_context_cover_ambient"),
                                isOn: $coverDrivenAmbient
                            )
                            settingDivider
                            ambientIntensityRow()
                            settingDivider
                            navRow(
                                "photo.on.rectangle",
                                String(localized: "player_backdrop_title"),
                                TVPlayerBackdropSettingsView.title(backdropSettings.settings.source),
                                note: .app("player_backdrop_footer"),
                                kind: .backdrop,
                                action: { showsBackdropSettings = true }
                            )
                            settingDivider
                            navRow(
                                "menubar.rectangle",
                                PMString("ext.tv.settings.tabBar"),
                                tabBarSummary,
                                note: .kit("ext.tv.settings.tabBar.footer"),
                                kind: .tabBar,
                                action: { showsTabBarSettings = true }
                            )
                            settingDivider
                            navRow(
                                "rectangle.grid.1x2",
                                PMString("ext.tv.settings.homeSections"),
                                TVHomeSectionsSettingsView.summary(homeSectionsRawValue),
                                note: .kit("ext.tv.settings.homeSections.footer"),
                                kind: .homeSections,
                                action: { showsHomeSectionsSettings = true }
                            )
                        }
                        settingsSection(String(localized: "playback")) {
                            toggleRow(
                                "waveform",
                                String(localized: "replay_gain"),
                                note: .app("replay_gain_desc"),
                                isOn: $replayGain.enabled
                            )
                            settingDivider
                            toggleRow("waveform", String(localized: "rg_show_badge"),
                                      note: .app("tv_settings_context_rg_badge"), isOn: Binding(
                                get: { showsReplayGainBadge },
                                set: {
                                    showsReplayGainBadge = $0
                                    CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.showsReplayGainBadgeKey)
                                }
                            ))
                            if replayGain.enabled {
                                settingDivider
                                navRow("slider.horizontal.3", String(localized: "rg_mode"),
                                       String(localized: String.LocalizationValue(replayGain.mode.localizationKey)),
                                       trailing: "arrow.triangle.2.circlepath",
                                       note: .app("tv_settings_context_rg_mode")) {
                                    replayGain.mode = Self.next(after: replayGain.mode, in: ReplayGainMode.allCases)
                                }
                                settingDivider
                                preampRow
                            }
                            settingDivider
                            toggleRow(
                                "infinity",
                                String(localized: "auto_continue_similar"),
                                note: .app("auto_continue_similar_footer"),
                                isOn: $autoContinueSimilar
                            )
                            settingDivider
                            // 抽歌偏好按一下换到下一档(#332);随机开着时接下来的歌当场按新偏好重排。
                            navRow(
                                "dice",
                                String(localized: "shuffle_preference_title"),
                                shufflePreference.displayName,
                                trailing: "arrow.triangle.2.circlepath",
                                note: .app("shuffle_preference_footer")
                            ) {
                                store.setShufflePreference(Self.next(after: shufflePreference, in: ShufflePreference.allCases))
                            }
                            .accessibilityIdentifier("tv.playback.shufflePreference")
                            settingDivider
                            toggleRow(
                                "backward.end",
                                String(localized: "previous_restarts_current_song"),
                                detail: String(localized: "previous_restarts_current_song_footer"),
                                isOn: $previousRestartsCurrentSong
                            )
                            settingDivider
                            // 智能回退(#363):有声书、播客停得久,继续时往回退一点。上限按一下换到下一档。
                            toggleRow(
                                "gobackward",
                                String(localized: "spoken_word_smart_rewind"),
                                detail: String(localized: "spoken_word_smart_rewind_desc"),
                                isOn: $spokenWordSmartRewind
                            )
                            if spokenWordSmartRewind {
                                settingDivider
                                navRow(
                                    "clock.arrow.circlepath",
                                    String(localized: "spoken_word_smart_rewind_limit"),
                                    SpokenWordSmartRewindPolicy.limitLabel(
                                        SpokenWordSmartRewindPolicy.clampedLimit(spokenWordSmartRewindLimit)
                                    ),
                                    trailing: "arrow.triangle.2.circlepath",
                                    note: .app("spoken_word_smart_rewind_desc")
                                ) {
                                    spokenWordSmartRewindLimit = Self.next(
                                        after: SpokenWordSmartRewindPolicy.clampedLimit(spokenWordSmartRewindLimit),
                                        in: SpokenWordSmartRewindPolicy.limitChoices
                                    )
                                }
                                .accessibilityIdentifier("tv.playback.smartRewindLimit")
                            }
                            settingDivider
                            toggleRow(
                                "moon.zzz",
                                String(format: String(localized: "listening_scene_night_timer_setting %lld"), ListeningScene.nightSleepTimerMinutes),
                                note: .app("tv_settings_context_night_timer"),
                                isOn: $nightSceneSleepTimer
                            )
                            settingDivider
                            navRow("shuffle", String(localized: "medley_title"),
                                   store.medleyLengthTitle,
                                   note: .app("medley_settings_footer"),
                                   action: { showsMedleySettings = true })
                            settingDivider
                            // 播放时屏幕常亮只在全屏播放画面上起作用,收在这一项打开的沉浸风格里。
                            navRow("sparkles.tv", PMString("ext.tv.settings.immersive"),
                                   immersiveEffect.localizedTitle,
                                   note: .text(immersiveEffect.localizedSubtitle),
                                   action: { showsEffectPicker = true })
                            settingDivider
                            navRow("photo", PMString("default_artwork_title"),
                                   PMString(MissingArtworkStyle(storedValue: missingArtworkStyle).localizationKey),
                                   note: .app("tv_settings_context_default_artwork")) {
                                showsDefaultArtworkPicker = true
                            }
                            settingDivider
                            toggleRow(
                                "photo.stack.fill",
                                PMString("player_animated_artwork"),
                                note: .app("player_animated_artwork_description"),
                                isOn: $animatedArtworkEnabled
                            )
                            settingDivider
                            toggleRow(
                                "square.stack",
                                String(localized: "player_album_in_subtitle"),
                                note: .app("player_album_in_subtitle_description"),
                                isOn: Binding(
                                    get: { showsAlbumInSubtitle },
                                    set: { shows in
                                        showsAlbumInSubtitle = shows
                                        CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.showsAlbumInSubtitleKey)
                                    }
                                )
                            )
                            settingDivider
                            toggleRow(
                                "waveform",
                                String(localized: "output_sr_matching"),
                                detail: String(localized: "tv_output_sr_matching_desc"),
                                isOn: $matchSongSampleRate
                            )
                            settingDivider
                            toggleRow(
                                "playpause.fill",
                                PMString("ext.tv.settings.remoteMultiPress"),
                                detail: PMString("ext.tv.settings.remoteMultiPress.desc"),
                                isOn: $remoteMultiPressShortcutsEnabled
                            )
                            if remoteMultiPressShortcutsEnabled {
                                settingDivider
                                toggleRow(
                                    "backward.end.fill",
                                    PMString("ext.tv.settings.remoteTriplePress"),
                                    detail: PMString("ext.tv.settings.remoteTriplePress.desc"),
                                    isOn: $remoteTriplePressShortcutEnabled
                                )
                            }
                            settingDivider
                            appleMusicRow
                            settingDivider
                            siriRow
                        }
                        lyricsSection
                        lyricsRomanizationSection
                        settingsSection(PMString("ext.tv.settings.library")) {
                            toggleRow(
                                "list.number",
                                String(localized: "library_show_row_numbers"),
                                note: .app("tv_settings_context_row_numbers"),
                                isOn: $showsRowNumbers
                            )
                                .accessibilityIdentifier("library.showRowNumbers")
                            settingDivider
                            toggleRow(
                                "star.bubble",
                                String(localized: "library_review_feature_title"),
                                note: .app("library_review_feature_description"),
                                isOn: $ratingsAndCommentsEnabled
                            )
                            // 评论 API 服务挨着「评分与评论」:看别人的评论和写自己的评论是同一件事,和手机、Mac 一样放一起。
                            settingDivider
                            navRow("bubble.left.and.text.bubble.right", String(localized: "comments_service_title"), TVCommentSettingsView.summary,
                                   note: .app("comments_server_privacy_footer")) {
                                showsCommentSettings = true
                            }
                            .accessibilityIdentifier("tv.settings.comments")
                            settingDivider
                            // 「喜欢」画成心形还是五角星,点一下换另一种。
                            navRow(likeSymbolStyle.filled, String(localized: "like_symbol_style_title"),
                                   String(localized: String.LocalizationValue(likeSymbolStyle.titleKey)),
                                   trailing: "arrow.triangle.2.circlepath", note: .app("like_symbol_style_description")) {
                                likeSymbolStyle = Self.next(after: likeSymbolStyle, in: LikeSymbolStyle.allCases)
                            }
                            .accessibilityIdentifier("tv.settings.likeSymbolStyle")
                            if ServerSearchAvailabilityPolicy.hasSearchableSource(in: store.sourcesStore.sources) {
                                settingDivider
                                toggleRow(
                                    "server.rack",
                                    PMString("ext.tv.settings.serverSearch"),
                                    isOn: $serverSearchEnabled
                                )
                                .accessibilityIdentifier("tv.settings.serverSearch")
                            }
                            settingDivider
                            navRow("arrow.clockwise", String(localized: "metadata"), PMString("tv_metadata_reread"),
                                   note: .kit("tv_metadata_reread_body")) {
                                showsMetadata = true
                            }
                            settingDivider
                            navRow(
                                "wand.and.stars",
                                String(localized: "metadata_scraping"),
                                TVScraperSettingsView.summary(
                                    enabledCount: store.scraperSettings.enabledSources.count
                                ),
                                note: .app("metadata_scraping_desc"),
                                kind: .scraper
                            ) {
                                showsScraperSettings = true
                            }
                            settingDivider
                            // Last.fm / ListenBrainz,和 iPhone、Mac 同一套上报服务。
                            navRow("waveform.path.ecg", String(localized: "scrobble_title"), TVScrobbleSettingsView.summary,
                                   note: .app("scrobble_overall_footer"), kind: .scrobble) {
                                showsScrobbleSettings = true
                            }
                            .accessibilityIdentifier("tv.settings.scrobble")
                            settingDivider
                            navRow("music.note", PMString("ext.tv.settings.library"), libraryStat, kind: .library) { go(.library) }
                            settingDivider
                            infoRow(
                                "person.2",
                                PMString("artist_name_settings_title"),
                                artistRulesValue + " · " + PMString("artist_name_settings_tv_read_only")
                            )
                            settingDivider
                            toggleRow("square.stack", PMString("artist_name_settings_merge_collaborative_albums"),
                                      note: .app("tv_settings_context_merge_collab"), isOn: Binding(
                                get: { artistNameSettings.configuration.mergesCollaborativeAlbums },
                                set: { artistNameSettings.setMergesCollaborativeAlbums($0) }
                            ))
                            settingDivider
                            toggleRow("square.stack", String(localized: "artist_name_settings_merge_same_named_albums"),
                                      note: .app("tv_settings_context_merge_same_name"), isOn: Binding(
                                get: { artistNameSettings.configuration.mergesSameNamedAlbums },
                                set: { artistNameSettings.setMergesSameNamedAlbums($0) }
                            ))
                            settingDivider
                            toggleRow("guitars", PMString("genre_split_slash"), detail: PMString("genre_split_tv_detail"), isOn: genreSeparatorBinding(.slash))
                            settingDivider
                            toggleRow("guitars", PMString("genre_split_comma"), note: .app("genre_split_tv_detail"),
                                      isOn: genreSeparatorBinding(.comma))
                            settingDivider
                            toggleRow("guitars", PMString("genre_split_bar"), note: .app("genre_split_tv_detail"),
                                      isOn: genreSeparatorBinding(.bar))
                            settingDivider
                            navRow("music.note.list", PMString("ext.tv.settings.playlists"),
                                   PMString("ext.tv.countOnly", store.playlistCount), kind: .library) { go(.playlists) }
                            settingDivider
                            toggleRow("hand.thumbsdown", String(localized: "disliked_playlist_show_in_list"),
                                      detail: String(localized: "disliked_playlist_show_in_list_footer"), isOn: $showsDislikedPlaylist)
                            settingDivider
                            navRow("server.rack", PMString("ext.tv.settings.sources"),
                                   PMString("ext.tv.countOnly", store.sourceCount),
                                   note: .app("tv_settings_context_sources"), kind: .sources) { go(.sources) }
                            if intelligence.shouldExposeRemoteConfiguration {
                                settingDivider
                                navRow(
                                    "sparkles",
                                    PMString("ext.tv.settings.intelligence"),
                                    PMString(
                                        intelligence.isSemanticSearchConfigured
                                            ? "ext.tv.settings.intelligence.ready"
                                            : "ext.tv.settings.intelligence.setup"
                                    ),
                                    note: .app("tv_settings_context_intelligence"),
                                    action: { showsAISettings = true }
                                )
                            }
                        }
                        settingsSection(String(localized: "storage_management")) {
                            navRow("photo.stack", String(localized: "player_backdrop_cache_title"),
                                   ByteCountFormatter.string(fromByteCount: backdropCache.usage.reduce(0) { $0 + $1.bytes },
                                                             countStyle: .file),
                                   note: .app("tv_settings_context_backdrop_cache"), kind: .backdropCache) {
                                showsBackdropCache = true
                            }
                            .accessibilityIdentifier("tv.settings.storage.backdropCache")
                        }
                        settingsSection(String(localized: "about")) {
                            navRow("star.bubble", PMString("rate_on_app_store"), "App Store", trailing: "arrow.up.right",
                                   note: .app("tv_settings_context_rate")) {
                                openURL(PrimuseAppStore.reviewURL)
                            }
                            settingDivider
                            navRow(
                                "stethoscope",
                                String(localized: "diagnostics_title"),
                                diagnosticModeActive ? PMString("ext.tv.sources.status.enabled") : "",
                                note: .app("tv_diagnostics_how_body"),
                                kind: .diagnostics
                            ) {
                                showsDiagnostics = true
                            }
                            settingDivider
                            navRow("info.circle", PMString("ext.tv.settings.about"), "\(version) (\(build)) · tvOS \(osVersion)",
                                   trailing: "", kind: .about) {
                                if iconEasterEgg.recordTap() { showsHiddenAppIcons = true }
                            }
                            .accessibilityIdentifier("settings.about.version")
                        }
                    }
                    .padding(TVSettingsLayout.listInsets)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // 行在得到焦点时从环境里取到它;只写不读,左栏不会因焦点变化重算。
                .environment(focusContext)

                TVSettingsSidePanel(context: focusContext)
                    .frame(width: TVSettingsLayout.sideWidth)
                    .padding(TVSettingsLayout.sideInsets)
            }
            .disabled(showsEffectPicker || showsThemePicker)
            .accessibilityHidden(showsEffectPicker || showsThemePicker)

            if showsEffectPicker {
                TVFullscreenEffectPicker(
                    selectedRawValue: $immersiveEffectRawValue,
                    lyricsMotionEnabled: $lyricsMotionEnabled,
                    onDismiss: { showsEffectPicker = false }
                )
                .transition(.opacity)
                .zIndex(10)
            }

            if showsThemePicker {
                TVThemeColorPicker(
                    selectedHex: $accentHex,
                    selectedModeRawValue: $themeColorModeRawValue,
                    onDismiss: { showsThemePicker = false }
                )
                .transition(.opacity)
                .zIndex(11)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: showsEffectPicker)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: showsThemePicker)
        .tvFullScreenCover(isPresented: $showsMedleySettings) { TVMedleySettingsView() }
        .tvFullScreenCover(isPresented: $showsAppIconPicker) { TVAppIconSettingsView() }
        .tvFullScreenCover(isPresented: $showsHiddenAppIcons) { TVAppIconSettingsView(hiddenOnly: true) }
        .onDisappear { iconEasterEgg = AppIconEasterEggTrigger() }
        .tvFullScreenCover(isPresented: $showsTabBarSettings) { TVTabBarSettingsView() }
        .tvFullScreenCover(isPresented: $showsHomeSectionsSettings) {
            TVHomeSectionsSettingsView().environment(intelligence)
        }
        .tvFullScreenCover(isPresented: $showsBackdropSettings) { TVPlayerBackdropSettingsView() }
        .tvFullScreenCover(isPresented: $showsBackdropCache) { TVPlayerBackdropCacheView() }
        .task { await backdropCache.reloadUsage() }
        .tvFullScreenCover(isPresented: $showsAISettings) {
            TVAISettingsView()
                .environment(intelligence)
        }
        .tvFullScreenCover(isPresented: $showsDiagnostics, onDismiss: {
            diagnosticModeActive = FileLogger.isDiagnosticModeActive
        }) {
            TVDiagnosticsView()
                .environment(intelligence)
        }
        .tvFullScreenCover(isPresented: $showsTranslationPanel) {
            TVLyricsTranslationPanel(showsCurrentSong: false)
                .environment(store)
                .environment(intelligence)
        }
        .tvFullScreenCover(isPresented: $showsMetadata) {
            TVMetadataMaintenanceView().environment(store)
        }
        .tvFullScreenCover(isPresented: $showsScraperSettings) {
            TVScraperSettingsView().environment(store)
        }
        .tvFullScreenCover(isPresented: $showsScrobbleSettings) { TVScrobbleSettingsView() }
        .tvFullScreenCover(isPresented: $showsCommentSettings) { TVCommentSettingsView() }
        .preferredColorScheme(appearance.colorScheme)
        .confirmationDialog(PMString("default_artwork_title"), isPresented: $showsDefaultArtworkPicker, titleVisibility: .visible) {
            ForEach(MissingArtworkStyle.allCases, id: \.self) { style in
                Button(PMString(style.localizationKey)) {
                    missingArtworkStyle = style.rawValue
                }
            }
        }
        .confirmationDialog(
            String(localized: "word_alignment_model_remove_confirm"),
            isPresented: $confirmsWordAlignmentModelRemoval,
            titleVisibility: .visible
        ) {
            Button(String(localized: "lyrics_translation_local_remove"), role: .destructive) {
                Task { await WordLyricsAlignmentService.shared.removeModel() }
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        }
        .onExitCommand {
            if showsHiddenAppIcons {
                showsHiddenAppIcons = false
            } else if showsAppIconPicker {
                showsAppIconPicker = false
            } else if showsTabBarSettings {
                showsTabBarSettings = false
            } else if showsHomeSectionsSettings {
                showsHomeSectionsSettings = false
            } else if showsMetadata {
                showsMetadata = false
            } else if showsScraperSettings {
                showsScraperSettings = false
            } else if showsScrobbleSettings {
                showsScrobbleSettings = false
            } else if showsCommentSettings {
                showsCommentSettings = false
            } else if showsTranslationPanel {
                showsTranslationPanel = false
            } else if showsAISettings {
                showsAISettings = false
            } else if showsDiagnostics {
                showsDiagnostics = false
            } else if showsThemePicker {
                showsThemePicker = false
            } else if showsEffectPicker {
                showsEffectPicker = false
            } else {
                dismiss()
            }
        }
        .onAppear {
            FullscreenPlayerEffectSync.shared.install()
            // 用户可能刚在搜索页或 tvOS 设置里改过授权,回来要显示最新状态。
            appleMusic.refreshAuthorization()
        }
    }

    // MARK: Lyrics

    /// 间奏提示点,和歌词翻译。翻译的开关留在这一页;译成什么、离线翻译包还是智能翻译、
    /// 下载翻译包都在面板里,和播放页「歌词翻译」键打开的是同一个。
    @ViewBuilder
    private var lyricsSection: some View {
        settingsSection(String(localized: "Lyrics")) {
            TVLyricsColorSettings()
            settingDivider
            HStack(spacing: 12) {
                toggleRow("text.magnifyingglass", String(localized: "explore_word_lyrics"),
                          note: .app("explore_word_lyrics_footer"), isOn: Binding(
                    get: { exploresWordLyrics },
                    set: { exploresWordLyrics = $0; CloudKVSSync.shared.markChanged(key: WordLyricsDiscoveryPreferences.enabledKey) }
                ))
                // 圈问号和左边的开关说的是同一项,右栏照样显示这一项。
                TVWordLyricsHelpButton(contextEntry: TVSettingsContextEntry(
                    icon: "text.magnifyingglass",
                    title: String(localized: "explore_word_lyrics"),
                    isOn: exploresWordLyrics,
                    note: .app("explore_word_lyrics_footer")
                ))
                    .padding(.trailing, 22)
            }
            settingDivider
            toggleRow("ellipsis.rectangle", String(localized: "player_activity_status"),
                      note: .app("tv_settings_context_activity_status"), isOn: Binding(
                get: { showsActivity },
                set: { showsActivity = $0; CloudKVSSync.shared.markChanged(key: WordLyricsDiscoveryPreferences.showsActivityKey) }
            ))
            settingDivider
            toggleRow(
                "waveform",
                String(localized: "player_simulated_word_lyrics"),
                note: .app("tv_settings_context_simulated_word"),
                isOn: Binding(
                    get: { simulatesWordLyrics },
                    set: {
                        simulatesWordLyrics = $0
                        CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.simulatesWordLyricsKey)
                    }
                )
            )
            if LyricsAlignmentModel.isSystemSupported,
               simulatesWordLyrics || WordLyricsAlignmentService.shared.modelState != .notDownloaded {
                settingDivider
                wordAlignmentModelRow
            }
            settingDivider
            toggleRow(
                "ellipsis",
                String(localized: "player_lyrics_interlude_dots"),
                detail: String(localized: "player_lyrics_interlude_dots_description"),
                isOn: Binding(
                    get: { showsLyricsInterlude },
                    set: { shows in
                        showsLyricsInterlude = shows
                        CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.showsLyricsInterludeKey)
                    }
                )
            )
            if showsLyricsInterlude {
                settingDivider
                toggleRow(
                    "ellipsis.rectangle",
                    String(localized: "player_lyrics_interlude_always"),
                    detail: String(localized: "player_lyrics_interlude_always_description"),
                    isOn: Binding(
                        get: { showsLyricsInterludeAlways },
                        set: { shows in
                            showsLyricsInterludeAlways = shows
                            CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.showsLyricsInterludeAlwaysKey)
                        }
                    )
                )
            }
            settingDivider
            toggleRow(
                "character.bubble",
                String(localized: "lyrics_translation_enabled"),
                note: .app("lyrics_translation_overall_footer"),
                isOn: Binding(
                    get: { translationSettings.isEnabled },
                    set: { enabled in
                        if enabled {
                            let codes = LyricsTranslationSettingsStore.tvTargetLanguages(
                                intelligent: usesSmartLyricsTranslation
                            )
                            translationSettings.targetLanguageCode = LyricsTranslationSettingsStore.target(
                                translationSettings.targetLanguageCode,
                                within: codes
                            )
                        }
                        translationSettings.isEnabled = enabled
                    }
                )
            )
            if translationSettings.isEnabled {
                settingDivider
                navRow(
                    "slider.horizontal.3",
                    String(localized: "lyrics_translation_preferences_section"),
                    lyricsTranslationSummary,
                    note: .app("lyrics_translation_overall_footer")
                ) {
                    showsTranslationPanel = true
                }
            }
            settingDivider
            toggleRow(
                "text.bubble",
                String(localized: "lyrics_bundled_translation_shown"),
                detail: String(localized: "lyrics_bundled_translation_shown_footer"),
                isOn: Binding(
                    get: { translationSettings.showsBundledTranslations },
                    set: { translationSettings.showsBundledTranslations = $0 }
                )
            )
        }
    }

    // MARK: Lyrics romanization

    /// 罗马音：显示方式与生成方式按一下换到下一档；语言逐个开关。Google Cloud 的服务账号密钥
    /// 只能在 iPhone 或 Mac 上导入，开着凭据同步时会同步过来。
    @ViewBuilder
    private var lyricsRomanizationSection: some View {
        settingsSection(String(localized: "lyrics_romanization_section")) {
            navRow(
                "textformat.abc",
                String(localized: "lyrics_romanization_display"),
                romanizationSettings.displayMode.localizedTitle,
                trailing: "arrow.triangle.2.circlepath",
                note: .app("lyrics_romanization_display_footer")
            ) {
                romanizationSettings.displayMode = Self.next(
                    after: romanizationSettings.displayMode,
                    in: LyricRomanizationDisplayMode.allCases
                )
            }
            .accessibilityIdentifier("tv.lyricsRomanization.display")
            settingDivider
            toggleRow(
                "wand.and.stars",
                String(localized: "lyrics_romanization_auto_generate"),
                detail: String(localized: "lyrics_romanization_display_only_footer"),
                isOn: Binding(
                    get: { romanizationSettings.isAutoGenerationEnabled },
                    set: { romanizationSettings.isAutoGenerationEnabled = $0 }
                )
            )
            .accessibilityIdentifier("tv.lyricsRomanization.autoGenerate")
            if romanizationSettings.isAutoGenerationEnabled {
                ForEach(LyricRomanizationLanguage.allCases, id: \.self) { language in
                    settingDivider
                    toggleRow(
                        "character",
                        language.localizedTitle,
                        detail: language.localizedDetail,
                        isOn: Binding(
                            get: { romanizationSettings.isLanguageEnabled(language) },
                            set: { romanizationSettings.setLanguage(language, enabled: $0) }
                        )
                    )
                    .accessibilityIdentifier("tv.lyricsRomanization.language.\(language.rawValue)")
                }
                settingDivider
                navRow(
                    "cpu",
                    String(localized: "lyrics_romanization_method"),
                    displayedRomanizationMethod.localizedTitle,
                    trailing: "arrow.triangle.2.circlepath",
                    note: .app("lyrics_romanization_method_footer")
                ) {
                    romanizationSettings.method = Self.next(
                        after: displayedRomanizationMethod,
                        in: offeredRomanizationMethods
                    )
                }
                .accessibilityIdentifier("tv.lyricsRomanization.method")
                switch displayedRomanizationMethod {
                case .googleCloud:
                    settingDivider
                    infoRow(
                        "key",
                        String(localized: "lyrics_romanization_google_title"),
                        googleRomanizationAccount.lastError
                            ?? googleRomanizationAccount.summary?.clientEmail
                            ?? String(localized: "lyrics_romanization_google_tv_import_hint")
                    )
                case .intelligent:
                    let readiness = intelligence.lyricsAIRomanizationReadiness
                    if readiness != .ready, readiness != .regionUnavailable {
                        settingDivider
                        infoRow(
                            "exclamationmark.circle",
                            String(localized: "lyrics_romanization_ai_not_ready_title"),
                            readiness.romanizationExplanation
                        )
                    } else if intelligence.lyricsRomanizationFellBackFromBuiltIn {
                        settingDivider
                        infoRow(
                            "info.circle",
                            String(localized: "lyrics_romanization_ai_builtin_unsupported_title"),
                            String(localized: "lyrics_romanization_ai_builtin_unsupported")
                        )
                    }
                case .local:
                    EmptyView()
                }
            }
        }
    }

    private var offeredRomanizationMethods: [LyricRomanizationMethod] {
        LyricRomanizationMethod.offeredMethods(
            region: intelligence.regionAvailability.context.region,
            exposesIntelligentServices: intelligence.shouldExposeRemoteConfiguration
        )
    }

    private var displayedRomanizationMethod: LyricRomanizationMethod {
        LyricRomanizationMethodPolicy.effectiveMethod(
            romanizationSettings.method,
            region: intelligence.regionAvailability.context.region,
            exposesIntelligentServices: intelligence.shouldExposeRemoteConfiguration
        )
    }

    private var shufflePreference: ShufflePreference {
        ShufflePreference(rawValue: shufflePreferenceRawValue) ?? .defaultValue
    }

    private static func next<Value: Equatable>(after value: Value, in values: [Value]) -> Value {
        guard let index = values.firstIndex(of: value), !values.isEmpty else { return values.first ?? value }
        return values[(index + 1) % values.count]
    }

    private var usesSmartLyricsTranslation: Bool {
        intelligence.shouldExposeRemoteConfiguration
            && translationSettings.mode == .intelligentWithSystemFallback
    }

    private var lyricsTranslationSummary: String {
        let usesBaidu = translationSettings.mode == .baidu
        let codes = LyricsTranslationSettingsStore.tvTargetLanguages(
            intelligent: usesSmartLyricsTranslation || usesBaidu
        )
        let target = LyricsTranslationSettingsStore.target(translationSettings.targetLanguageCode, within: codes)
        let mode = usesBaidu
            ? String(localized: "lyrics_translation_mode_baidu")
            : String(localized: usesSmartLyricsTranslation
                     ? "lyrics_translation_mode_smart"
                     : "lyrics_translation_mode_offline")
        return TVLyricsTranslationPanel.languageName(target) + " · " + mode
    }

    private func settingsSection<Content: View>(
        _ title: String, @ViewBuilder content: @escaping () -> Content
    ) -> TVSettingsSection {
        TVSettingsSection(title, content: content)
    }

    private func sync() {
        guard !isSyncing else { return }
        isSyncing = true
        syncMsg = nil
        Task {
            let outcome = await store.bootstrapWithOutcome()
            isSyncing = false
            syncMsg = syncStatusText(for: outcome)
        }
    }

    /// 同步结果的一句话解释。没登录、连不上、云端没快照、本机写不进去要分开讲,
    /// 「装上了但一首歌都用不了」也得说明白是手机本机文件不跨设备,而不是没同步。
    private func syncStatusText(for outcome: TVSyncOutcome) -> String {
        switch outcome {
        case .installed:
            return PMString("ext.tv.settings.synced", TVFmt.count(store.songs.count))
        case .installedWithoutTransferableSongs:
            return PMString("ext.tv.settings.syncedNoTransferable")
        case .accountUnavailable:
            return PMString("ext.tv.settings.syncNoAccount")
        case .cloudUnreachable:
            return PMString("ext.tv.settings.syncUnreachable")
        case .noSnapshot:
            return store.cloudSnapshotNeedsUpload ? PMString("ext.tv.settings.snapshotMissing") : PMString("ext.tv.settings.noSnapshot")
        case .localStorageUnavailable:
            return PMString("ext.tv.persistence.failed")
        case .syncDisabled:
            return PMString("ext.tv.settings.syncDisabled")
        }
    }

    private var tabBarSummary: String {
        let configuration = TVTabBarConfiguration.decode(tabBarConfigurationRawValue)
        guard !configuration.isDefault else { return PMString("ext.tv.settings.tabBar.default") }
        return PMString(
            "ext.tv.settings.tabBar.shownCount",
            configuration.order.filter(configuration.isShown).count
        )
    }

    private func go(_ tab: TVRoot.Tab) {
        onNavigate(tab)
        dismiss()
    }

    private var appearance: TVAppearancePreference {
        appearanceState.preference
    }

    private var currentThemeTitle: String {
        if themeColorMode == .automatic {
            return PMString("theme_color_mode_auto")
        }
        guard let swatch = AppThemePreferences.swatches.first(where: { $0.id == accentHex }) else {
            return "#\(accentHex)"
        }
        return PMString(swatch.localizationKey)
    }

    private var themeColorMode: AppThemeColorMode {
        AppThemeColorMode(rawValue: themeColorModeRawValue)
            ?? AppThemePreferences.defaultColorMode
    }

    private func appearanceTitle(_ preference: TVAppearancePreference) -> String {
        switch preference {
        case .system: PMString("ext.tv.settings.appearance.system")
        case .light: PMString("ext.tv.settings.appearance.light")
        case .dark: PMString("ext.tv.settings.appearance.dark")
        }
    }

    /// 三个选项都可独立聚焦，Siri Remote 无需循环点按即可直接选择外观。
    private func appearanceRow() -> some View {
        let contextEntry = TVSettingsContextEntry(
            icon: "circle.lefthalf.filled",
            title: PMString("ext.tv.settings.appearance"),
            value: appearanceTitle(appearance),
            note: .app("tv_settings_context_appearance")
        )
        return HStack(spacing: 18) {
            TVSettingsIcon(icon: "circle.lefthalf.filled", focused: false)
            Text(PMString("ext.tv.settings.appearance"))
                .tvFont(.cardTitle, weight: .medium)
                .foregroundStyle(TVColor.text)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                ForEach(TVAppearancePreference.allCases, id: \.self) { preference in
                    let isSelected = appearance == preference
                    TVFocusButton(radius: 10, scale: 1.04, lift: 0, action: {
                        appearanceState.select(preference)
                    }, onFocusChanged: { focused in
                        if focused { focusContext.focus(contextEntry) }
                    }) { focused in
                        Text(appearanceTitle(preference))
                            .tvFont(.caption, weight: isSelected ? .bold : .semibold)
                            .foregroundStyle(isSelected ? TVColor.onBrand : TVColor.textMuted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                            .frame(minWidth: 116)
                            .padding(.vertical, 11)
                            .background(isSelected ? TVColor.brand : TVColor.cardElev,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(TVColor.brand.opacity(focused || isSelected ? 0.9 : 0), lineWidth: 2)
                            }
                    }
                }
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(Color.clear)
        .onChange(of: contextEntry) { _, entry in focusContext.refresh(entry) }
    }

    private func ambientIntensityRow() -> some View {
        let choices: [(value: Double, key: String)] = [
            (0.40, "ext.tv.settings.intensity.low"),
            (0.70, "ext.tv.settings.intensity.medium"),
            (1.00, "ext.tv.settings.intensity.high"),
        ]
        let selectedValue = choices.min {
            abs(ambientStrength - $0.value) < abs(ambientStrength - $1.value)
        }?.value ?? 0.70
        let selectedKey: String? = choices.first(where: { $0.value == selectedValue })?.key
        let contextEntry = TVSettingsContextEntry(
            icon: "sun.haze.fill",
            title: PMString("ext.tv.settings.ambientIntensity"),
            value: selectedKey.map { PMString($0) },
            note: .app("tv_settings_context_ambient_strength")
        )

        return HStack(spacing: 18) {
            TVSettingsIcon(icon: "sun.haze.fill", focused: false)
            Text(PMString("ext.tv.settings.ambientIntensity"))
                .tvFont(.cardTitle, weight: .medium)
                .foregroundStyle(TVColor.text)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                ForEach(choices, id: \.value) { choice in
                    let isSelected = choice.value == selectedValue
                    TVFocusButton(radius: 10, scale: 1.04, lift: 0, action: {
                        ambientStrength = choice.value
                    }, onFocusChanged: { focused in
                        if focused { focusContext.focus(contextEntry) }
                    }) { focused in
                        Text(PMString(choice.key))
                            .tvFont(.caption, weight: isSelected ? .bold : .semibold)
                            .foregroundStyle(isSelected ? TVColor.onBrand : TVColor.textMuted)
                            .frame(minWidth: 116)
                            .padding(.vertical, 11)
                            .background(
                                isSelected ? TVColor.brand : TVColor.cardElev,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        TVColor.brand.opacity(focused || isSelected ? 0.9 : 0),
                                        lineWidth: 2
                                    )
                            }
                    }
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .onChange(of: contextEntry) { _, entry in focusContext.refresh(entry) }
    }

    /// 回放增益的前置增益:两颗系统按钮,各自把焦点报给右栏。
    @ViewBuilder
    private var preampRow: some View {
        let contextEntry = TVSettingsContextEntry(
            icon: "speaker.wave.2",
            title: String(localized: "rg_preamp"),
            value: String(format: "%+.1f dB", replayGain.preampDB),
            note: .app("tv_settings_context_rg_preamp")
        )
        HStack {
            Text("rg_preamp")
            Spacer()
            Button { replayGain.preampDB = max(-12, replayGain.preampDB - 0.5) } label: {
                Image(systemName: "minus")
            }
            .accessibilityLabel(Text("rg_preamp_decrease"))
            .modifier(TVSettingsContextReporting(entry: contextEntry))
            Text(String(format: "%+.1f dB", replayGain.preampDB)).monospacedDigit().frame(width: 120)
            Button { replayGain.preampDB = min(12, replayGain.preampDB + 0.5) } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel(Text("rg_preamp_increase"))
            .modifier(TVSettingsContextReporting(entry: contextEntry))
        }
        .padding(.vertical, 12)
    }

    /// 可点击行(同步 / 跳转);trailing 默认箭头表示可进入。
    /// Apple Music 授权入口。搜索页只在输入关键词后才会出现授权行,
    /// 这里给一个常驻位置,并显示当前授权状态。
    @ViewBuilder
    private var appleMusicRow: some View {
        let title = PMString("ext.tv.settings.appleMusic")
        switch appleMusic.authorization {
        case .authorized:
            infoRow("music.note", title, PMString("ext.tv.settings.appleMusic.authorized"))
        case .restricted:
            infoRow("music.note", title, PMString("ext.tv.settings.appleMusic.restricted"))
        case .denied:
            infoRow("music.note", title, PMString("ext.tv.settings.appleMusic.denied"))
        case .notDetermined:
            navRow("music.note", title, PMString("ext.tv.settings.appleMusic.authorize"),
                   note: .app("tv_settings_context_apple_music"),
                   action: authorizeAppleMusic)
        }
    }

    private func authorizeAppleMusic() {
        Task { @MainActor in await appleMusic.requestAuthorization() }
    }

    /// Siri 授权入口。电台、有声书和播客的名字要授权后才登记给 Siri,
    /// 「播放 某某」才听得懂;第一次播电台时也会问一次。
    @ViewBuilder
    private var siriRow: some View {
        let title = PMString("ext.tv.settings.siri")
        switch siriAuthorization {
        case .authorized:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.authorized"))
        case .denied:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.denied"))
        case .notDetermined:
            navRow("mic.fill", title, PMString("ext.tv.settings.siri.authorize"),
                   note: .app("tv_settings_context_siri"), action: authorizeSiri)
        case .restricted:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.restricted"))
        @unknown default:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.restricted"))
        }
    }

    private func authorizeSiri() {
        TVSiriAuthorizationRuntime.request { status in
            siriAuthorization = status
            if status == .authorized {
                NotificationCenter.default.post(name: .primuseTVSiriRadioCatalogDidChange, object: nil)
            }
        }
    }

    @ViewBuilder
    private var wordAlignmentModelRow: some View {
        let service = WordLyricsAlignmentService.shared
        let title = String(localized: "word_alignment_model_title")
        let state = service.modelState
        let status: String = switch state {
        case .ready:
            String(localized: "lyrics_translation_local_ready")
        case .downloading(let fraction):
            fraction.formatted(.percent.precision(.fractionLength(0)))
        case .failed:
            service.modelFailureReason ?? String(localized: "lyrics_translation_local_retry")
        case .notDownloaded, .unsupportedSystem:
            String(
                format: String(localized: "lyrics_translation_local_download_size_format"),
                LyricsAlignmentModel.formattedDownloadSize
            )
        }
        let trailing: String = switch state {
        case .ready: "trash"
        case .downloading: "hourglass"
        case .failed: "arrow.clockwise"
        case .notDownloaded, .unsupportedSystem: "arrow.down.circle"
        }
        navRow("cpu", title, status, trailing: trailing, note: .app("tv_settings_context_alignment_model")) {
            switch state {
            case .notDownloaded, .failed:
                service.downloadModel()
            case .ready:
                confirmsWordAlignmentModelRemoval = true
            case .downloading, .unsupportedSystem:
                break
            }
        }
        .task { await service.refreshAvailability() }
    }

    /// `note` 是右栏的说明(只存键,显示时才查表),`kind` 决定右栏有没有专门的展示。
    private func navRow(_ icon: String, _ title: String, _ value: String,
                        trailing: String = "chevron.right",
                        note: TVSettingsContextNote? = nil,
                        kind: TVSettingsContextKind = .general,
                        action: @escaping () -> Void) -> TVSettingsNavigationRow {
        TVSettingsNavigationRow(
            icon: icon, title: title, value: value, trailing: trailing,
            note: note, kind: kind, action: action
        )
    }

    /// 没给 `note` 时右栏用行上的 `detail` 当说明。
    private func toggleRow(_ icon: String, _ title: String, detail: String? = nil,
                           note: TVSettingsContextNote? = nil,
                           kind: TVSettingsContextKind = .general,
                           isOn: Binding<Bool>) -> TVSettingsToggleRow {
        var contextNote = note
        if contextNote == nil, let detail { contextNote = .text(detail) }
        return TVSettingsToggleRow(icon: icon, title: title, detail: detail, note: contextNote, kind: kind, isOn: isOn)
    }

    /// 只读信息行(不可聚焦)。
    private func infoRow(_ icon: String, _ title: String, _ value: String) -> TVSettingsInfoRow {
        TVSettingsInfoRow(icon: icon, title: title, value: value)
    }

    private var settingDivider: some View {
        Rectangle()
            .fill(TVColor.divider)
            .frame(height: 1)
            .padding(.leading, 80)
    }
}

// MARK: - 右栏:遥控提示 + 焦点所在这一项

/// 设置主页两栏的尺寸。左栏滚动,右栏固定在屏幕上。
enum TVSettingsLayout {
    static let outerInset: CGFloat = 80
    static let columnGap: CGFloat = 40
    static let verticalInset: CGFloat = 48
    static let sideWidth: CGFloat = 500
    /// 左栏的留白放在滚动区里面(面板阴影不被裁掉),一次写全,不叠几层 padding。
    static var listInsets: EdgeInsets {
        EdgeInsets(top: verticalInset, leading: outerInset, bottom: verticalInset, trailing: columnGap)
    }
    static var sideInsets: EdgeInsets {
        EdgeInsets(top: verticalInset, leading: 0, bottom: verticalInset, trailing: outerInset)
    }
    /// 遥控器示意图缩小到原来的几分之几,下半部分留给焦点这一项的说明。
    static let remoteScale: CGFloat = 0.45
}

/// 焦点停在哪一行。行在得到焦点时写,只有右栏的说明卡读:焦点移动只重绘那张卡。
/// 焦点离开(打开了子页面)时不清掉,回来时还是这一行,也不会闪一下通用说明。
@MainActor
@Observable
final class TVSettingsFocusContext {
    private(set) var entry: TVSettingsContextEntry?
    /// 焦点回到同一行时加一(比如关掉从这一行打开的页面回来):右栏另外取的值以它为准重取。
    private(set) var refreshToken = 0
    /// 日志占用。在日志自己的队列上算,同一个 `refreshToken` 只算一次,不随焦点移动扫磁盘。
    private(set) var logSize: Int?
    @ObservationIgnored private var logSizeToken: Int?
    /// Last.fm / ListenBrainz 连上没有(要查钥匙串),同样按 `refreshToken` 缓存。
    private(set) var scrobbleConnections: [ScrobbleProviderID: Bool] = [:]
    @ObservationIgnored private var scrobbleToken: Int?

    func focus(_ entry: TVSettingsContextEntry) {
        if entry.id == self.entry?.id { refreshToken &+= 1 }
        if self.entry != entry { self.entry = entry }
    }

    /// 焦点还在这一行时行上的值变了(同步完成、换了一档)。
    func refresh(_ entry: TVSettingsContextEntry) {
        guard self.entry?.id == entry.id, self.entry != entry else { return }
        self.entry = entry
    }

    func loadLogSize() async {
        let token = refreshToken
        guard logSizeToken != token else { return }
        logSizeToken = token
        let size = await FileLogger.shared.storedLogSize()
        logSize = size
    }

    func loadScrobbleConnections() {
        let token = refreshToken
        guard scrobbleToken != token else { return }
        scrobbleToken = token
        var listenBrainzReady = false
        if case .ready = ListenBrainzCredentialsStore.resolve() { listenBrainzReady = true }
        scrobbleConnections = [
            .lastFm: LastFmCredentialsStore.isConnected(),
            .listenBrainz: listenBrainzReady,
        ]
    }
}

#endif
