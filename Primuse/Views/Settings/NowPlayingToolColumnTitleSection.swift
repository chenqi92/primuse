#if os(iOS)
import PrimuseKit
import SwiftUI

/// 「播放页样式与按钮 › 音乐 › 封面」里 iPhone Duo 才有的一节:按钮排进侧边竖栏时歌名旁还能另放的两格
/// (`NowPlayingToolColumnTitleControls`,默认空着)。没有竖栏的设备不列出来。「按钮放在侧边竖栏」关着时
/// 这两格不起作用:照样看得见、点得到,点了说明原因并给一键打开。
struct NowPlayingToolColumnTitleSection: View {
    let select: (NowPlayingToolColumnTitleSlot) -> Void

    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    @AppStorage(NowPlayingBarToolColumnPolicy.storageKey)
    private var toolColumnEnabled = NowPlayingBarToolColumnPolicy.enabledByDefault
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(NowPlayingToolColumnTitleControls.storageKey) private var titleStorage = ""
    @State private var showsColumnOffNote = false

    var body: some View {
        if verticalBarEdge != nil {
            Section {
                row(.primary)
                    .settingsAnchor("appearance.playerToolColumnTitleButtons")
                row(.secondary)
            } header: {
                SettingsInfoHeader("player_controls_tool_column_title_setting") {
                    Text("player_controls_tool_column_title_footer")
                }
            }
            .alert(Text("player_bar_tool_column"), isPresented: $showsColumnOffNote) {
                Button("player_controls_tool_column_title_turn_on") { toolColumnEnabled = true }
                Button("cancel", role: .cancel) {}
            } message: {
                Text("player_controls_tool_column_title_off_message")
            }
        }
    }

    private func row(_ slot: NowPlayingToolColumnTitleSlot) -> some View {
        let choice = NowPlayingToolColumnTitleControls.decode(titleStorage).choice(in: slot)
        let shown: NowPlayingControlAction? = switch choice {
        case .followHeader:
            NowPlayingToolColumnTitleControls.followedHeaderAction(NowPlayingControlLayout.decode(storage).action(in: .header))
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
        ) {
            if toolColumnEnabled { select(slot) } else { showsColumnOffNote = true }
        }
        .opacity(toolColumnEnabled ? 1 : 0.5)
    }
}

extension NowPlayingToolColumnTitleSlot {
    var editorTitleKey: LocalizedStringKey {
        switch self {
        case .primary: "player_controls_slot_tool_column_title_primary"
        case .secondary: "player_controls_slot_tool_column_title_secondary"
        }
    }
}
#endif
