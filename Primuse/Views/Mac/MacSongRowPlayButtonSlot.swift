#if os(macOS)
import SwiftUI

/// 歌曲表格序号那一格。「单击歌曲」设为选中时单击只选中,指针停在行上时这一格换成播放键,
/// 点一下就播放(同「音乐」App 与 Spotify);设为播放、在多选里或没给播放动作时照旧显示 `content`。
/// 悬停状态来自行底色那一层(`macSongScrollingRowSurface`)。
struct MacSongRowPlayButtonSlot<Content: View>: View {
    @Environment(\.macSongRowHovered) private var isRowHovered
    @AppStorage(SongRowClickBehavior.storageKey)
    private var clickBehaviorRawValue = SongRowClickBehavior.defaultValue.rawValue

    let isSelectionActive: Bool
    let onPlay: (() -> Void)?
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack(alignment: .leading) {
            if isRowHovered, !isSelectionActive, let onPlay,
               SongRowClickBehavior.resolved(clickBehaviorRawValue).clickSelects {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                        .frame(width: 22, height: 22, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("play"))
                .pmFadeTransition()
            } else {
                content()
            }
        }
    }
}
#endif
