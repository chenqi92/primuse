#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 设置 › 歌词:翻译最常开关,放最前;逐字与间奏一组;歌词颜色;罗马音一组(保留原来的段名)。
/// 翻译的开关留在这一页;译成什么、离线翻译包还是智能翻译、下载翻译包都在面板里,
/// 和播放页「歌词翻译」键打开的是同一个。
struct TVSettingsLyricsPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @Environment(MusicIntelligenceService.self) private var intelligence
    @AppStorage(WordLyricsDiscoveryPreferences.enabledKey)
    private var exploresWordLyrics = WordLyricsDiscoveryPreferences.enabledByDefault
    @AppStorage(WordLyricsDiscoveryPreferences.showsActivityKey)
    private var showsActivity = WordLyricsDiscoveryPreferences.showsActivityByDefault
    /// 和 iPhone、Mac 同一个键,经 iCloud 键值同步(启动时在 App 里登记)。
    @AppStorage(PlayerAppearancePreferences.simulatesWordLyricsKey)
    private var simulatesWordLyrics = PlayerAppearancePreferences.simulatesWordLyricsByDefault
    @AppStorage(PlayerAppearancePreferences.showsLyricsSourceKey)
    private var showsLyricsSource = PlayerAppearancePreferences.showsLyricsSourceByDefault
    @AppStorage(PlayerAppearancePreferences.showsLyricsInterludeKey)
    private var showsLyricsInterlude = PlayerAppearancePreferences.showsLyricsInterludeByDefault
    @AppStorage(PlayerAppearancePreferences.showsLyricsInterludeAlwaysKey)
    private var showsLyricsInterludeAlways = PlayerAppearancePreferences.showsLyricsInterludeAlwaysByDefault
    @State private var translationSettings = LyricsTranslationSettingsStore.shared
    @State private var romanizationSettings = LyricsRomanizationSettingsStore.shared
    @State private var googleRomanizationAccount = GoogleCloudRomanizationAccount.shared
    /// 删逐字对齐模型前先确认，和 iPhone、Mac 一样：删了要重新下载。
    @State private var confirmsWordAlignmentModelRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TVSettingsSection {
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
                        pageState.showsTranslationPanel = true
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
            TVSettingsSection {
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
                    "tag",
                    String(localized: "player_lyrics_source_badge"),
                    detail: String(localized: "player_lyrics_source_badge_description"),
                    isOn: Binding(
                        get: { showsLyricsSource },
                        set: { shows in
                            showsLyricsSource = shows
                            CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.showsLyricsSourceKey)
                        }
                    )
                )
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
            }
            TVSettingsSection {
                TVLyricsColorSettings()
            }
            TVSettingsSection(String(localized: "lyrics_romanization_section")) {
                romanizationRows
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
    }

    /// 罗马音：显示方式与生成方式按一下换到下一档；语言逐个开关。Google Cloud 的服务账号密钥
    /// 只能在 iPhone 或 Mac 上导入，开着凭据同步时会同步过来。
    @ViewBuilder
    private var romanizationRows: some View {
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
                let googleStatus = googleRomanizationAccount.lastError
                    ?? googleRomanizationAccount.summary?.clientEmail
                    ?? String(localized: "lyrics_romanization_google_tv_import_hint")
                infoRow(
                    "key",
                    String(localized: "lyrics_romanization_google_title"),
                    googleStatus,
                    note: .text(googleStatus)
                )
            case .intelligent:
                let readiness = intelligence.lyricsAIRomanizationReadiness
                if readiness != .ready, readiness != .regionUnavailable {
                    settingDivider
                    infoRow(
                        "exclamationmark.circle",
                        String(localized: "lyrics_romanization_ai_not_ready_title"),
                        readiness.romanizationExplanation,
                        note: .text(readiness.romanizationExplanation)
                    )
                } else if intelligence.lyricsRomanizationFellBackFromBuiltIn {
                    settingDivider
                    infoRow(
                        "info.circle",
                        String(localized: "lyrics_romanization_ai_builtin_unsupported_title"),
                        String(localized: "lyrics_romanization_ai_builtin_unsupported"),
                        note: .app("lyrics_romanization_ai_builtin_unsupported")
                    )
                }
            case .local:
                EmptyView()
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
}
#endif
