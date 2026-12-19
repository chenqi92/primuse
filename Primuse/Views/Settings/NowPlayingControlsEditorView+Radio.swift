#if os(iOS)
import PrimuseKit
import SwiftUI

/// 电台播放页最下面那一排:按住拖动排序、开关显隐(隔空播放也能关)。另有音量条开关。
struct RadioControlsSections: View {
    @Binding var storage: String

    private var layout: NowPlayingRadioControlLayout { .decode(storage) }

    var body: some View {
        PlayerArtworkStyleSection(
            key: PlayerAppearancePreferences.radioArtworkStyleKey,
            scaleKey: NowPlayingArtworkCardSize.radioKey,
            page: .radio,
            title: "player_radio_artwork_style_title",
            footer: "player_artwork_style_radio_footer"
        )

        NowPlayingTransportStyleSection(
            playKey: PlayerAppearancePreferences.radioPlayButtonStyleKey,
            skipKey: PlayerAppearancePreferences.radioSkipButtonStyleKey,
            info: "player_transport_style_radio_footer"
        )

        let items = layout.order.filter(\.isOfferedInEditor)
        Section {
            ForEach(items) { item in
                Toggle(isOn: Binding(
                    get: { layout.isShown(item) },
                    set: { storage = layout.settingItem(item, shown: $0).encoded() }
                )) {
                    Label {
                        Text(item.editorTitleKey)
                    } icon: {
                        Image(systemName: item.editorSymbol)
                    }
                }
            }
            .onMove { source, destination in
                // 列表里可能少了不列的项(平板上的横竖屏切换),位置换回整串里的再挪。
                let order = layout.order
                let from = IndexSet(source.compactMap { order.firstIndex(of: items[$0]) })
                var to = order.count
                if destination < items.count, let index = order.firstIndex(of: items[destination]) {
                    to = index
                }
                storage = layout.movingItems(fromOffsets: from, toOffset: to).encoded()
            }
        } header: {
            SettingsInfoHeader("player_controls_radio_items_header") {
                Text("player_controls_radio_items_footer")
            }
        }

        Section {
            Toggle(isOn: Binding(
                get: { layout.showsVolumeBar },
                set: { storage = layout.settingShowsVolumeBar($0).encoded() }
            )) {
                Label {
                    SettingsInfoLabel("player_volume_bar") {
                        Text("player_controls_radio_volume_footer")
                    }
                } icon: {
                    Image(systemName: "speaker.wave.2")
                }
            }
        }

        Section {
            Button("player_controls_reset") {
                storage = ""
            }
            .disabled(layout.isDefault)
        }
    }
}

extension NowPlayingRadioControlItem {
    var editorSymbol: String {
        switch self {
        case .airPlay: "airplayaudio"
        case .info: "waveform"
        case .share: "square.and.arrow.up"
        case .history: "clock.arrow.circlepath"
        case .sleepTimer: "moon.zzz"
        case .voiceBoost: "waveform.circle"
        case .orientation: "rectangle.landscape.rotate"
        }
    }

    var editorTitleKey: LocalizedStringKey {
        switch self {
        case .airPlay: "player_controls_action_airplay"
        case .info: "player_controls_radio_info"
        case .share: "share"
        case .history: "radio_detail_heard_title"
        case .sleepTimer: "sleep_timer"
        case .voiceBoost: "spoken_word_voice_boost"
        case .orientation: "player_controls_action_orientation"
        }
    }

    /// 这台设备的编辑页里列不列出来:横竖屏切换只在手机上列。
    @MainActor
    var isOfferedInEditor: Bool {
        self != .orientation || NowPlayingControlsEditorView.offersOrientationControl
    }
}
#endif
