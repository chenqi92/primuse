#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

/// macOS 空间音频头部跟踪开关，仅在开启空间音频后出现（与 iOS 对等）。
struct MacSpatialHeadTrackingRow: View {
    @Bindable var store: PlaybackSettingsStore
    let isHighFidelity: Bool

    var body: some View {
        if store.spatialAudioEnabled {
            MacSTRow(
                String(localized: "spatial_head_tracking"),
                help: String(localized: "spatial_head_tracking_desc")
            ) {
                MacSTToggle(isOn: $store.spatialHeadTrackingEnabled)
                    .accessibilityLabel(Text("spatial_head_tracking"))
                    .accessibilityHint(Text("spatial_head_tracking_desc"))
            }
            .settingsAnchor("playback.headTracking")
            .disabled(isHighFidelity)
            .pmSlideTransition(edge: .top)
        }
    }
}

/// macOS 底部播放栏停靠/浮动/隐藏位置选择器（与视图菜单和底栏拖动手柄共用 `MacPlaybackBarPlacement`）。
struct MacPlaybackBarPlacementRow: View {
    private var placement: MacPlaybackBarPlacement { .shared }

    private var options: [(MacPlaybackBarMode, String)] {
        var modes: [MacPlaybackBarMode] = [.docked, .floating, .hidden]
        if placement.mode == .desktopLyrics {
            modes.append(.desktopLyrics)
        }
        return modes.map { ($0, $0.menuTitle) }
    }

    var body: some View {
        MacSTRow(String(localized: "playback_bar_position")) {
            MacSTPicker(
                selection: Binding(
                    snapshot: placement.mode,
                    set: { mode in
                        let previous = placement.mode
                        if mode.isInWindow {
                            UserDefaults.standard.set(mode.rawValue, forKey: "primuse.mac.playbackBar.lastInWindowMode")
                        } else if previous.isInWindow {
                            UserDefaults.standard.set(previous.rawValue, forKey: "primuse.mac.playbackBar.lastInWindowMode")
                        }
                        placement.set(mode)
                    }
                ),
                options: options,
                width: 180
            )
            .accessibilityLabel(Text("playback_bar_position"))
        }
        .settingsAnchor("appearance.playbackBarPosition")
    }
}

/// macOS 歌词设置补齐项：非当前歌词模糊 + 沉浸歌词动效。
struct MacLyricsParityRows: View {
    @AppStorage(PlayerAppearancePreferences.blursInactiveLyricsKey)
    private var blursInactiveLyrics = PlayerAppearancePreferences.blursInactiveLyricsByDefault
    @AppStorage(ImmersiveLyricsMotionSettings.storageKey)
    private var lyricsMotionEnabled = ImmersiveLyricsMotionSettings.defaultValue
    @AppStorage(FullscreenPlayerEffect.storageKey)
    private var fullscreenEffectRawValue = FullscreenPlayerEffect.defaultValue.rawValue

    private var isNativeFullscreenEffect: Bool {
        (FullscreenPlayerEffect(rawValue: fullscreenEffectRawValue) ?? .defaultValue).isNative
    }

    var body: some View {
        MacSTRow(
            String(localized: "player_blur_inactive_lyrics"),
            help: String(localized: "player_blur_inactive_lyrics_description")
        ) {
            MacSTToggle(isOn: $blursInactiveLyrics)
                .accessibilityLabel(Text("player_blur_inactive_lyrics"))
                .accessibilityHint(Text("player_blur_inactive_lyrics_description"))
        }
        .onChange(of: blursInactiveLyrics) { _, _ in
            CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.blursInactiveLyricsKey)
        }
        .settingsAnchor("lyrics.blurInactive")

        MacSTRow(
            String(localized: "immersive_lyrics_motion_title"),
            hint: isNativeFullscreenEffect ? String(localized: "immersive_lyrics_motion_native_note") : nil,
            help: String(localized: "immersive_lyrics_motion_subtitle")
        ) {
            MacSTToggle(isOn: $lyricsMotionEnabled)
                .accessibilityLabel(Text("immersive_lyrics_motion_title"))
                .accessibilityHint(Text("immersive_lyrics_motion_subtitle"))
        }
        .settingsAnchor("appearance.lyricsMotion")
    }
}

/// macOS 菜单栏显示应用标题开关（与 `MacMenuBarController` 共用 `"menuBarShowTitle"` 键）。
struct MacMenuBarShowTitleRow: View {
    static let storageKey = "menuBarShowTitle"
    @AppStorage(Self.storageKey) private var menuBarShowTitle = true

