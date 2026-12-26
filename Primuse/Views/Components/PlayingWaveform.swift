import PrimuseKit
import SwiftUI

/// 「正在播的是这一首」的波形（`PlaybackGlyph` 第 2 条）。单独一个视图:播放、暂停只重画这一个图标;
/// 只有正在播的那一行会建它,别的行不观察播放状态。播放时律动,暂停或减少动态效果时停在完整的静止波形。
///
/// 读屏念「正在播放 / 已暂停」:多数行没有别的文字说这是正在播的那一首,图标的自动名字（「波形」）又说明不了什么。
/// 自己写了整行读屏文字、或把封面整块藏起来的行不受影响。
struct SongRowPlayingWaveform: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isRenderingSceneActive) private var isRenderingSceneActive
    @State private var isRenderingVisible = true
    /// 不传时跟着环境里的 `.tint`(主题色)。Mac 上 `Color.accentColor` 是系统强调色而不是主题色,
    /// 两端共用的地方别传它,传 `PMColor.brand` 或不传。
    var tint: Color?
    var font: Font = .caption

    var body: some View {
        Image(systemName: PlaybackGlyph.nowPlaying)
            .font(font)
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tint))
            .symbolEffect(
                .variableColor.iterative,
                isActive: player.isPlaying && !reduceMotion && isRenderingSceneActive && isRenderingVisible
            )
            .onRenderingVisibilityChange { isRenderingVisible = $0 }
            .accessibilityLabel(Text(player.isPlaying ? "now_playing" : "ambient_mixer_paused"))
    }
}

extension PlaybackGlyph.Action {
    /// 播放按钮的名字(悬停提示与读屏)。
    var titleKey: LocalizedStringKey {
        switch self {
        case .play: "play"
        case .pause: "pause"
        case .stop: "radio_stop"
        }
    }
}
