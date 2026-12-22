import PrimuseKit
import SwiftUI

enum NowPlayingAudioPanel: Identifiable {
    case equalizer, effects

    var id: Self { self }
}

#if os(iOS)
struct NowPlayingAudioSheet: View {
    let panel: NowPlayingAudioPanel
    let player: AudioPlayerService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch panel {
                case .equalizer: EqualizerView().environment(player.equalizerService)
                case .effects: AudioEffectsView().environment(player.audioEffectsService)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .playerPresentationColorScheme()
    }
}
#endif

/// 「更多」里的均衡器子菜单:第一项「关闭」,往下是预设(与均衡器页的卡片同序),
/// 最后一项打开完整的均衡器页。自己读 `EqualizerService`,开关、换预设只重画这一小块,
/// 不经过外层那份菜单快照。
struct NowPlayingEqualizerMenu: View {
    let eq: EqualizerService
    let bypassTitle: String?
    let onAdjust: () -> Void
    let onShowBypassNotice: () -> Void

    var body: some View {
        if bypassTitle != nil {
            // 高保真直通不经过均衡器。系统菜单里置灰的项点不动,所以这里不置灰:
            // 副标题写明原因,点了弹说明,可以一键切到音效输出。
            Button(action: onShowBypassNotice) { label }
        } else {
            presetMenu
        }
    }

    private var presetMenu: some View {
        Menu {
            Section {
                Picker(selection: Binding(
                    get: { eq.menuSelectionID },
                    set: { eq.selectFromMenu($0) }
                )) {
                    Text("eq_menu_off")
                        .tag(EqualizerService.menuOffID)
                    ForEach(eq.menuPresets) { preset in
                        Text(verbatim: preset.localizedName)
                            .tag(preset.id)
                    }
                } label: {
                    Text("equalizer")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Section {
                Button(action: onAdjust) {
                    Label(String(localized: "eq_menu_adjust"), systemImage: "slider.horizontal.3")
                }
            }
        } label: {
            label
        }
    }

    private var label: some View {
        Label {
            Text("equalizer")
            Text(verbatim: bypassTitle ?? eq.menuSelectionTitle)
        } icon: {
            Image(systemName: "slider.vertical.3")
        }
    }
}
