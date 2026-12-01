import Foundation
import Testing
@testable import PrimuseKit

@Suite("歌词跟拍校准")
struct LyricsTapSyncPolicyTests {
    private let lines = [
        LyricLine(id: "intro", timestamp: 1, text: "Intro", isSynchronized: true),
        LyricLine(id: "blank", timestamp: 5, text: "  ", isSynchronized: true),
        LyricLine(id: "plain", timestamp: 6, text: "Not timed", isSynchronized: false),
        LyricLine(id: "first", timestamp: 6.5, text: " First line ", isSynchronized: true),
        LyricLine(id: "first-translation", timestamp: 6.5, text: "Translated", isSynchronized: true),
        LyricLine(id: "second", timestamp: 9, text: "Second line", isSynchronized: true),
        LyricLine(id: "third", timestamp: 30, text: "Third line", isSynchronized: true),
    ]

    @Test("摆出来的是三秒之后第一句带时间、有字的歌词")
    func picksFirstUsableLineAfterTheLead() throws {
        let target = try #require(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 2.9))
        #expect(target.lineID == "first")
        #expect(target.text == "First line")
        #expect(target.timestamp == 6.5)
        #expect(target.chosenAt == 2.9)
        // 正好差三秒的那一句也算。
        #expect(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 3.5)?.lineID == "first")
        #expect(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 3.6)?.lineID == "second")
        #expect(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 0, leadTime: 0)?.lineID == "intro")
    }

    @Test("后面没有歌词、歌词不带时间、播放时间不是数时没有可点的一句")
    func noTargetWithoutUpcomingLine() {
        #expect(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 27.5) == nil)
        #expect(LyricsTapSyncPolicy.nextTarget(in: [], playbackTime: 0) == nil)
        let plain = [LyricLine(id: "a", timestamp: 0, text: "Plain text", isSynchronized: false)]
        #expect(LyricsTapSyncPolicy.nextTarget(in: plain, playbackTime: -10) == nil)
        #expect(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: .nan) == nil)
        #expect(LyricsTapSyncPolicy.target(keeping: nil, in: lines, playbackTime: .infinity) == nil)
    }

    @Test("不按时间排的歌词取时间最早的那一句")
    func unorderedLinesPickTheEarliest() {
        let shuffled = [lines[6], lines[5], lines[3]]
        #expect(LyricsTapSyncPolicy.nextTarget(in: shuffled, playbackTime: 0)?.lineID == "first")
    }

    @Test("摆着的那一句留到点下去,或者过了它写的时间 12 秒")
    func keepsTheTargetUntilItExpires() throws {
        let target = try #require(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 2.9))
        // 这一句写的时间早过了(歌词写早了),人还在等它唱到。
        #expect(LyricsTapSyncPolicy.target(keeping: target, in: lines, playbackTime: 12) == target)
        #expect(LyricsTapSyncPolicy.target(keeping: target, in: lines, playbackTime: 18.5) == target)
        let replaced = try #require(LyricsTapSyncPolicy.target(keeping: target, in: lines, playbackTime: 18.6))
        #expect(replaced.lineID == "third")
        #expect(replaced.chosenAt == 18.6)
        #expect(LyricsTapSyncPolicy.target(keeping: nil, in: lines, playbackTime: 2.9) == target)
    }

    @Test("进度往回拖、歌词换了一份,摆着的那一句作废重选")
    func reselectsAfterSeekingBackOrNewLyrics() throws {
        let target = try #require(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 20))
        #expect(target.lineID == "third")
        // 往回拖了一点点(不到一秒)不算。
        #expect(LyricsTapSyncPolicy.target(keeping: target, in: lines, playbackTime: 19.5) == target)
        #expect(LyricsTapSyncPolicy.target(keeping: target, in: lines, playbackTime: 2)?.lineID == "first")

        let reparsed = lines.map { line in
            var copy = line
            copy.id = "new-" + line.id
            return copy
        }
        #expect(LyricsTapSyncPolicy.target(keeping: target, in: reparsed, playbackTime: 21)?.lineID == "new-third")
    }

    @Test("换一句:跳到后面的一句,同一时间戳上的译文行不算")
    func skipsToALaterLine() throws {
        let target = try #require(LyricsTapSyncPolicy.nextTarget(in: lines, playbackTime: 2.9))
        let next = try #require(LyricsTapSyncPolicy.target(after: target, in: lines, playbackTime: 3))
        #expect(next.lineID == "second")
        #expect(next.chosenAt == 3)
        // 播放早就过了摆着的那一句,下一句照样留够三秒。
        #expect(LyricsTapSyncPolicy.target(after: target, in: lines, playbackTime: 8)?.lineID == "third")
        let last = try #require(LyricsTapSyncPolicy.target(after: next, in: lines, playbackTime: 3))
        #expect(last.lineID == "third")
        #expect(LyricsTapSyncPolicy.target(after: last, in: lines, playbackTime: 3) == nil)
    }

    @Test("点下去的那一刻减去这一句写的时间,取到 0.1 秒、夹在刻度尺范围里")
    func tapDelayIsRoundedAndClamped() throws {
        let target = LyricsTapSyncPolicy.Target(lineID: "x", text: "x", timestamp: 10, chosenAt: 5)
        // 唱到得比写的晚:歌词往后挪。
        #expect(LyricsTapSyncPolicy.delay(tappedAt: 12.34, target: target) == 2.3)
        // 唱到得比写的早:歌词往前挪。
        #expect(LyricsTapSyncPolicy.delay(tappedAt: 9.42, target: target) == -0.6)
        #expect(LyricsTapSyncPolicy.delay(tappedAt: 10.02, target: target) == 0)
        #expect(LyricsTapSyncPolicy.delay(tappedAt: 40, target: target) == LyricsTimingPolicy.range)
        #expect(LyricsTapSyncPolicy.delay(tappedAt: 0, target: target) == -LyricsTimingPolicy.range)
        #expect(LyricsTapSyncPolicy.delay(tappedAt: .nan, target: target) == nil)
    }
}
