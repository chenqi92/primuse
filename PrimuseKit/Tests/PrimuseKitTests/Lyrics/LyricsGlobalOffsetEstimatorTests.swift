import Foundation
import Testing
@testable import PrimuseKit

@Suite("歌词整体偏移估计")
struct LyricsGlobalOffsetEstimatorTests {
    private typealias Window = (start: TimeInterval, end: TimeInterval)

    private static let frameDuration: TimeInterval = 0.01
    private static let noiseFloorDB: Float = -60

    /// 同一个种子每次给出同一串数。
    private struct Noise {
        var state: UInt64

        /// 0..<1。
        mutating func unit() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / 9_007_199_254_740_992
        }
    }

    /// 一首歌的样子:前奏 14 秒,每段四行(两行连着、换气、再两行),段与段之间隔 6~8 秒间奏。
    private static func songWindows(verses: Int = 6) -> [Window] {
        var windows: [Window] = []
        var time: TimeInterval = 14
        for verse in 0..<verses {
            for line in 0..<4 {
                let length = 3.2 + 0.4 * Double((verse + line) % 3)
                windows.append((start: time, end: time + length))
                time += length + (line % 2 == 0 ? 0.25 : 1.1)
            }
            time += 6 + 2 * Double(verse % 2)
        }
        return windows
    }

    /// 人声强弱:歌词各行挪 `shift` 秒之后的时间窗里高出底噪 28 dB,其余是底噪,都带 ±4 dB 的抖动。
    private static func envelope(
        singing windows: [Window],
        shiftedBy shift: TimeInterval,
        duration: TimeInterval,
        seed: UInt64 = 7
    ) -> LyricsGlobalOffsetEstimator.Envelope {
        var noise = Noise(state: seed)
        let count = Int(duration / frameDuration)
        var energy = [Float](repeating: 0, count: count)
        for frame in 0..<count {
            let time = Double(frame) * frameDuration
            let isSinging = windows.contains { $0.start + shift <= time && time < $0.end + shift }
            let jitter = (noise.unit() * 2 - 1) * 4
            energy[frame] = Float(Double(noiseFloorDB) + (isSinging ? 28 : 0) + jitter)
        }
        return LyricsGlobalOffsetEstimator.Envelope(
            energyDB: energy,
            frameDuration: frameDuration,
            noiseFloorDB: noiseFloorDB
        )
    }

    @Test("歌声比歌词晚、早或者正好,都估得出来,差不过 0.1 秒", arguments: [2.3, -4.15, 0.0])
    func recoversKnownShift(shift: TimeInterval) throws {
        let windows = Self.songWindows()
        let envelope = Self.envelope(singing: windows, shiftedBy: shift, duration: 190)
        let estimate = try #require(LyricsGlobalOffsetEstimator.estimate(envelope: envelope, windows: windows))
        #expect(abs(estimate.delay - shift) <= 0.1)
        #expect(estimate.confidence >= LyricsGlobalOffsetEstimator.minimumConfidence)
        #expect(estimate.confidence <= 1)
    }

    @Test("只写了每行开头的歌词(行尾靠下一行推)也估得出来")
    func recoversShiftFromLineStartsOnly() throws {
        var lines: [LyricLine] = []
        var time: TimeInterval = 18
        for verse in 0..<5 {
            for line in 0..<6 {
                lines.append(LyricLine(id: "l\(lines.count)", timestamp: time, text: "line", isSynchronized: true))
                time += 4.1 + 0.3 * Double((verse * 3 + line) % 4)
            }
            time += 11 + 3 * Double(verse % 2)
        }
        let windows = KaraokeLineWindowPolicy.windows(in: lines).map { (start: $0.start, end: $0.end) }
        #expect(LyricsGlobalOffsetEstimator.hasComparableStructure(lines: lines))
        let envelope = Self.envelope(singing: windows, shiftedBy: 1.6, duration: 240)
        let estimate = try #require(LyricsGlobalOffsetEstimator.estimate(envelope: envelope, lines: lines))
        #expect(abs(estimate.delay - 1.6) <= 0.1)
    }

    @Test("人声是一条平线时不给结果")
    func flatEnvelopeIsInconclusive() {
        var noise = Noise(state: 99)
        let energy = (0..<19_000).map { _ in Float(-50 + (noise.unit() * 2 - 1) * 3) }
        let envelope = LyricsGlobalOffsetEstimator.Envelope(
            energyDB: energy,
            frameDuration: Self.frameDuration,
            noiseFloorDB: -52
        )
        #expect(LyricsGlobalOffsetEstimator.vocalActivity(of: envelope) == nil)
        #expect(LyricsGlobalOffsetEstimator.estimate(envelope: envelope, windows: Self.songWindows()) == nil)
    }

    @Test("声音一阵一阵的但和歌词对不上号时不给结果", arguments: [UInt64(3), 11, 29])
    func unrelatedBurstsAreInconclusive(seed: UInt64) {
        var noise = Noise(state: seed)
        let count = 19_000
        var energy: [Float] = []
        energy.reserveCapacity(count)
        while energy.count < count {
            let length = Int((0.6 + 3.4 * noise.unit()) / Self.frameDuration)
            let isLoud = noise.unit() < 0.5
            for _ in 0..<length where energy.count < count {
                energy.append(Float(-60 + (isLoud ? 26 : 0) + (noise.unit() * 2 - 1) * 4))
            }
        }
        let envelope = LyricsGlobalOffsetEstimator.Envelope(
            energyDB: energy,
            frameDuration: Self.frameDuration,
            noiseFloorDB: Self.noiseFloorDB
        )
        // 这条曲线有起有落(不是平线),是可信度那一关把它挡下来的。
        #expect(LyricsGlobalOffsetEstimator.vocalActivity(of: envelope) != nil)
        #expect(LyricsGlobalOffsetEstimator.estimate(envelope: envelope, windows: Self.songWindows()) == nil)
    }

    @Test("歌词从头唱到尾没有停顿、或者只有两三行时不给结果")
    func lyricsWithoutGapsAreInconclusive() {
        let continuous: [Window] = (0..<40).map { (start: 10 + 4 * Double($0), end: 14 + 4 * Double($0)) }
        let continuousEnvelope = Self.envelope(singing: continuous, shiftedBy: 1, duration: 190)
        #expect(LyricsGlobalOffsetEstimator.LyricStructure(windows: continuous) == nil)
        #expect(LyricsGlobalOffsetEstimator.estimate(envelope: continuousEnvelope, windows: continuous) == nil)

        let few = Array(Self.songWindows().prefix(3))
        let fewEnvelope = Self.envelope(singing: few, shiftedBy: 1, duration: 190)
        #expect(LyricsGlobalOffsetEstimator.estimate(envelope: fewEnvelope, windows: few) == nil)
    }

    @Test("差得比刻度尺还远时不给结果,不把峰顶在边上的数当真", arguments: [12.0, -13.0])
    func shiftBeyondSearchRangeIsInconclusive(shift: TimeInterval) {
        let windows = Self.songWindows()
        let envelope = Self.envelope(singing: windows, shiftedBy: shift, duration: 190)
        #expect(LyricsGlobalOffsetEstimator.estimate(envelope: envelope, windows: windows) == nil)
    }

    @Test("连着的行并成一段,停够久的段头才算开口")
    func structureMergesBreathsAndFindsPhraseOnsets() throws {
        let windows: [Window] = [
            (start: 10, end: 13), (start: 13.2, end: 16),   // 0.2 秒:换气,并进上一段
            (start: 16.6, end: 19),                         // 0.6 秒:算停顿,但不够久,不算开口
            (start: 25, end: 28), (start: 27, end: 30),     // 对唱叠着的两行
            (start: .nan, end: 40), (start: 50, end: 50),   // 写坏的行不算
        ]
        let structure = try #require(LyricsGlobalOffsetEstimator.LyricStructure(windows: windows))
        #expect(structure.segments.map(\.start) == [10, 16.6, 25])
        #expect(structure.segments.map(\.end) == [16, 19, 30])
        #expect(structure.phraseOnsets == [10, 25])
    }

    @Test("拿声学分析的结果当输入时,第 0 帧的时间跟着分析窗走")
    func envelopeFromProfileKeepsFrameTiming() {
        let profile = VocalAcousticProfile(
            sampleRate: 16_000,
            hopSize: 160,
            fftSize: 1_024,
            frameDuration: 0.01,
            voiceEnergyDB: [-60, -40, -30],
            noiseFloorDB: -58,
            onsets: []
        )
        let envelope = LyricsGlobalOffsetEstimator.Envelope(profile: profile)
        #expect(envelope.energyDB == [-60, -40, -30])
        #expect(envelope.frameDuration == 0.01)
        #expect(envelope.noiseFloorDB == -58)
        #expect(abs(envelope.firstFrameTime - 0.032) < 0.000_001)
    }

    @Test("五分钟的歌、401 个候选偏移,一次估计远不到一秒")
    func fiveMinuteSongStaysCheap() throws {
        let windows = Self.songWindows(verses: 11)
        let envelope = Self.envelope(singing: windows, shiftedBy: -1.35, duration: 300)
        #expect(envelope.energyDB.count == 30_000)
        let clock = ContinuousClock()
        var estimate: LyricsGlobalOffsetEstimator.Estimate?
        let elapsed = clock.measure {
            estimate = LyricsGlobalOffsetEstimator.estimate(envelope: envelope, windows: windows)
        }
        let found = try #require(estimate)
        #expect(abs(found.delay - -1.35) <= 0.1)
        // 每个候选只走「段数 + 开口数」那么多步;调试编译下也就几毫秒,这里留足余量。
        #expect(elapsed < .seconds(1))
    }
}
