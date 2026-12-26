import Foundation
import Testing

@testable import PrimuseKit

@Suite("Karaoke quick sing & presets")
struct KaraokeQuickSingPolicyTests {
    @Test("Quick vocal presets map cleanly to mix values and recognize near matches")
    func presets() {
        #expect(KaraokeSingAlongPreset.instrumental.mix == KaraokeSingAlongMix(vocal: 0, backing: 1))
        #expect(KaraokeSingAlongPreset.guide.mix == KaraokeSingAlongMix(vocal: 0.15, backing: 1))
        #expect(KaraokeSingAlongPreset.original.mix == KaraokeSingAlongMix(vocal: 1, backing: 1))

        #expect(KaraokeSingAlongPreset.matching(.init(vocal: 0.01, backing: 1)) == .instrumental)
        #expect(KaraokeSingAlongPreset.matching(.init(vocal: 0.12, backing: 0.99)) == .guide)
        #expect(KaraokeSingAlongPreset.matching(.init(vocal: 0.99, backing: 1)) == .original)
        #expect(KaraokeSingAlongPreset.matching(.init(vocal: 0.50, backing: 1)) == nil)
        #expect(KaraokeSingAlongPreset.matching(.init(vocal: 0, backing: 0.70)) == nil)
    }

    @Test("Hold-to-sing slide threshold, take duration gate, and singing mix ducking")
    func quickSingPolicy() {
        #expect(!KaraokeQuickSingPolicy.shouldLock(translationY: -20))
        #expect(KaraokeQuickSingPolicy.shouldLock(translationY: -40))
        #expect(KaraokeQuickSingPolicy.shouldLock(translationY: -95))

        #expect(!KaraokeQuickSingPolicy.shouldSettleTake(duration: 0.45))
        #expect(KaraokeQuickSingPolicy.shouldSettleTake(duration: 1.0))

        // Singing while set to Original (100% vocal) ducks original lead down to 15% guide level.
        let ducked = KaraokeQuickSingPolicy.singingMix(from: .init(vocal: 1.0, backing: 1.0))
        #expect(ducked.vocal == 0.15)
        #expect(ducked.backing == 1.0)

        // Singing while set to Pure Accompaniment (0% vocal) keeps 0% vocal.
        let instrumental = KaraokeQuickSingPolicy.singingMix(from: .init(vocal: 0, backing: 0.85))
        #expect(instrumental.vocal == 0)
        #expect(instrumental.backing == 0.85)
    }

    @Test("Quick-take scorer judges ad-hoc sections even without timed lyric lines")
    func linelessPitchScoring() throws {
        var scorer = KaraokeQuickTakeScorer()
        for step in 0..<12 {
            scorer.record(time: Double(step) * 0.05, reference: 60.0, sung: 60.15)
        }
        let onPitch = try #require(scorer.currentResult())
        #expect(onPitch.isPitchJudged)
        #expect(onPitch.score >= 90)
        #expect(onPitch.grade == .s)

        scorer.reset()
        #expect(scorer.currentResult() == nil)
        for step in 0..<12 {
            scorer.record(time: Double(step) * 0.05, reference: 60.0, sung: 63.5)
        }
        let offPitch = try #require(scorer.currentResult())
        #expect(offPitch.isPitchJudged)
        #expect(offPitch.score < 40)
    }

    @Test("Quick-take scorer falls back to voice presence when no reference pitch is available")
    func presenceFallbackScoring() throws {
        var scorer = KaraokeQuickTakeScorer()
        for step in 0..<10 {
            scorer.record(time: Double(step) * 0.05, reference: nil, sung: step < 7 ? 62.0 : nil)
        }
        let result = try #require(scorer.currentResult())
        #expect(!result.isPitchJudged)
        #expect(result.score >= 75)
    }

    @Test("Quick-sing uses transient spectral fallback when Sing-Along is disabled")
    func audioControlModeSelection() {
        #expect(
            KaraokeQuickSingPolicy.audioControlMode(
                isSingAlongEnabled: false,
                supportsKaraokeVocalReduction: true
            ) == .directSpectralFallback
        )
        #expect(
            KaraokeQuickSingPolicy.audioControlMode(
                isSingAlongEnabled: true,
                supportsKaraokeVocalReduction: false
            ) == .singAlongCapture
        )
        #expect(
            KaraokeQuickSingPolicy.audioControlMode(
                isSingAlongEnabled: false,
                supportsKaraokeVocalReduction: false
            ) == .none
        )
    }
}
