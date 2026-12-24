import Foundation
import Testing
@testable import PrimuseKit

@Suite("PlaybackGlyph")
struct PlaybackGlyphTests {
    @Test("按钮画点下去会发生的事")
    func buttonsShowTheAction() {
        #expect(PlaybackGlyph.button(isPlaying: false) == "play.fill")
        #expect(PlaybackGlyph.button(isPlaying: true) == "pause.fill")
    }

    @Test("直播电台没有暂停，在放时是停止")
    func liveStationsStop() {
        #expect(PlaybackGlyph.button(isPlaying: true, isLive: true) == "stop.fill")
        #expect(PlaybackGlyph.button(isPlaying: false, isLive: true) == "play.fill")
    }

    @Test("电台连接中点下去就是停掉，歌曲加载中点下去是继续播放")
    func connectingOnlyCountsForLiveStations() {
        #expect(PlaybackGlyph.button(isPlaying: false, isLive: true, isConnecting: true) == "stop.fill")
        #expect(PlaybackGlyph.button(isPlaying: true, isLive: true, isConnecting: true) == "stop.fill")
        #expect(PlaybackGlyph.button(isPlaying: false, isConnecting: true) == "play.fill")
        #expect(PlaybackGlyph.button(isPlaying: true, isConnecting: true) == "pause.fill")
    }

    @Test("按钮的名字和图标取自同一个动作")
    func actionsAndSymbolsAgree() {
        #expect(PlaybackGlyph.Action(isPlaying: false) == .play)
        #expect(PlaybackGlyph.Action(isPlaying: true) == .pause)
        #expect(PlaybackGlyph.Action(isPlaying: true, isLive: true) == .stop)
        #expect(PlaybackGlyph.Action(isPlaying: false, isLive: true, isConnecting: true) == .stop)
        #expect(PlaybackGlyph.Action.allCases.map(\.symbol) == ["play.fill", "pause.fill", "stop.fill"])
    }

    @Test("静止的标记：在放是波形或内容图标，暂停是三角，不画双竖线")
    func marksNeverShowPause() {
        #expect(PlaybackGlyph.nowPlaying == "waveform")
        #expect(PlaybackGlyph.mark(isPlaying: true) == "waveform")
        #expect(PlaybackGlyph.mark(isPlaying: true, playing: "music.note") == "music.note")
        #expect(PlaybackGlyph.mark(isPlaying: false) == "play.fill")
        #expect(PlaybackGlyph.mark(isPlaying: false, playing: "text.quote") == "play.fill")
        for isPlaying in [true, false] {
            #expect(PlaybackGlyph.mark(isPlaying: isPlaying) != "pause.fill")
        }
    }
}
