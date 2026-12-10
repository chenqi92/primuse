import Foundation
import Testing
@testable import PrimuseKit

@Suite("播放时检查歌词对不对得上")
struct LyricsPlaybackCheckPolicyTests {
    private func lines(_ times: [TimeInterval], metadata: [String]? = nil) -> [LyricLine] {
        times.enumerated().map { index, time in
            LyricLine(timestamp: time, text: "第 \(index) 句", isSynchronized: true,
                      metadataLines: index == 0 ? metadata : nil)
        }
    }

    @Test("最后一句比歌结束晚出一截才算整份不对，差一点的不算")
    func overrunPastTheSongEndMeansWrongLyrics() {
        #expect(LyricsPlaybackCheckPolicy.looksMismatched(lines: lines([10, 40, 120, 260]), songDuration: 200))
        #expect(!LyricsPlaybackCheckPolicy.looksMismatched(lines: lines([10, 40, 120, 205]), songDuration: 200))
        // 歌词早早唱完、后面是长间奏：对得上，不提示。
        #expect(!LyricsPlaybackCheckPolicy.looksMismatched(lines: lines([10, 20, 30, 40]), songDuration: 300))
    }

    @Test("文件头写的时长比歌长出一截算不对；歌比歌词长（隐藏曲目）不算")
    func declaredLengthLongerThanTheSong() {
        let longer = lines([10, 40, 80, 120], metadata: ["[ti:示例]", "[length: 04:30]"])
        #expect(LyricsPlaybackCheckPolicy.looksMismatched(lines: longer, songDuration: 200))
        let shorter = lines([10, 40, 80, 120], metadata: ["[length:180]"])
        #expect(!LyricsPlaybackCheckPolicy.looksMismatched(lines: shorter, songDuration: 420))
        #expect(LyricsPlaybackCheckPolicy.declaredLength(in: ["[length: 3:45.50]"]) == 225.5)
        #expect(LyricsPlaybackCheckPolicy.declaredLength(in: ["[length: 坏的]", "[ar:歌手]"]) == nil)
    }

    @Test("句子太少、歌太短、没有时间的歌词都不判断")
    func needsEnoughToJudge() {
        #expect(!LyricsPlaybackCheckPolicy.looksMismatched(lines: lines([10, 400]), songDuration: 200))
        #expect(!LyricsPlaybackCheckPolicy.looksMismatched(lines: lines([10, 20, 30, 90]), songDuration: 20))
        let plain = (0..<6).map { LyricLine(timestamp: 0, text: "纯文本 \($0)", isSynchronized: false) }
        #expect(!LyricsPlaybackCheckPolicy.looksMismatched(lines: plain, songDuration: 200))
    }

    @Test("偏移够可信、和现在差 0.3 秒以上才提，按刻度取整")
    func offsetSuggestionNeedsConfidenceAndADifference() {
        #expect(LyricsPlaybackCheckPolicy.offsetSuggestion(estimatedDelay: 0.84, confidence: 0.8, currentDelay: 0) == 0.8)
        #expect(LyricsPlaybackCheckPolicy.offsetSuggestion(estimatedDelay: -1.26, confidence: 0.9, currentDelay: 0) == -1.3)
        #expect(LyricsPlaybackCheckPolicy.offsetSuggestion(estimatedDelay: 0.2, confidence: 0.9, currentDelay: 0) == nil)
        #expect(LyricsPlaybackCheckPolicy.offsetSuggestion(estimatedDelay: 1.0, confidence: 0.9, currentDelay: 0.9) == nil)
        #expect(LyricsPlaybackCheckPolicy.offsetSuggestion(estimatedDelay: 2.0, confidence: 0.3, currentDelay: 0) == nil)
    }

    @Test("没设过时默认是询问，认不出的值也回到询问")
    func modeDefaultsToAsk() {
        #expect(LyricsPlaybackCheckPolicy.mode(rawValue: nil) == .ask)
        #expect(LyricsPlaybackCheckPolicy.mode(rawValue: "bogus") == .ask)
        #expect(LyricsPlaybackCheckPolicy.mode(rawValue: "off") == .off)
    }

    @Test("检查过的歌按先后记，超过上限丢最旧的，再记一次挪到最新")
    func ledgerKeepsTheMostRecentSongs() {
        var ledger = LyricsPlaybackCheckLedger(limit: 3)
        for id in ["a", "b", "c"] { ledger.record(id) }
        ledger.record("a")
        ledger.record("d")
        #expect(ledger.songIDs == ["c", "a", "d"])
        #expect(!ledger.contains("b"))
        #expect(LyricsPlaybackCheckLedger(songIDs: ["1", "2", "3", "4"], limit: 2).songIDs == ["3", "4"])
    }
}
