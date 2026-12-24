import PrimuseKit
import SwiftUI

/// 「播放时间段」与「片段导出」菜单项：音乐显示时间段 + 导出，播客与有声书自动仅显示片段导出。
/// 读写都走 `SongPlaybackRangeStore`，不依赖环境，菜单放在单独的宿主里也能用。
struct SongPlaybackRangeMenuItems: View {
    /// 取这首歌此刻的资料。菜单开着时后台可能给它换了标签：开关要连歌名、歌手和时长一起记，拨的那一刻再取。
    let currentSong: () -> Song?
    var showsPlaybackRange = true
    var showsClipExport = true
    /// 歌曲行交来的那一行。行换了资料，这几项连同 `onEdit` 带着的歌一起换成新的；播放页点下去再取，不给。
    var rowSong: Song?
    let onEdit: (SongPlaybackRangeEditor.Purpose) -> Void

    /// 菜单项和歌曲行设置里「播放时间段」那一行共用的图标。
    nonisolated static let playbackRangeSymbol = "selection.pin.in.out"

    /// 这几项此刻的样子。播放页上同一首歌只换了标签、封面不算变。
    struct Shown: Equatable {
        var songID: String?
        var rowSong: Song?
        var offersPlaybackRange = false
        var range: SongPlaybackRange?
        var offersClipExport = false
    }

    static func shown(
        for song: Song?, rowSong: Song? = nil, showsPlaybackRange: Bool, showsClipExport: Bool,
        store: SongPlaybackRangeStore = .shared
    ) -> Shown {
        guard let song else { return Shown() }
        let offersPlaybackRange = showsPlaybackRange && SongPlaybackRangeAvailability.supports(song)
        return Shown(
            songID: song.id,
            rowSong: rowSong,
            offersPlaybackRange: offersPlaybackRange,
            range: offersPlaybackRange ? store.range(for: song) : nil,
            offersClipExport: showsClipExport && SongPlaybackRangeAvailability.supportsClipExport(song)
        )
    }

    var body: some View {
        StableMenuContent(Self.shown(
            for: currentSong(), rowSong: rowSong,
            showsPlaybackRange: showsPlaybackRange, showsClipExport: showsClipExport
        )) { shown in
            if shown.offersPlaybackRange {
                if let range = shown.range {
                    Toggle(isOn: Binding(
                        get: { range.isEnabled },
                        set: { isEnabled in
                            guard let song = currentSong(), song.id == shown.songID else { return }
                            SongPlaybackRangeStore.shared.setEnabled(isEnabled, for: song)
                        }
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
            if shown.offersClipExport {
                Button { onEdit(.clip) } label: {
                    Label(SongPlaybackRangeEditor.clipMenuTitle, systemImage: SongPlaybackRangeEditor.clipSymbol)
                        .labelStyle(.titleAndIcon)
                }
            }
        }
    }
}

extension SongPlaybackRangeMenuItems {
    /// 歌曲行的单曲菜单:「播放时间段」与「铃声与导出」各按这份菜单给的几项显示(`SongRowPreferences`)。
    init(song: Song, shown: SongRowMenuActions, onEdit: @escaping (SongPlaybackRangeEditor.Purpose) -> Void) {
        self.init(
            currentSong: { song },
            showsPlaybackRange: shown.contains(.playbackRange),
            showsClipExport: shown.contains(.clipExport),
            rowSong: song,
            onEdit: onEdit
        )
    }
}
