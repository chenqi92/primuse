#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 设置 › 播放:天天会碰的播放习惯一组;回放增益、采样率这类设一次就不动的一组(组内顺序同拆分前)。
struct TVSettingsPlaybackPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @Environment(TVStore.self) private var store
    @State private var showsDSP = false
    @State private var replayGain = TVReplayGainSettings.shared
    @AppStorage(PlayerAppearancePreferences.showsReplayGainBadgeKey)
    private var showsReplayGainBadge = PlayerAppearancePreferences.showsReplayGainBadgeByDefault
    @AppStorage(TVStore.autoContinueSimilarKey) private var autoContinueSimilar = true
    @AppStorage(TVStore.previousRestartsCurrentSongKey) private var previousRestartsCurrentSong = true
    @AppStorage(TVStore.spokenWordSmartRewindEnabledKey)
    private var spokenWordSmartRewind = SpokenWordSmartRewindPolicy.enabledByDefault
    @AppStorage(TVStore.spokenWordSmartRewindLimitKey)
    private var spokenWordSmartRewindLimit = SpokenWordSmartRewindPolicy.defaultLimit
    @AppStorage(TVStore.shufflePreferenceKey) private var shufflePreferenceRawValue = ShufflePreference.defaultValue.rawValue
    @AppStorage(TVAudioEngine.matchSongSampleRateKey) private var matchSongSampleRate = false
    @AppStorage(TVHomeSceneRow.nightSleepTimerKey) private var nightSceneSleepTimer = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TVSettingsSection {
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
                    "infinity",
                    String(localized: "auto_continue_similar"),
                    note: .app("auto_continue_similar_footer"),
                    isOn: $autoContinueSimilar
                )
                settingDivider
                toggleRow(
                    "backward.end",
                    String(localized: "previous_restarts_current_song"),
                    detail: String(localized: "previous_restarts_current_song_footer"),
                    isOn: $previousRestartsCurrentSong
                )
                settingDivider
                navRow("shuffle", String(localized: "medley_title"),
                       store.medleyLengthTitle,
                       note: .app("medley_settings_footer"),
                       action: { pageState.showsMedleySettings = true })
                settingDivider
                toggleRow(
                    "moon.zzz",
                    String(format: String(localized: "listening_scene_night_timer_setting %lld"), ListeningScene.nightSleepTimerMinutes),
                    note: .app("tv_settings_context_night_timer"),
                    isOn: $nightSceneSleepTimer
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
            }
            TVSettingsSection {
                let sound = TVSoundSettings.shared
                navRow("slider.horizontal.3", String(localized: "audio_effects") + " · DSP",
                       sound.profile.enabled ? sound.presetName : String(localized: "eq_menu_off")) {
                    showsDSP = true
                }
                .accessibilityIdentifier("tv.settings.dsp")
                settingDivider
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
                    "waveform",
                    String(localized: "output_sr_matching"),
                    detail: String(localized: "tv_output_sr_matching_desc"),
                    isOn: $matchSongSampleRate
                )
            }
        }
        .tvFullScreenCover(isPresented: $showsDSP) { TVSoundView() }
    }

    private var shufflePreference: ShufflePreference {
        ShufflePreference(rawValue: shufflePreferenceRawValue) ?? .defaultValue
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
        // 和其他行一样左右留 22,标题不贴着面板边、加号不顶到右边。
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }
}

/// 设置 › 播放器:全屏效果、播放页背景、动态封面、歌名下的专辑名、音质标签与完整规格;背景图缓存单独一组,
/// 保留原来的段名「存储管理」。
struct TVSettingsPlayerPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @AppStorage(FullscreenPlayerEffect.storageKey)
    private var immersiveEffectRawValue = FullscreenPlayerEffect.defaultValue.rawValue
    @AppStorage(PlayerAppearancePreferences.animatedArtworkEnabledKey)
    private var animatedArtworkEnabled = PlayerAppearancePreferences.animatedArtworkEnabledByDefault
    @AppStorage(PlayerAppearancePreferences.showsAlbumInSubtitleKey)
    private var showsAlbumInSubtitle = PlayerAppearancePreferences.showsAlbumInSubtitleByDefault
    @AppStorage(TVPlaybackAudioInfo.showsFullSpecsKey) private var showsFullSpecs = false
    @State private var backdropSettings = PlayerBackdropSettingsStore.shared
    @State private var backdropCache = TVAlbumBackdropCache.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TVSettingsSection {
                // 播放时屏幕常亮只在全屏播放画面上起作用,收在这一项打开的沉浸风格里。
                navRow("sparkles.tv", PMString("ext.tv.settings.immersive"),
                       immersiveEffect.localizedTitle,
                       note: .text(immersiveEffect.localizedSubtitle),
                       action: { pageState.showsEffectPicker = true })
                settingDivider
                navRow(
                    "photo.on.rectangle",
                    String(localized: "player_backdrop_title"),
                    TVPlayerBackdropSettingsView.title(backdropSettings.settings.source),
                    note: .app("player_backdrop_footer"),
                    kind: .backdrop,
                    action: { pageState.showsBackdropSettings = true }
                )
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
                TVQualityBadgeSettingsRow()
                settingDivider
                toggleRow("waveform", PMString("ext.tv.audio.fullSpecs"), isOn: $showsFullSpecs)
                    .accessibilityIdentifier("tv.player.showsFullSpecs")
            }
            TVSettingsSection(String(localized: "storage_management")) {
                navRow("photo.stack", String(localized: "player_backdrop_cache_title"),
                       ByteCountFormatter.string(fromByteCount: backdropCache.usage.reduce(0) { $0 + $1.bytes },
                                                 countStyle: .file),
                       note: .app("tv_settings_context_backdrop_cache"), kind: .backdropCache) {
                    pageState.showsBackdropCache = true
                }
                .accessibilityIdentifier("tv.settings.storage.backdropCache")
                settingDivider
                KaraokeModelStorageRow()
                settingDivider
                KaraokeKeepsHarmoniesRow()
                settingDivider
                KaraokeSeparationCacheRow()
                settingDivider
                ListeningHistoryCacheRow()
            }
        }
        .task { await backdropCache.reloadUsage() }
    }

    private var immersiveEffect: FullscreenPlayerEffect {
        FullscreenPlayerEffect(rawValue: immersiveEffectRawValue) ?? .defaultValue
    }
}
#endif
