import PrimuseKit
import SwiftUI

/// 「播放时间段」与「片段导出」菜单项：音乐显示时间段 + 导出，播客与有声书自动仅显示片段导出。
/// 读写都走 `SongPlaybackRangeStore`，不依赖环境，菜单放在单独的宿主里也能用。
struct SongPlaybackRangeMenuItems: View {
    let song: Song
    var showsPlaybackRange = true
    var showsClipExport = true
    let onEdit: (SongPlaybackRangeEditor.Purpose) -> Void

    /// 菜单项和歌曲行设置里「播放时间段」那一行共用的图标。
    nonisolated static let playbackRangeSymbol = "selection.pin.in.out"

    var body: some View {
        let store = SongPlaybackRangeStore.shared
        if showsPlaybackRange, SongPlaybackRangeAvailability.supports(song) {
            if let range = store.range(for: song) {
                Toggle(isOn: Binding(
                    get: { range.isEnabled },
                    set: { store.setEnabled($0, for: song) }
                )) {
                    Label {
                        Text("playback_range_title")
                        Text(verbatim: SongPlaybackRangePolicy.rangeLabel(range))
                    } icon: {
                        Image(systemName: Self.playbackRangeSymbol)
                    }
                    .labelStyle(.titleAndIcon)
                }
                Button { onEdit(.playbackRange) } label: {
                    Label(String(localized: "playback_range_edit"), systemImage: "slider.horizontal.3")
                        .labelStyle(.titleAndIcon)
                }
            } else {
                Button { onEdit(.playbackRange) } label: {
                    Label(String(localized: "playback_range_set"), systemImage: Self.playbackRangeSymbol)
                        .labelStyle(.titleAndIcon)
                }
            }
        }
        if showsClipExport, SongPlaybackRangeAvailability.supportsClipExport(song) {
            Button { onEdit(.clip) } label: {
                Label(SongPlaybackRangeEditor.clipMenuTitle, systemImage: SongPlaybackRangeEditor.clipSymbol)
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

extension SongPlaybackRangeMenuItems {
    /// 歌曲行的单曲菜单:「播放时间段」与「铃声与导出」各按这份菜单给的几项显示(`SongRowPreferences`)。
    init(song: Song, shown: SongRowMenuActions, onEdit: @escaping (SongPlaybackRangeEditor.Purpose) -> Void) {
        self.init(
            song: song,
            showsPlaybackRange: shown.contains(.playbackRange),
            showsClipExport: shown.contains(.clipExport),
            onEdit: onEdit
        )
    }
}