    var body: some View {
        MacSTRow(String(localized: "menu_bar_show_title")) {
            MacSTToggle(isOn: $menuBarShowTitle)
                .accessibilityLabel(Text("menu_bar_show_title"))
        }
        .settingsAnchor("lyrics.menuBarShowTitle")
    }
}

/// macOS 歌词岛目标显示器选择器（与 `DesktopLyricsIslandController` 共用 `"desktopLyricsIslandDisplayID"` 键）。
struct MacLyricsIslandDisplayRow: View {
    static let storageKey = "desktopLyricsIslandDisplayID"
    static let automaticDisplayID = 0

    @AppStorage(Self.storageKey) private var selectedDisplayID = Self.automaticDisplayID
    @State private var availableScreens: [(id: Int, name: String)] = Self.currentScreens()

    static func currentScreens() -> [(id: Int, name: String)] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.primuseDisplayID.map(Int.init), id != automaticDisplayID else {
                return nil
            }
            return (id: id, name: screen.localizedName)
        }
    }

    static func displayOptions(
        availableScreens: [(id: Int, name: String)],
        selectedID: Int
    ) -> [(Int, String)] {
        var options: [(Int, String)] = [
            (automaticDisplayID, String(localized: "interface_orientation_automatic"))
        ]
        for screen in availableScreens where !options.contains(where: { $0.0 == screen.id }) {
            options.append((screen.id, screen.name))
        }
        if selectedID != automaticDisplayID, !options.contains(where: { $0.0 == selectedID }) {
            options.append((selectedID, "#\(selectedID)"))
        }
        return options
    }

    var body: some View {
        MacSTRow(String(localized: "carplay_lyrics_position")) {
            MacSTPicker(
                selection: $selectedDisplayID,
                options: Self.displayOptions(
                    availableScreens: availableScreens,
                    selectedID: selectedDisplayID
                ),
                width: 180
            )
            .accessibilityLabel(Text("carplay_lyrics_position"))
        }
        .onAppear { availableScreens = Self.currentScreens() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            availableScreens = Self.currentScreens()
        }
        .settingsAnchor("lyrics.islandDisplay")
    }
}

