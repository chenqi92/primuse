#if os(iOS)
import PrimuseKit
import SwiftUI

// 「播放页样式与按钮」全局那一页里管版面的两组:横竖屏,以及系统竖栏里的那一列按钮。

/// 播放页跟不跟着手机方向转(只在手机上列出来)。
struct PlayerOrientationSettingsSection: View {
    @AppStorage(PlayerAppearancePreferences.followsDeviceOrientationKey)
    private var followsDeviceOrientation = PlayerAppearancePreferences.followsDeviceOrientationByDefault
    @AppStorage(InterfaceOrientationPreference.storageKey)
    private var interfaceOrientationRawValue = InterfaceOrientationPreference.automatic.rawValue
    @State private var showsFixedOrientationNote = false

    var body: some View {
        // 横竖屏(只有手机有横屏播放页):跟不跟着手机方向转。切换键是「播放页按钮」里的一颗,在各种播放页里摆。
        if NowPlayingControlsEditorView.offersOrientationControl {
            Section {
                let fixedOrientation = InterfaceOrientationPreference(storedValue: interfaceOrientationRawValue)
                if fixedOrientation == .automatic {
                    Toggle(isOn: $followsDeviceOrientation) {
                        SettingsInfoLabel("player_follows_device_orientation_title") {
                            Text("player_follows_device_orientation_description")
                        }
                    }
                    .settingsAnchor("appearance.playerFollowsDeviceOrientation")
                } else {
                    // 「屏幕方向」固定了竖屏或横屏时这一项不起作用:照样点得到,点了说为什么,并给一键改回自动。
                    Button {
                        showsFixedOrientationNote = true
                    } label: {
                        LabeledContent {
                            Text(fixedOrientation.titleKey)
                        } label: {
                            Text("player_follows_device_orientation_title")
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .settingsAnchor("appearance.playerFollowsDeviceOrientation")
                }
            } header: {
                Text("player_orientation_section_title")
            }
            .alert(Text("player_follows_device_orientation_title"), isPresented: $showsFixedOrientationNote) {
                Button("interface_orientation_use_automatic") {
                    interfaceOrientationRawValue = InterfaceOrientationPreference.automatic.rawValue
                    PlayerOrientationControl.preferenceChanged(.automatic)
                }
                Button("cancel", role: .cancel) {}
            } message: {
                Text("player_follows_device_orientation_fixed_message")
            }
        }
    }
}

/// 音乐播放页歌名那一块怎么写:歌名下面只写艺人还是「艺人 · 专辑」(#338、#101),居中、大一号、年份与流派(#732)。
struct PlayerTitleAreaSettingsSection: View {
    @AppStorage(PlayerAppearancePreferences.showsAlbumInSubtitleKey)
    private var showsAlbumInSubtitle = PlayerAppearancePreferences.showsAlbumInSubtitleByDefault
    @AppStorage(PlayerTitleAreaPreferences.centersKey) private var centers = false
    @AppStorage(PlayerTitleAreaPreferences.enlargesKey) private var enlarges = false
    @AppStorage(PlayerTitleAreaPreferences.showsYearAndGenreKey) private var showsYearAndGenre = false

    var body: some View {
        Section {
            Toggle(isOn: $showsAlbumInSubtitle) {
                SettingsInfoLabel("player_album_in_subtitle") { Text("player_album_in_subtitle_description") }
            }
            .settingsAnchor("appearance.playerAlbumInSubtitle")
            Toggle(isOn: $showsYearAndGenre) {
                SettingsInfoLabel("player_year_genre_title") { Text("player_year_genre_description") }
            }
            .settingsAnchor("appearance.playerYearGenre")
            Toggle(isOn: $centers) {
                SettingsInfoLabel("player_title_centered_title") { Text("player_title_centered_description") }
            }
            .settingsAnchor("appearance.playerTitleCentered")
            Toggle("player_title_enlarged_title", isOn: $enlarges)
                .settingsAnchor("appearance.playerTitleEnlarged")
        }
    }
}

/// 「按钮放在侧边竖栏」:iPhone Duo 这类有系统竖栏的设备上,播放页的收起、歌词、队列、喜欢、投放、全屏效果、
/// 更多这些按钮排不排进竖栏那一列(`NowPlayingBarToolColumnPolicy`),默认排。播放页「更多」里有同一个开关。
/// 没有竖栏的设备(普通 iPhone、iPad,以及这一刻没有竖栏的方向)上不列出来。
struct PlayerBarToolColumnSettingsSection: View {
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    @AppStorage(NowPlayingBarToolColumnPolicy.storageKey)
    private var isEnabled = NowPlayingBarToolColumnPolicy.enabledByDefault

    var body: some View {
        if verticalBarEdge != nil {
            Section {
                Toggle(isOn: $isEnabled) {
                    SettingsInfoLabel("player_bar_tool_column") {
                        Text("player_bar_tool_column_description")
                    }
                }
                .settingsAnchor("appearance.playerBarToolColumn")
            }
        }
    }
}

struct DuoMusicStyleSection: View {
    let isDuo: Bool
    @AppStorage(DuoMusicStyle.storageKey) private var stored = DuoMusicStyle.defaultStyle.rawValue
    @AppStorage(GramophoneProjection.enabledKey) private var tabletop = true

    var body: some View {
        if isDuo {
            Section {
                Picker(selection: Binding(
                    get: { DuoMusicStyle(rawValue: stored) ?? .defaultStyle },
                    set: { stored = $0.rawValue }
                )) {
                    Text("fullscreen_effect_cover_flow").tag(DuoMusicStyle.gallery)
                    Text("immersive_disc_vinyl").tag(DuoMusicStyle.vinyl)
                    Text("music_haptics_style_immersive").tag(DuoMusicStyle.cinema)
                    Text("material_classic").tag(DuoMusicStyle.standard)
                } label: {
                    Text(verbatim: "iPhone Duo")
                }
                .pickerStyle(.inline)
                .accessibilityIdentifier("player.duo.style")
            }
            Section("duo_posture_tabletop") {
                Toggle("duo_gramophone", isOn: $tabletop)
                    .accessibilityIdentifier("player.duo.tabletop.gramophone")
                if tabletop {
                    GramophoneDiscPicker()
                }
            }
        }
    }
}

struct LyricsVisibilitySections: View {
    @Binding var storage: String

    var body: some View {
        let controls = NowPlayingLyricsPageControls.decode(storage)
        Section {
            Toggle(isOn: Binding(
                get: { controls.collapsesControlsOnScroll },
                set: { storage = controls.settingCollapsesControlsOnScroll($0).encoded() }
            )) {
                SettingsInfoLabel("player_controls_lyrics_collapse") { Text("player_controls_lyrics_collapse_footer") }
            }
        }

        // 和上滑收起各管各的,只开这一个也收。
        Section {
            Toggle(isOn: Binding(
                get: { controls.autoHidesControls },
                set: { storage = controls.settingAutoHidesControls($0).encoded() }
            )) {
                SettingsInfoLabel("player_controls_lyrics_autohide") { Text("player_controls_lyrics_autohide_footer") }
            }
        }
    }
}

extension NowPlayingMinimalLyricsSlot {
    var editorTitleKey: LocalizedStringKey {
        switch self {
        case .topPrimary: "player_controls_slot_immersive_top_primary"
        case .topSecondary: "player_controls_slot_immersive_top_secondary"
        case .bottomPrimary: NowPlayingControlPosition.bar(0).editorTitleKey
        case .bottomSecondary: NowPlayingControlPosition.bar(1).editorTitleKey
        }
    }
}

/// 歌词页打开「精简播放控件」时的按钮位置列表:顶上两格与底部工具两格,与全屏歌词同一套交互。
struct MinimalLyricsSlotsSection: View {
    let controls: NowPlayingLyricsPageControls
    let coverHeader: NowPlayingControlAction?
    let onSelect: (NowPlayingMinimalLyricsSlot) -> Void

    var body: some View {
        Section {
            ForEach(NowPlayingMinimalLyricsSlot.allCases) { slot in
                row(slot)
            }
        } header: {
            SettingsInfoHeader("player_controls_slots_title") {
                Text("player_controls_slots_info")
            }
        }
    }

    private func row(_ slot: NowPlayingMinimalLyricsSlot) -> some View {
        let choice = controls.minimalChoice(in: slot)
        let shown: NowPlayingControlAction? = switch choice {
        case .followHeader: NowPlayingLyricsPageControls.followedMinimalHeaderAction(coverHeader)
        case .action(let action): action
        case .empty: nil
        }
        return SlotChoiceRow(
            title: slot.editorTitleKey,
            symbol: shown?.editorSymbol,
            value: choice == .followHeader
                ? "player_controls_follow_header"
                : (shown?.editorTitleKey ?? "player_controls_empty"),
            badge: choice == .followHeader ? "link" : nil
        ) { onSelect(slot) }
    }
}
/// 「播放页样式与按钮 › 音乐 › 歌词」的表单分区:开关精简播放控件,并切换对应的按钮槽位设置。
struct NowPlayingLyricsControlsSections: View {
    let coverLayout: NowPlayingControlLayout
    let previewCanvas: NowPlayingPreviewCanvas
    @Binding var lyricsStorage: String
    @Binding var editing: NowPlayingPreviewSlot?

    private var controls: NowPlayingLyricsPageControls { .decode(lyricsStorage) }
    private var lyricsLayout: NowPlayingControlLayout { controls.resolvedLayout(cover: coverLayout) }

    var body: some View {
        let controls = self.controls
        let composition = NowPlayingPreviewCanvasPolicy.layout(
            for: previewCanvas.policy, surface: .lyrics, toolColumnEnabled: true,
            prefersCollapsedMinimalLyrics: controls.minimal
        ).composition
        let minimal = controls.minimal && composition != .wideColumns && composition != .tabletop
        Section {
            Toggle("carplay_minimal_controls", isOn: Binding(
                get: { controls.minimal },
                set: { lyricsStorage = controls.settingMinimal($0).encoded() }
            ))
            .accessibilityIdentifier(SettingsCatalogData.minimalLyricsControlsID)
            .settingsAnchor(SettingsCatalogData.minimalLyricsControlsID)
            if !minimal {
                Toggle(isOn: Binding(
                    get: { controls.usesOwnButtons },
                    set: { lyricsStorage = controls.settingUsesOwnButtons($0, cover: coverLayout).encoded() }
                )) {
                    SettingsInfoLabel("player_controls_lyrics_own_buttons") { Text("player_controls_lyrics_own_buttons_footer") }
                }
            }
        }

        if minimal {
            MinimalLyricsSlotsSection(controls: controls, coverHeader: coverLayout.action(in: .header)) {
                editing = .minimalLyrics($0)
            }
        } else {
            Section {
                SlotChoiceRow(
                    title: "player_controls_slot_lyrics_extra",
                    symbol: controls.headerExtra?.editorSymbol,
                    value: controls.headerExtra?.editorTitleKey ?? "player_controls_empty"
                ) { editing = .lyricsExtra }
                ForEach(NowPlayingControlSlot.single) { slot in
                    SlotChoiceRow(
                        title: slot.editorTitleKey,
                        symbol: lyricsLayout.action(in: slot)?.editorSymbol,
                        value: lyricsLayout.action(in: slot)?.editorTitleKey ?? "player_controls_empty",
                        isEnabled: controls.usesOwnButtons
                    ) { editing = .lyrics(.slot(slot)) }
                }
            } header: {
                SettingsInfoHeader("player_controls_slots_title") {
                    Text(controls.usesOwnButtons
                        ? LocalizedStringKey("player_controls_lyrics_preview_footer_own")
                        : LocalizedStringKey("player_controls_lyrics_preview_footer_follow"))
                }
            }

            NowPlayingBarSection(
                bar: lyricsLayout.bar,
                capacity: previewCanvas.barCapacity,
                isEnabled: controls.usesOwnButtons,
                select: { editing = .lyrics($0) },
                move: { lyricsStorage = controls.movingOwnBar(fromOffsets: $0, toOffset: $1).encoded() },
                remove: { lyricsStorage = controls.placingOwnButton(nil, at: .bar($0)).encoded() }
            )
            LyricsVisibilitySections(storage: $lyricsStorage)
        }

        Section {
            Button("player_controls_reset") {
                lyricsStorage = minimal ? controls.resettingMinimalSlots().encoded() : ""
            }
            .disabled(minimal ? controls.minimalSlotsAreDefault : controls.isDefault)
        }
    }
}
#endif
