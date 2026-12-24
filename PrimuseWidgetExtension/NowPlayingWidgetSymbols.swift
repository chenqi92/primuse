import Foundation
import PrimuseKit

/// 旁边已经写着「正在播放 / 已暂停」的小图标:只说这是哪一类内容,状态留给文字。
func nowPlayingKindSymbol(_ state: PlaybackState) -> String {
    state.isLiveStream || state.isSpokenWord ? state.listeningSpace.systemImage : PlaybackGlyph.nowPlaying
}

/// 锁屏组件的状态图标:没有状态文字也动不了,在放画这一类内容的图标,暂停画三角(`PlaybackGlyph` 第 3 条)。
/// 直播一直是电台图标。
func nowPlayingStateMark(_ state: PlaybackState) -> String {
    let kind = nowPlayingKindSymbol(state)
    return state.isLiveStream ? kind : PlaybackGlyph.mark(isPlaying: state.isPlaying, playing: kind)
}

/// 状态图标的读屏文字。不写的话系统按图标的名字念,暂停时会念成「播放」。
func nowPlayingStateLabel(isPlaying: Bool) -> String {
    PMString(isPlaying ? "ext.widget.nowPlaying.playing" : "ext.widget.nowPlaying.paused")
}
