import Foundation
import Testing
@testable import PrimuseKit

/// 跑一遍整首分析（按 4096 个样本一块流式喂）。
func analyzeSongScript(_ song: SongScriptSynthesizer, startTime: TimeInterval = 0) -> SongScript? {
    let analyzer = SongScriptAnalyzer(startTime: startTime)
    song.samples.withUnsafeBufferPointer { buffer in
        var offset = 0
        while offset < buffer.count {
            let count = min(4096, buffer.count - offset)
            analyzer.append(UnsafeBufferPointer(rebasing: buffer[offset..<(offset + count)]))
            offset += count
        }
    }
    return analyzer.finish()
}

@Suite("Song script beats")
struct SongScriptBeatTrackerTests {
    /// 只看 [from, to) 之间的拍：每拍离真值网格最近的那一格有多远（秒）。
    static func errors(_ beats: [Double], period: Double, origin: Double, from: Double, to: Double) -> [Double] {
        offsets(beats, period: period, origin: origin, from: from, to: to).map(abs)
    }

    /// 同上，带正负：正的是拍点比真值晚。
    static func offsets(_ beats: [Double], period: Double, origin: Double, from: Double, to: Double) -> [Double] {
        beats.filter { $0 >= from && $0 < to }.map { beat in
            let step = ((beat - origin) / period).rounded()
            return beat - (origin + step * period)
        }
    }

    static func report(_ name: String, _ script: SongScript, errors: [Double]) {
        let sorted = errors.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let worst = sorted.last ?? 0
        let mean = errors.reduce(0, +) / Double(max(errors.count, 1))
        print("[song-script] \(name): tempo \(script.tempo) beats \(errors.count) median \(median) mean \(mean) "
            + "max \(worst) reliable \(script.beatsReliable)")
    }

    @Test("174 BPM drum and bass is not folded to half, beats within 20 ms")
    func drumAndBassKeepsItsTempo() throws {
        let script = try #require(analyzeSongScript(.drumAndBass()))
        let period = 60.0 / 174
        let errors = Self.errors(script.beatTimes, period: period, origin: 0.5, from: 2, to: 58)
        Self.report("dnb", script, errors: errors)
        let offsets = Self.offsets(script.beatTimes, period: period, origin: 0.5, from: 2, to: 58)
        let bias = offsets.reduce(0, +) / Double(max(offsets.count, 1))
        print("[song-script] dnb signed mean offset \(bias)")
        // 标定过的起音延迟：拍点不系统性地早或晚。
        #expect(abs(bias) < 0.005)
        #expect(abs(script.tempo - 174) < 1.5)
        #expect(errors.count >= Int(56 / period * 0.9))
        #expect(Double(errors.filter { $0 <= 0.020 }.count) >= Double(errors.count) * 0.9)
        #expect(script.beatsReliable)
    }

    @Test("Two-step drum and bass is not folded to half either")
    func twoStepKeepsItsTempo() throws {
        let script = try #require(analyzeSongScript(.drumAndBass(twoStep: true)))
        let period = 60.0 / 174
        let errors = Self.errors(script.beatTimes, period: period, origin: 0.5, from: 2, to: 58)
        Self.report("dnb-two-step", script, errors: errors)
        #expect(abs(script.tempo - 174) < 1.5)
        #expect(Double(errors.filter { $0 <= 0.020 }.count) >= Double(errors.count) * 0.9)
    }

    @Test("87 BPM hip-hop with eighth-note hats is not doubled")
    func hipHopIsNotDoubled() throws {
        let script = try #require(analyzeSongScript(.hipHop()))
        let errors = Self.errors(script.beatTimes, period: 60.0 / 87, origin: 0.5, from: 2, to: 58)
        Self.report("hiphop", script, errors: errors)
        #expect(abs(script.tempo - 87) < 1)
    }

    @Test("124 BPM four-on-the-floor stays at 124")
    func fourOnTheFloor() throws {
        let script = try #require(analyzeSongScript(.fourOnTheFloor()))
        let errors = Self.errors(script.beatTimes, period: 60.0 / 124, origin: 0.5, from: 2, to: 58)
        Self.report("house", script, errors: errors)
        #expect(abs(script.tempo - 124) < 1)
        #expect(Double(errors.filter { $0 <= 0.020 }.count) >= Double(errors.count) * 0.9)
    }

    @Test("Dynamic programming follows the onset peaks at the given period")
    func dynamicProgrammingFindsPeaks() {
        var onset = [Double](repeating: 0, count: 1000)
        for frame in stride(from: 13, to: 1000, by: 40) { onset[frame] = 5 }
        let beats = SongScriptBeatTracker.track(onset: onset, period: 40)
        #expect(beats.count >= 23)
        #expect(beats.allSatisfy { $0 % 40 == 13 })
    }
}

@Suite("Song script sections")
struct SongScriptSegmenterTests {
    @Test("A-B-A-B: cuts within one bar, repeats share a group, the louder repeated group is the chorus")
    func verseChorusStructure() throws {
        let script = try #require(analyzeSongScript(.verseChorusSong()))
        let starts = script.segments.map(\.startBeat)
        print("[song-script] abab: tempo \(script.tempo) starts \(starts) groups \(script.segments.map(\.group)) "
            + "kinds \(script.segments.map(\.kind.rawValue)) phase \(script.downbeatPhase)")
        #expect(abs(script.tempo - 120) < 1)
        try #require(script.segments.count == 4)
        for (index, expected) in [32, 64, 96].enumerated() {
            #expect(abs(starts[index + 1] - expected) <= 4)
        }
        let groups = script.segments.map(\.group)
        #expect(groups[0] == groups[2])
        #expect(groups[1] == groups[3])
        #expect(groups[0] != groups[1])
        #expect(script.segments[1].kind == .chorus)
        #expect(script.segments[3].kind == .chorus)
        #expect(script.segments[0].kind == .verse)
        #expect(script.segments[2].kind == .verse)
        #expect(script.climaxes.map(\.segment) == [1, 3])
        #expect(script.climaxes.allSatisfy { $0.buildStartBeat < script.segments[$0.segment].startBeat })
    }

