import Foundation
import Testing
@testable import PrimuseKit

@Suite("Single-track inspection")
struct TrackInspectionTests {
    private func inspect(_ left: [Float], right: [Float]? = nil, rate: Double = 48_000,
                         chunk: Int = 8192) throws -> TrackInspection {
        let analyzer = try TrackInspectionAnalyzer(sampleRate: rate, channels: right == nil ? 1 : 2)
        for start in stride(from: 0, to: left.count, by: chunk) {
            let range = start..<min(start + chunk, left.count)
            try left[range].withUnsafeBufferPointer { l in
                if let right {
                    try right[range].withUnsafeBufferPointer { try analyzer.append(left: l, right: $0) }
                } else { try analyzer.append(left: l) }
            }
        }
        return try analyzer.finish()
    }

    @Test(arguments: [44100.0, 48000.0, 96000.0])
    func antiphaseDoesNotHideSignal(rate: Double) throws {
        let tone = (0..<Int(rate)).map { Float(0.1 * sin(2 * .pi * 1000 * Double($0) / rate)) }
        let result = try inspect(tone, right: tone.map(-), rate: rate, chunk: 997)
        #expect(abs(try #require(result.integratedLUFS) + 20) < 0.1)
        #expect(abs(try #require(result.samplePeakDBFS) + 20) < 0.02)
        #expect(abs(try #require(result.peakToLoudness)) < 0.3)
        #expect(result.waveform[0].low < -0.099 && result.waveform[0].high > 0.099)
        #expect(result.suspectedClips == 0)
        let width = result.waveform.count
        let rows = result.spectrum.count / width
        let column = (0..<rows).map { result.spectrum[(rows - 1 - $0) * width] }
        let strongest = try #require(column.indices.max(by: { column[$0] < column[$1] }))
        #expect(abs(strongest - Int(2000 * Double(rows) / rate)) <= 1)
        #expect((196...206).contains(column[strongest]))
    }

    @Test func interSamplePeakWithoutClipping() throws {
        let values: [Float] = [0.78, 0.78, -0.78, -0.78]
        let pcm = (0..<48000).map { values[$0 % 4] }
        let result = try inspect(pcm)
        #expect(try #require(result.samplePeakDBFS) < -2)
        #expect(try #require(result.truePeakDBTP) > 0)
        #expect(result.suspectedClips == 0)
    }

    @Test func clippingIsPerRailAndContinuousAcrossBothBoundaries() throws {
        var pcm = [Float](repeating: 0, count: 5000)
        pcm[2046...2052] = [1, 1, 1, 1, 1, 1, 1]
        pcm[3000...3004] = [-1, 1, 1, -1, 1]
        pcm[4997...4999] = [-1, -1, -1]
        let a = try inspect(pcm, chunk: 2047)
        let b = try inspect(pcm)
        #expect(a.suspectedClips == 2)
        #expect(a.waveform.map(\.suspectedClip) == [false, true, true])
        #expect(a.truePeakDBTP == b.truePeakDBTP)
        #expect(a.waveform == b.waveform && a.spectrum == b.spectrum && a.attacks == b.attacks)
    }

    @Test func silenceAndShortInputDoNotInventReadings() throws {
        let quiet = try inspect([Float](repeating: 0, count: 192000))
        #expect(quiet.integratedLUFS == nil && quiet.loudnessRangeLU == nil && quiet.peakToLoudness == nil)
        #expect(quiet.truePeakDBTP == nil && quiet.samplePeakDBFS == nil)
        #expect(quiet.attacks.isEmpty && quiet.spectrum.allSatisfy { $0 == 0 })
        let short = try inspect([0.5])
        #expect(short.integratedLUFS == nil && short.samplePeakDBFS != nil)
        #expect(throws: TrackInspection.Failure.self) { try inspect([]) }
        #expect(throws: TrackInspection.Failure.self) { try inspect([.nan, 0]) }
        #expect(throws: TrackInspection.Failure.self) { try inspect([1], rate: .infinity) }
    }

    @Test func steppedDynamicsAndBoundedOverview() throws {
        let rate = 48000
        let quiet = (0..<rate).map { Float(0.02 * sin(2 * .pi * 1000 * Double($0) / Double(rate))) }
        let loud = quiet.map { $0 * 10 }
        let analyzer = try TrackInspectionAnalyzer(sampleRate: Double(rate), channels: 1)
        for i in 0..<50 {
            try (i < 25 ? quiet : loud).withUnsafeBufferPointer { try analyzer.append(left: $0) }
        }
        let result = try analyzer.finish()
        #expect(result.duration == 50)
        #expect(abs(try #require(result.loudnessRangeLU) - 20) < 0.1)
        #expect((512...1024).contains(result.waveform.count))
        #expect(result.spectrum.count == result.waveform.count * 128)
        #expect(result.waveform[0].high < 0.021 && result.waveform.last!.high > 0.19)
        #expect(throws: TrackInspection.Failure.self) { try analyzer.finish() }
    }

    @Test func sharpAndRoundedAttacksHaveDifferentRiseTimes() throws {
        var pcm = [Float](repeating: 0, count: 96000)
        pcm[4800] = 0.8
        for ms in 1...15 { pcm[52800 + 48 * ms] = Float(ms) / 20 }
        let result = try inspect(pcm, chunk: 173)
        try #require(result.attacks.count == 2)
        #expect(abs(result.attacks[0].time - 0.1) < 0.001)
        #expect(result.attacks[0].riseMilliseconds < 1)
        #expect(result.attacks[1].riseMilliseconds >= 10)
        #expect(result.attacks[1].envelope.count == 96)
    }

    @Test func fastOverviewBuildsSpectrumWithoutDeepStatsAndPreservesDurationHint() throws {
        let rate = 48_000.0
        let tone = (0..<8192).map { Float(0.5 * sin(2 * .pi * 1000 * Double($0) / rate)) }
        let analyzer = try TrackInspectionAnalyzer(
            sampleRate: rate,
            channels: 1,
            mode: .fastOverview,
            totalDurationHint: 245.5
        )
        try tone.withUnsafeBufferPointer { try analyzer.append(left: $0) }
        let result = try analyzer.finish()
        #expect(result.isFastOverview)
        #expect(result.duration == 245.5)
        #expect(!result.waveform.isEmpty)
        #expect(result.spectrum.count == result.waveform.count * 128)
        #expect(result.samplePeakDBFS != nil)
        #expect(result.truePeakDBTP == nil)
        #expect(result.integratedLUFS == nil)
        #expect(result.loudnessRangeLU == nil)
        #expect(result.peakToLoudness == nil)
        #expect(result.attacks.isEmpty)
    }

    @Test func frequencyTickLegendScalesAcrossSampleRatesAndExpandedMode() {
        let compact44 = TrackInspection.frequencyTickKHz(sampleRate: 44_100, expanded: false)
        #expect(compact44.count == 5)
        #expect(abs(compact44.first! - 22.05) < 0.01)
        #expect(compact44.last == 0)

        let expanded44 = TrackInspection.frequencyTickKHz(sampleRate: 44_100, expanded: true)
        #expect(expanded44.count >= 10)
        #expect(expanded44.contains(20))
        #expect(expanded44.contains(16))
        #expect(expanded44.contains(10))
        #expect(expanded44.last == 0)

        let expanded96 = TrackInspection.frequencyTickKHz(sampleRate: 96_000, expanded: true)
        #expect(abs(expanded96.first! - 48.0) < 0.01)
        #expect(expanded96.contains(40))
        #expect(expanded96.contains(20))
        #expect(expanded96.last == 0)
    }
}
