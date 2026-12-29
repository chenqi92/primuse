import Foundation
import Testing
@testable import PrimuseKit

@Suite("LyricSyllableWavePolicy")
struct LyricSyllableWavePolicyTests {
    typealias Policy = LyricSyllableWavePolicy

    private func syllable(_ start: TimeInterval, _ duration: TimeInterval, text: String = "啊") -> LyricSyllable {
        LyricSyllable(text: text, start: start, end: start + duration, endTiming: .explicit)
    }

    @Test("An early or late cue shares a moving edge with its neighbour", arguments: [-0.045, 0, 0.07])
    func joinedSweep(gap: Double) throws {
        let words = [syllable(1, 0.3), syllable(1.3 + gap, 2.5)]
        let plan = LyricSyllableTransition.plan(for: words)
        try #require(plan.count == 2)
        let middle = 1.3 + gap / 2
        for frame in -15...15 {
            let t = middle + Double(frame) / 120
            #expect(plan[0].sweep(at: t).trailingOpacity == plan[1].sweep(at: t).leadingOpacity)
        }
        #expect(abs(plan[1].sweep(at: middle).leadingOpacity - 0.5) < 1e-8)
        #expect(plan[0].rise(at: middle) < 1)
        #expect(plan[1].rise(at: middle) > 0)
        #expect(plan[1].rise(at: words[1].end) == 1)
    }

    @Test("A held note keeps moving through the tail and freezes at handover")
    func continuousHold() throws {
        let plan = LyricSyllableTransition.plan(for: [syllable(10, 4)], completingBy: 13)
        let note = try #require(plan.first)
        var last = 0.0
        for frame in 1...360 {
            let t = 10 + Double(frame) / 120
            let height = note.rise(at: t)
            let sweep = note.sweep(at: t)
            #expect(height > last && height - last < 0.004)
            #expect(sweep.clearStart >= sweep.solidEnd)
            #expect(sweep.leadingOpacity >= sweep.trailingOpacity)
            last = height
        }
        #expect(note.rise(at: 12.85) - note.rise(at: 12.55) > 0.09)
        #expect(note.rise(at: 13) == 1)
        #expect(note.sweep(at: 13).solidEnd == 1)
        #expect(note.sweep(at: 12.7).solidEnd < 0.95)
    }

    @Test("Breaths, inferred silence and separate voices stay independent")
    func independentEdges() throws {
        for first in [syllable(0, 0.3), syllable(0, 2), LyricSyllable(text: "A", start: 0, end: 1, endTiming: .inferred)] {
            let plan = LyricSyllableTransition.plan(for: [first, syllable(1, 0.3)])
            try #require(plan.count == 2)
            #expect(plan[1].rise(at: 0.99) == 0)
            #expect(plan[1].sweep(at: 0.99).clearStart == 0)
            #expect((plan[0].sweep(at: 0.8).solidEnd == 1) == (first.end <= 1))
        }
        #expect(LyricSyllableTransition.plan(for: [syllable(.nan, 1)]).isEmpty)
        #expect(LyricSyllableTransition.plan(for: [syllable(3, 1)], completingBy: 2).isEmpty)
    }

