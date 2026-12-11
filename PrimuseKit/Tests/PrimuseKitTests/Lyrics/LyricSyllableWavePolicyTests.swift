import Foundation
import Testing
@testable import PrimuseKit

@Suite("LyricSyllableWavePolicy")
struct LyricSyllableWavePolicyTests {
    typealias Policy = LyricSyllableWavePolicy

    private func syllable(_ start: TimeInterval, _ duration: TimeInterval, text: String = "啊") -> LyricSyllable {
        LyricSyllable(text: text, start: start, end: start + duration, endTiming: .explicit)
    }

    /// 在一个字从开唱前到落回之后的整段时间里取样,返回最高的浪。
    private func peak(of syllable: LyricSyllable) -> Double {
        let end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(for: syllable)
        var best = 0.0
        var time = syllable.start - 0.5
        while time <= end + 1 {
            best = max(best, Policy.crest(for: syllable, at: time))
            time += 0.01
        }
        return best
    }

    @Test("Off by default; reduce motion, Low Power Mode and heat each switch it off")
    func gating() {
        #expect(!Policy.enabledByDefault)
        #expect(Policy.isActive(isEnabled: true, reduceMotion: false, isLowPowerMode: false, isThermallyConstrained: false))
        #expect(!Policy.isActive(isEnabled: false, reduceMotion: false, isLowPowerMode: false, isThermallyConstrained: false))
        #expect(!Policy.isActive(isEnabled: true, reduceMotion: true, isLowPowerMode: false, isThermallyConstrained: false))
        #expect(!Policy.isActive(isEnabled: true, reduceMotion: false, isLowPowerMode: true, isThermallyConstrained: false))
        #expect(!Policy.isActive(isEnabled: true, reduceMotion: false, isLowPowerMode: false, isThermallyConstrained: true))
    }

    @Test("A sung word rises, then settles back half a second after it ends")
    func riseAndFall() {
        let word = syllable(10, 0.4)
        #expect(Policy.crest(for: word, at: 9.9) == 0)
        #expect(Policy.crest(for: word, at: 10) == 0)
        #expect(Policy.crest(for: word, at: 10 + ImmersiveSyllableCrestPolicy.crestAttack) == 1)
        #expect(Policy.crest(for: word, at: 10.3) == 1)
        let falling = Policy.crest(for: word, at: 10.4 + ImmersiveSyllableCrestPolicy.crestRelease / 2)
        #expect(falling > 0 && falling < 1)
        #expect(Policy.crest(for: word, at: 10.4 + ImmersiveSyllableCrestPolicy.crestRelease + 0.001) == 0)
        #expect(Policy.crest(for: word, at: 30) == 0)
    }

    @Test("The crest travels along the line: earlier words settle while the sung one is up and later ones wait")
    func crestTravels() {
        let line = (0..<6).map { syllable(Double($0) * 0.3, 0.3) }
        let crests = Policy.crests(for: line, at: 0.95)
        // 0.95 秒时第 4 个字(0.9 起)刚开唱、正在升起,刚唱完的第 3 个字正在落回,再早的已经落平,后面的还没起。
        #expect(crests[3] > 0)
        #expect(crests[4] == 0 && crests[5] == 0)
        #expect(crests[0] == 0)
        #expect(crests[2] > crests[1])
        #expect(crests[2] < 1)
    }

    /// US12592007:浪高不看字唱多久。从 0.1 秒到 6 秒的字,升到的高度都一样,唱完后落回用的时间也一样,
    /// 不存在「超过某个时长就变高、变亮、多停」的分界。
    @Test("Every word reaches the same height and settles in the same time, however long it is sung")
    func noDurationDependence() {
        let durations = stride(from: 0.1, through: 6.0, by: 0.1).map { $0 }
        let peaks = durations.map { peak(of: syllable(5, $0)) }
        for value in peaks {
            #expect(abs(value - 1) < 1e-9)
        }
        for duration in durations {
            let word = syllable(5, duration)
            let end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(for: word)
            // 唱完后同一时刻的浪高与时长无关。
            #expect(abs(Policy.crest(for: word, at: end + 0.25) - Policy.crest(for: syllable(5, 1), at: 6.25)) < 1e-9)
            #expect(Policy.crest(for: word, at: end + ImmersiveSyllableCrestPolicy.crestRelease + 0.001) == 0)
        }
        // 上浮与放大的幅度是固定的常数,和默认上浮一样。
        #expect(Policy.liftRatio == LyricSyllableEmphasisPolicy.raisedLiftRatio)
        #expect(Policy.scaleBoost == LyricSyllableEmphasisPolicy.raisedScale)
    }

    /// 独唱歌词里长音会有额外的强调(`sustainedEmphasis`),波浪不看它:长音和普通字的浪一样高。
    @Test("A held note that gets sustained emphasis in the default effect rides the same wave as any other word")
    func heldNoteRidesTheSameWave() {
        let line = [syllable(0, 0.3, text: "我"), syllable(0.3, 0.3, text: "爱"), syllable(0.6, 4, text: "你")]
        let emphasis = LyricSyllableEmphasisPolicy.sustainedEmphasis(in: line, isDuet: false)
        #expect(emphasis[2] > 0)
        #expect(emphasis[0] == 0)
        #expect(abs(peak(of: line[2]) - peak(of: line[0])) < 1e-9)
    }

    @Test("Start-only timings use the same inferred end as the sweep")
    func inferredEnds() {
        let first = LyricSyllable(text: "la", start: 0, end: 5, endTiming: .inferred)
        let next = LyricSyllable(text: "la", start: 5, end: 5.3, endTiming: .inferred)
        let end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(for: first, nextSyllableStart: next.start)
        #expect(end < 5)
        let crests = Policy.crests(for: [first, next], at: end + ImmersiveSyllableCrestPolicy.crestRelease + 0.001)
        #expect(crests[0] == 0)
    }
}
