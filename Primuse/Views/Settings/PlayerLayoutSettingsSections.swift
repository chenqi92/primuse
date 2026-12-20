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
                    GramophoneDiscPicker().pickerStyle(.segmented)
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
#endif