    @Test("Every word lifts and lights up before a close line change", arguments: [0.08, 0.12, 0.18, 0.24, 0.4])
    func fastHandover(duration: Double) throws {
        let words = Array("轻舟入湾").enumerated().map { index, character in
            syllable(5 + Double(index) * duration, duration, text: String(character))
        }
        let lines = [LyricLine(timestamp: 5, text: "轻舟入湾", syllables: words),
                     LyricLine(timestamp: 5 + 4 * duration, text: "暮色渐浓")]
        let end = try #require(LyricPlaybackPositionPolicy.wordLevelDeactivationTime(
            in: lines, afterLine: 0, lookahead: 0.10))
        let plan = LyricSyllableTransition.plan(for: words, completingBy: end)
        try #require(plan.count == words.count)
        for i in words.indices {
            let note = plan[i]
            let times = stride(from: 4.9, to: end, by: 1.0 / 60)
            let heights = times.map { note.rise(at: $0, settlingWithLine: true) * note.lineHold(at: $0) }
            #expect(heights.max() ?? 0 > 0.92)
            #expect(heights.filter { $0 > 0.05 && $0 < 0.95 }.count >= 2)
            #expect(note.lineHold(at: end) == 0)
            #expect(note.sweep(at: end).solidEnd == 1)
            let fills = times.map { note.sweep(at: $0) }
            #expect(fills.contains { $0.clearStart > 0 && $0.solidEnd < 1 })
            #expect(zip(fills, fills.dropFirst()).allSatisfy {
                $0.solidEnd <= $1.solidEnd && $0.clearStart <= $1.clearStart
            })
            if i > 0 {
                #expect(times.allSatisfy {
                    plan[i - 1].sweep(at: $0).trailingOpacity == note.sweep(at: $0).leadingOpacity
                })
            }
        }
    }

    @Test("A broken or out-of-range cue cannot cancel the rest of the line")
    func badCueStaysLocal() throws {
        let words = [syllable(1, 0.32), syllable(1.32, 0.35), syllable(.nan, 0.2),
                     syllable(2, 0.4), syllable(3, 0.2)]
        let plan = LyricSyllableTransition.plan(for: words, completingBy: 2.8)
        try #require(plan.count == words.count)
        #expect(abs(plan[1].sweep(at: 1.32).leadingOpacity - 0.5) < 1e-8)
        #expect(plan[2].sweep(at: 2.2).clearStart == 0)
        #expect(plan[2].rise(at: 2.2) == 0)
        #expect(plan[3].sweep(at: 1.99).clearStart == 0)
        #expect(plan[3].sweep(at: 2.2).clearStart > 0.5)
        #expect(plan[4].sweep(at: 2.8).clearStart == 0)
    }

    @Test("Sub-frame rounding between rapid cues does not turn them into overlapping vocals")
    func rapidCuesWithRoundedEnds() throws {
        let words = [LyricSyllable(text: "星", start: 160, end: 160.06.nextUp),
                     syllable(160.06, 0.06, text: "河")]
        let plan = LyricSyllableTransition.plan(for: words)
        try #require(plan.count == 2)
        let left = plan[0].sweep(at: 160.06)
        let right = plan[1].sweep(at: 160.06)
        #expect(abs(left.trailingOpacity - 0.5) < 1e-8)
        #expect(left.trailingOpacity == right.leadingOpacity)
    }

    @Test("A long note retains a soft moving edge in both directions of seeking")
    func sustainedFeather() throws {
        let note = try #require(LyricSyllableTransition.plan(for: [syllable(1, 5)]).first)
        for time in [3.5, 2, 5, 3.5] {
            let sweep = note.sweep(at: time)
            #expect(sweep.clearStart - sweep.solidEnd >= 0.25)
            #expect(abs((sweep.solidEnd + sweep.clearStart) / 2 - (time - 1) / 5) < 0.02)
        }
        #expect(note.sweep(at: 1).clearStart == 0)
        #expect(note.sweep(at: 6).solidEnd == 1)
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

    // MARK: - 平缓的浪

    /// 整句走一遍,相邻两帧之间哪个字的浪高变化最大。
    private func largestStep(
        _ line: [LyricSyllable], feel: LyricSyllableWaveFeel, framesPerSecond: Double
    ) -> Double {
        var previous = Policy.crests(for: line, feel: feel, at: line[0].start - 0.5)
        var largest = 0.0
        var frame = 1.0
        while line[0].start - 0.5 + frame / framesPerSecond < line[line.count - 1].end + 1 {
            let now = Policy.crests(for: line, feel: feel, at: line[0].start - 0.5 + frame / framesPerSecond)
            largest = zip(previous, now).reduce(largest) { max($0, abs($1.0 - $1.1)) }
            previous = now
            frame += 1
        }
        return largest
    }

    @Test("Lively is the default and keeps the curve the wave always had")
    func livelyIsTheDefault() {
        #expect(LyricSyllableWaveFeel.defaultValue == .lively)
        #expect(LyricSyllableWaveFeel.allCases.map(\.rawValue) == ["lively", "gentle"])
        for stored in [nil, "", "tidal"] as [String?] {
            #expect(LyricSyllableWaveFeel.resolved(rawValue: stored) == .lively)
        }
        #expect(LyricSyllableWaveFeel.resolved(rawValue: "gentle") == .gentle)

        let line = (0..<6).map { syllable(Double($0) * 0.3, 0.3) }
        for time in stride(from: -0.2, through: 3, by: 0.03) {
            let expected = line.map {
                ImmersiveSyllableCrestPolicy.appearance(start: $0.start, end: $0.end, at: time).crest
            }
            #expect(Policy.crests(for: line, at: time) == expected)
            #expect(Policy.crests(for: line, feel: .lively, at: time) == expected)
        }
    }

    /// 「过渡要平滑,不要突然跳动」:手机、Mac 每秒 60 帧,电视 30 帧。
    @Test("The gentle wave never jumps from one frame to the next")
    func gentleHasNoJump() {
        let line = (0..<12).map { syllable(1 + Double($0) * 0.28, 0.28) }
        #expect(largestStep(line, feel: .gentle, framesPerSecond: 60) < 0.16)
        #expect(largestStep(line, feel: .gentle, framesPerSecond: 30) < 0.32)
        // 同一句在轻快的浪里一帧就走这么多。
        #expect(largestStep(line, feel: .lively, framesPerSecond: 60) > 0.4)
        #expect(largestStep(line, feel: .lively, framesPerSecond: 30) > 0.65)
    }

    @Test("Under the gentle wave the next word is on its way up before it is sung")
    func gentleLeadsIntoTheNextWord() {
        let line = (0..<4).map { syllable(1 + Double($0) * 0.4, 0.4) }
        let justBefore = line[1].start - 0.05
        #expect(Policy.crests(for: line, feel: .gentle, at: justBefore)[1] > 0.25)
        #expect(Policy.crests(for: line, feel: .lively, at: justBefore)[1] == 0)
        // 上一个字这时还在浪尖上,两个字连着。
        #expect(Policy.crests(for: line, feel: .gentle, at: justBefore)[0] == 1)
        #expect(Policy.crests(for: line, feel: .gentle, at: justBefore)[2] == 0)
    }

    /// 一行刚亮起来时没有哪个字已经抬着:句首的字开唱时才起升,别的字最早从上一个字开唱时起升。
    @Test("No word is already raised when its line begins, even in very fast singing")
    func gentleStartsFlat() {
        let fast = [syllable(2, 0.05), syllable(2.05, 0.05), syllable(2.1, 0.4)]
        for time in [1.0, 1.9, 1.99, 2.0] {
            #expect(Policy.crests(for: fast, feel: .gentle, at: time) == [0, 0, 0])
        }
        #expect(Policy.crests(for: fast, feel: .gentle, at: 2.04)[2] == 0)
        #expect(Policy.crests(for: fast, feel: .gentle, at: 2.09)[2] > 0)
        // 时间戳乱了序也不会提前抬起。
        let backwards = [syllable(5, 0.3), syllable(4, 0.3)]
        #expect(Policy.crests(for: backwards, feel: .gentle, at: 3.99)[1] == 0)
    }

    /// US12592007 对平缓的浪同样成立:高度、升的快慢、落的快慢都不看这个字唱多久。
    @Test("The gentle wave gives every word the same height and the same settling, however long it is sung")
    func gentleHasNoDurationDependence() {
        #expect(Policy.gentleAttack < LyricSyllablePlaybackTimingPolicy.minimumTransitionDuration)
        let reference = syllable(5, 1)
        for duration in stride(from: 0.02, through: 6.0, by: 0.11) {
            let word = syllable(5, duration)
            let end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(for: word)
            func crest(_ time: TimeInterval) -> Double {
                Policy.crest(for: word, previousSyllableStart: 4, feel: .gentle, at: time)
            }
            #expect(crest(end) == 1)
            for before in [4.8, 4.9, 5.0, 5.1, 5.16] {
                #expect(crest(before) == Policy.crest(for: reference, previousSyllableStart: 4, feel: .gentle, at: before))
            }
            for after in [0.1, 0.3, 0.5] {
                let settled = Policy.crest(for: reference, previousSyllableStart: 4, feel: .gentle, at: 6 + after)
                #expect(abs(crest(end + after) - settled) < 1e-9)
            }
            #expect(crest(end + Policy.gentleRelease + 0.001) == 0)
        }
    }
}