    @Test("Cuts snap to the nearest downbeat")
    func snapsToDownbeats() {
        let novelty = [Double](repeating: 0, count: 64)
        #expect(SongScriptSegmenter.snapToDownbeat(17, beatsPerBar: 4, phase: 0, novelty: novelty) == 16)
        #expect(SongScriptSegmenter.snapToDownbeat(19, beatsPerBar: 4, phase: 0, novelty: novelty) == 20)
        #expect(SongScriptSegmenter.snapToDownbeat(18, beatsPerBar: 4, phase: 1, novelty: novelty) == 17)
    }
}

@Suite("Song script section labels")
struct SongScriptSectionLabelerTests {
    /// 每段 `bars` 小节、每拍同样的值。
    static func features(_ sections: [(bars: Int, db: Double, low: Double, onsets: Double, chord: Int)])
        -> (SongScriptBeatFeatures, [Range<Int>]) {
        var total: [Double] = []
        var low: [Double] = []
        var onsets: [Double] = []
        var chroma: [[Double]] = []
        var ranges: [Range<Int>] = []
        for section in sections {
            let start = total.count
            let beats = section.bars * 4
            for beat in 0..<beats {
                total.append(section.db + Double(beat % 4) * 0.01)
                low.append(section.low)
                onsets.append(section.onsets)
                var row = [Double](repeating: 0.05, count: 12)
                row[section.chord % 12] = 1
                chroma.append(row)
            }
            ranges.append(start..<(start + beats))
        }
        let timbre = total.map { _ in [Double](repeating: 0, count: 12) }
        let features = SongScriptBeatFeatures(totalDB: total, lowShare: low, onsetCount: onsets, chroma: chroma, timbre: timbre)
        return (features, ranges)
    }

    @Test("A quiet breakdown followed by a loud, bass-heavy repeat is a drop")
    func dropAfterBreakdown() {
        let (features, ranges) = Self.features([
            (8, -30, -8, 0.5, 0),   // 前奏
            (8, -18, -6, 1.5, 2),   // 主歌
            (8, -31, -10, 0.3, 4),  // 安静段
            (8, -8, 2, 2.5, 7),     // drop
            (8, -18, -6, 1.5, 2),   // 主歌
            (8, -31, -10, 0.3, 4),  // 安静段
            (8, -8, 2, 2.5, 7),     // drop
            (8, -32, -8, 0.4, 9),   // 尾奏
        ])
        let groups = [0, 1, 2, 3, 1, 2, 3, 4]
        let result = SongScriptSectionLabeler.label(ranges: ranges, groups: groups, features: features, beatsPerBar: 4)
        let kinds = result.segments.map(\.kind)
        #expect(kinds == [.intro, .verse, .breakdown, .drop, .verse, .breakdown, .drop, .outro])
        #expect(result.climaxes.map(\.segment) == [3, 6])
        for climax in result.climaxes {
            let start = result.segments[climax.segment].startBeat
            #expect(climax.buildStartBeat <= start - 4)
            #expect(climax.buildStartBeat >= start - 32)
        }
        #expect(result.segments[3].energyRank <= 1)
    }

    @Test("A verse that ramps up hands the climax a build that starts before the chorus downbeat")
    func buildBeforeChorus() {
        let sections: [(bars: Int, db: Double, low: Double, onsets: Double, chord: Int)] = [
            (8, -20, -6, 1, 0), (8, -8, -6, 2, 5), (8, -20, -6, 1, 0), (8, -8, -6, 2, 5),
        ]
        let (base, ranges) = Self.features(sections)
        var features = base
        for beat in 16..<32 { features.totalDB[beat] = -20 + Double(beat - 16) * 0.8 }
        let result = SongScriptSectionLabeler.label(ranges: ranges, groups: [0, 1, 0, 1], features: features, beatsPerBar: 4)
        #expect(result.segments.map(\.kind) == [.verse, .chorus, .verse, .chorus])
        let first = result.climaxes.first
        #expect(first?.segment == 1)
        #expect((first?.buildStartBeat ?? 99) < 28)
        #expect((first?.buildStartBeat ?? 0) >= 14)
    }

    @Test("Percentiles spread the whole song and average ties")
    func percentiles() {
        #expect(SongScriptSectionLabeler.percentiles([3, 1, 2]) == [1, 0, 0.5])
        #expect(SongScriptSectionLabeler.percentiles([1, 1, 2]) == [0.25, 0.25, 1])
    }

    @Test("Mode needs a clear major or minor profile")
    func modeFromChroma() {
        var major = [Double](repeating: 0, count: 12)
        for pitch in [0, 4, 7, 0, 4, 7, 2, 5, 9, 11] { major[pitch] += 1 }
        let (features, _) = Self.features([(2, -20, 0, 1, 0)])
        var tuned = features
        tuned.chroma = tuned.chroma.map { _ in SongScriptBeatFeatures.unit(major) }
        #expect(SongScriptSectionLabeler.mode(of: 0..<8, features: tuned) == .major)
        tuned.chroma = tuned.chroma.map { _ in [Double](repeating: 1, count: 12) }
        #expect(SongScriptSectionLabeler.mode(of: 0..<8, features: tuned) == nil)
    }
}