/// macOS Siri 与 Spotlight 设置页：使用 `MacSTSection` / `MacSTGroup` / `MacSTRow` 统一桌面版式。
struct MacSTSiriView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(\.openURL) private var openURL
    @AppStorage(SpotlightIndexService.showsArtworkKey) private var showsSpotlightArtwork = true

    private var spotlightService: SpotlightIndexService { AppServices.shared.spotlightIndex }
    private let spotlightSectionTitle = "Spotlight"

    var body: some View {
        let status = spotlightService.status
        VStack(alignment: .leading, spacing: 0) {
            MacSTSection(SettingsStrings.text("Siri & Shortcuts")) {
                MacSTGroup {
                    MacSTRow(
                        String(localized: "siri_spoken_names_title"),
                        help: String(localized: "siri_spoken_names_detail"),
                        divider: false
                    ) {
                        Text(verbatim: SiriSpokenAppNames.current().joined(separator: " · "))
                            .font(.system(size: 12))
                            .foregroundStyle(PMColor.textMuted)
                            .textSelection(.enabled)
                    }
                    .settingsAnchor("siri.spokenNames")

                    MacSTRow(
                        String(localized: "siri_custom_phrase_title"),
                        hint: String(localized: "siri_custom_phrase_footer"),
                        help: customPhraseHelpText,
                        hintLineLimit: 3
                    ) {
                        MacSTButton(
                            title: String(localized: "siri_custom_phrase_create"),
                            systemImage: "plus.square.on.square"
                        ) {
                            if let url = URL(string: "shortcuts://create-shortcut") {
                                openURL(url)
                            }
                        }
                    }
                    .settingsAnchor("siri.customPhrase")

                    MacSTRow(
                        SettingsStrings.text("Use Siri to open settings, or combine setting actions in Shortcuts."),
                        hint: SettingsStrings.text("Account authorization, sharing, deletion, and bulk changes are completed in the app with their existing confirmations."),
                        help: shortcutsActionsHelpText,
                        hintLineLimit: 3
                    ) {
                        MacSTButton(
                            title: SettingsStrings.text("Open Shortcuts"),
                            systemImage: "arrow.up.forward.app"
                        ) {
                            if let url = URL(string: "shortcuts://") {
                                openURL(url)
                            }
                        }
                    }
                }
            }

            MacSTSection(spotlightSectionTitle) {
                MacSTGroup {
                    MacSTRow(
                        String(localized: "spotlight_index_status"),
                        hint: spotlightDetailsText(status),
                        hintLineLimit: 4,
                        divider: false
                    ) {
                        HStack(spacing: 10) {
                            if let coverage = status.coverage, !coverage.isComplete || status.activity == .indexing {
                                ProgressView(value: coverage.fraction)
                                    .tint(PMColor.brand)
                                    .frame(width: 96)
                            }
                            if let coverage = status.coverage {
                                Text(verbatim: String(
                                    format: String(localized: "spotlight_index_count_format"),
                                    coverage.searchable.formatted(),
                                    coverage.total.formatted()
                                ))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(PMColor.textMuted)
                            }
                            if offersSpotlightBuildNow(status) {
                                MacSTButton(title: String(localized: "spotlight_index_build_now")) {
                                    spotlightService.synchronizeNow(library: library)
                                }
                            }
                        }
                    }
                    .task { spotlightService.refreshStatus(library: library) }
                    .onDisappear { spotlightService.endForegroundSynchronization() }
                    .settingsAnchor("siri.spotlightIndex")

                    MacSTRow(
                        String(localized: "spotlight_shows_artwork"),
                        help: String(localized: "spotlight_shows_artwork_detail")
                    ) {
                        MacSTToggle(isOn: $showsSpotlightArtwork)
                    }
                    .onChange(of: showsSpotlightArtwork) { _, _ in
                        spotlightService.artworkPreferenceChanged(library: library)
                    }
                    .settingsAnchor("siri.spotlightArtwork")
                }
            }
        }
    }

    private var customPhraseHelpText: String {
        [
            "1. " + String(localized: "siri_custom_phrase_step_create"),
            "2. " + String(localized: "siri_custom_phrase_step_action"),
            "3. " + String(localized: "siri_custom_phrase_step_name"),
        ].joined(separator: "\n")
    }

    private var shortcutsActionsHelpText: String {
        [
            "\(SettingsStrings.text("Open Setting")): \(SettingsStrings.text("Open a setting by name. No preference is changed."))",
            "\(SettingsStrings.text("Get Setting")): \(SettingsStrings.text("Read the current value and any restrictions."))",
            "\(SettingsStrings.text("Set Setting")): \(SettingsStrings.text("Choose a setting and an explicit on or off value."))",
            "\(SettingsStrings.text("Set Audio Output Mode")): \(SettingsStrings.text("Choose High Fidelity or audio effects. Playback Speed is also available in Shortcuts."))",
        ].joined(separator: "\n")
    }

    private func offersSpotlightBuildNow(_ status: SpotlightIndexStatus) -> Bool {
        guard let coverage = status.coverage else { return false }
        return !coverage.isComplete && status.activity == .idle && !status.isHeldByDevice
    }

    private func spotlightDetailsText(_ status: SpotlightIndexStatus) -> String? {
        var lines: [String] = []
        switch status.activity {
        case .measuring:
            lines.append(String(localized: "spotlight_index_measuring"))
        case .indexing:
            lines.append(String(localized: "spotlight_index_indexing"))
        default:
            if status.isHeldByDevice {
                lines.append(String(localized: "spotlight_index_held"))
            } else if let coverage = status.coverage {
                if coverage.isComplete {
                    lines.append(String(localized: "spotlight_index_complete"))
                } else if !coverage.isVerified {
                    lines.append(String(localized: "spotlight_index_awaiting_verification"))
                } else if coverage.remaining > 0 {
                    lines.append(String(format: String(localized: "spotlight_index_remaining_format"), coverage.remaining.formatted()))
                }
            }
        }
        if let coverage = status.coverage, coverage.awaitingArtwork > 0 {
            lines.append(String(format: String(localized: "spotlight_index_awaiting_artwork_format"), coverage.awaitingArtwork.formatted()))
        }
        if let coverage = status.coverage, coverage.isVerified, coverage.awaitingUpdate > 0 {
            lines.append(String(format: String(localized: "spotlight_index_awaiting_update_format"), coverage.awaitingUpdate.formatted()))
        }
        if status.exceedsSongLimit {
            lines.append(String(format: String(localized: "spotlight_index_song_limit_format"), SpotlightIndexService.maxIndexedSongs.formatted()))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
#endif
