import Foundation
import Testing
@testable import PrimuseKit

@Suite("Neural lyric aligner frontend")
struct NeuralLyricAlignerFrontendTests {
    /// Deterministic broadband + swept-sine test signal (3.0 s @ 16 kHz) matching the Python
    /// reference generator so all 64 Mel bins and reflect-padded boundary frames are verified.
    private static func makeBroadbandSignal() -> [Float] {
        let count = 48_000
        var wav = [Float](repeating: 0, count: count)
        var state: UInt64 = 123_456_789
        for i in 0..<count {
            state = (state &* 1_103_515_245 &+ 12_345) & 0x7FFF_FFFF
            let noise = (Double(state) / Double(0x7FFF_FFFF)) * 2.0 - 1.0
            let t = Double(i) / 16_000.0
            let tone = 0.25 * sin(2.0 * Double.pi * (220.0 + 1_800.0 * t / 3.0) * t)
            wav[i] = Float(0.15 * noise + tone)
        }
        return wav
    }

    @Test("Log-Mel extraction matches Python training frontend across all bands and boundary frames")
    func logMelMatchesTrainingFrontend() {
        let wav = Self.makeBroadbandSignal()
        let extractor = NeuralLyricAlignerFrontend.FeatureExtractor()
        let mel = extractor.extractWindow(from: wav, startSample: 0)
        #expect(mel.count == NeuralLyricAlignerFrontend.melBins * NeuralLyricAlignerFrontend.framesPerWindow)

        let minVal = mel.min() ?? .nan
        let maxVal = mel.max() ?? .nan
        let meanVal = mel.reduce(0.0) { $0 + Double($1) } / Double(mel.count)
        #expect(abs(minVal - (-1.2616341)) < 5e-4, "min mismatch: \(minVal)")
        #expect(abs(maxVal - 1.2491528) < 5e-4, "max mismatch: \(maxVal)")
        #expect(abs(meanVal - (-0.2091935)) < 5e-4, "mean mismatch: \(meanVal)")

        let golden: [(mel: Int, frame: Int, expected: Float)] = [
            (0, 0, 0.2284422),
            (0, 150, -0.7189021),
            (0, 299, -0.5085819),
            (5, 1, 1.0343127),
            (12, 77, -0.3375592),
            (25, 149, -0.3067107),
            (38, 220, -0.2601008),
            (52, 40, -0.0729551),
            (60, 298, 0.0504597),
            (63, 0, 0.1443766),
            (63, 150, 0.0462198),
            (63, 299, 0.1785853),
        ]
        for entry in golden {
            let actual = mel[entry.mel * NeuralLyricAlignerFrontend.framesPerWindow + entry.frame]
            #expect(
                abs(actual - entry.expected) < 5e-4,
                "Mismatch at (\(entry.mel), \(entry.frame)): actual=\(actual), expected=\(entry.expected)"
            )
        }
    }

    @Test("Pure silence stays clamped cleanly by the -4.0 dB reference floor without NaNs")
    func silenceFloorIsFiniteAndStable() {
        let silence = [Float](repeating: 0, count: 48_000)
        let extractor = NeuralLyricAlignerFrontend.FeatureExtractor()
        let mel = extractor.extractWindow(from: silence, startSample: 0)

        let expected: Float = -0.8782313
        let allFinite = mel.allSatisfy(\.isFinite)
        #expect(allFinite)
        for value in mel {
            #expect(abs(value - expected) < 1e-4, "Silence value mismatch: \(value)")
        }
    }

    @Test("Non-finite PCM samples are sanitized without producing NaN features")
    func nonFiniteSamplesAreSanitized() {
        var corrupted = Self.makeBroadbandSignal()
        corrupted[0] = .nan
        corrupted[512] = .infinity
        corrupted[10_000] = -.infinity
        corrupted[47_840] = .nan
        let extractor = NeuralLyricAlignerFrontend.FeatureExtractor()
        let mel = extractor.extractWindow(from: corrupted, startSample: 0)
        let allValid = mel.allSatisfy { $0.isFinite && $0 >= -2.5 && $0 <= 2.0 }
        #expect(allValid)
    }

    @Test("Window planning and overlap-add stitching preserve constant probabilities without edge seams")
    func overlapAddStitchingPreservesConstantAndRampedSignals() {
        // 5.2 s @ 16 kHz = 83,200 samples = 520 frames -> 3 windows: [0..299], [150..449], [300..519]
        let (totalFrames, windows) = NeuralLyricAlignerFrontend.planWindows(sampleCount: 83_200)
        #expect(totalFrames == 520)
        #expect(windows.count == 3)
        #expect(windows[0].startFrame == 0 && windows[0].isFirst && !windows[0].isLast)
        #expect(windows[1].startFrame == 150 && !windows[1].isFirst && !windows[1].isLast)
        #expect(windows[2].startFrame == 300 && windows[2].validFrames == 220 && windows[2].isLast)

        var acc = NeuralLyricAlignerFrontend.OverlapAccumulator(totalFrames: totalFrames)
        for slice in windows {
            var probs = [Float](repeating: 0, count: NeuralLyricAlignerFrontend.framesPerWindow * 3)
            for local in 0..<slice.validFrames {
                let g = slice.startFrame + local
                let pOnset = Float((g % 50) == 10 ? 0.8 : 0.05)
                let pSilence = Float(g < 100 ? 0.9 : 0.1)
                let pVocal = max(0, 1.0 - pSilence - pOnset)
                probs[local * 3] = pSilence
                probs[local * 3 + 1] = pOnset
                probs[local * 3 + 2] = pVocal
            }
            acc.addWindow(slice: slice, frameProbs3: probs)
        }
        let pred = acc.finalize()
        #expect(pred.frameCount == 520)
        for g in 0..<totalFrames {
            let expectedOnset: Float = (g % 50) == 10 ? 0.8 : 0.05
            let expectedVocal: Float = g < 100 ? 0.1 : 0.9
            #expect(abs(pred.onsetProbabilities[g] - expectedOnset) < 1e-5)
            #expect(abs(pred.vocalActivityProbabilities[g] - expectedVocal) < 1e-5)
        }
    }

    @Test("Peak picker fires at exact 0 ms onset frames and suppresses double-peaks within 60 ms")
    func peakPickerHasZeroLagAndRefractorySuppression() {
        var probs = [Float](repeating: 0.02, count: 200)
        // True peak at frame 50 (0.50 s) with nearby weaker secondary bump at frame 53 (30 ms later -> suppressed).
        probs[49] = 0.45
        probs[50] = 0.85
        probs[51] = 0.45
        probs[53] = 0.60
        // Second independent peak at frame 120 (1.20 s).
        probs[119] = 0.35
        probs[120] = 0.72
        probs[121] = 0.35

        let onsets = NeuralLyricAlignerFrontend.pickOnsets(onsetProbabilities: probs)
        #expect(onsets.count == 2)
        #expect(abs(onsets[0].time - 0.50) < 1e-6)
        #expect(abs(onsets[1].time - 1.20) < 1e-6)
        #expect(onsets[0].strength > 0.6 && onsets[1].strength > 0.5)
    }

    @Test("Neural VocalAcousticProfile aligns word starts and trims trailing silence with 0 ms offset")
    func neuralProfileDrivesWordAlignerAndOffsetEstimator() throws {
        // 35 s synthetic track with 5 sung phrases shifted by +1.75 s relative to LRC timestamps.
        let totalFrames = 3_500
        let trueShift: TimeInterval = 1.75
        var onsetProbs = [Float](repeating: 0.01, count: totalFrames)
        var vocalProbs = [Float](repeating: 0.04, count: totalFrames)

        let lrcLines: [(start: TimeInterval, duration: TimeInterval, text: String, wordOffsets: [TimeInterval])] = [
            (2.0, 2.4, "一二三四", [0.0, 0.40, 1.10, 1.80]),
            (7.0, 2.2, "五六七八", [0.0, 0.30, 0.90, 1.50]),
            (13.0, 2.5, "春夏秋冬", [0.0, 0.50, 1.20, 1.90]),
            (19.0, 2.2, "东西南北", [0.0, 0.35, 0.85, 1.45]),
            (25.0, 2.4, "风花雪月", [0.0, 0.45, 1.15, 1.75]),
        ]

        for entry in lrcLines {
            let sFrame = Int(((entry.start + trueShift) * 100.0).rounded())
            let eFrame = Int(((entry.start + trueShift + entry.duration) * 100.0).rounded())
            for f in max(0, sFrame)..<min(totalFrames, eFrame) {
                vocalProbs[f] = 0.94
            }
            for offset in entry.wordOffsets {
                let of = Int(((entry.start + trueShift + offset) * 100.0).rounded())
                if of > 0 && of + 1 < totalFrames {
                    onsetProbs[of - 1] = 0.45
                    onsetProbs[of] = 0.88
                    onsetProbs[of + 1] = 0.45
                }
            }
        }

        let predictions = NeuralLyricAlignerFrontend.TrackPredictions(
            onsetProbabilities: onsetProbs,
            vocalActivityProbabilities: vocalProbs
        )
        let profile = NeuralLyricAlignerFrontend.makeVocalProfile(from: predictions)
        #expect(profile.time(for: 0) == 0.0)
        #expect(abs(profile.time(for: 100) - 1.0) < 1e-9)

        // 1. Whole-song LRC auto-offset recovers +1.75 s accurately (lines have real sung ends).
        let unshiftedLines = lrcLines.enumerated().map { idx, item in
            LyricLine(
                id: "L\(idx)",
                timestamp: item.start,
                text: item.text,
                isSynchronized: true,
                endTimestamp: item.start + item.duration
            )
        }
        let envelope = NeuralLyricAlignerFrontend.makeOffsetEnvelope(from: predictions)
        let estimate = try #require(LyricsGlobalOffsetEstimator.estimate(envelope: envelope, lines: unshiftedLines))
        #expect(abs(estimate.delay - trueShift) <= 0.10, "Offset error too large: \(estimate.delay) vs \(trueShift)")
        #expect(estimate.confidence >= LyricsGlobalOffsetEstimator.minimumConfidence)

        // Instrumental (near-zero vocal probability) must be cleanly rejected as inconclusive.
        let instrumental = NeuralLyricAlignerFrontend.TrackPredictions(
            onsetProbabilities: [Float](repeating: 0.01, count: totalFrames),
            vocalActivityProbabilities: [Float](repeating: 0.08, count: totalFrames)
        )
        #expect(LyricsGlobalOffsetEstimator.estimate(
            envelope: NeuralLyricAlignerFrontend.makeOffsetEnvelope(from: instrumental),
            lines: unshiftedLines
        ) == nil)

        // 2. Word alignment on correctly timed first line tracks fast/slow word starts & trims tail silence.
        let first = lrcLines[0]
        let alignedLine = LyricLine(id: "L0", timestamp: first.start + trueShift, text: first.text, isSynchronized: true)
        let window = KaraokeLineWindow(
            lineIndex: 0,
            lineID: "L0",
            voice: .primary,
            start: first.start + trueShift,
            end: first.start + trueShift + 5.0
        )
        let outcome = try #require(AudioWordTimingAligner.alignLine(alignedLine, window: window, profile: profile))
        let syllables = try #require(outcome.syllables)
        #expect(syllables.count == 4)
        for (syl, offset) in zip(syllables, first.wordOffsets) {
            let expected = first.start + trueShift + offset
            #expect(abs(syl.start - expected) <= 0.05, "Word start mismatch: \(syl.start) vs \(expected)")
        }
        let lastEnd = try #require(syllables.last?.end)
        let expectedVocalEnd = first.start + trueShift + first.duration
        #expect(lastEnd < expectedVocalEnd + 0.30, "Failed to trim trailing silence: \(lastEnd) vs \(expectedVocalEnd)")
    }

    @Test("Streaming prefix alignment covers buffered lines with neural timing and leaves unbuffered lines to tightened prosody")
    func streamingPrefixAlignmentCoversBufferedLinesCleanly() throws {
        let totalFrames = 800 // 8.0 s buffered prefix of a 20.0 s track
        var onsetProbs = [Float](repeating: 0.02, count: totalFrames)
        var vocalProbs = [Float](repeating: 0.03, count: totalFrames)
        // Line 0 sung at 1.00, 1.25, 1.50, 1.80 -> vocal ends at 2.30 (before 6.00 next line!)
        for f in 100..<230 { vocalProbs[f] = 0.95 }
        for of in [100, 125, 150, 180] {
            onsetProbs[of - 1] = 0.45
            onsetProbs[of] = 0.90
            onsetProbs[of + 1] = 0.45
        }
        // Line 1 sung at 6.10, 6.45 -> vocal ends at 7.10
        for f in 610..<710 { vocalProbs[f] = 0.92 }
        for of in [610, 645] {
            onsetProbs[of - 1] = 0.45
            onsetProbs[of] = 0.88
            onsetProbs[of + 1] = 0.45
        }

        let profile = NeuralLyricAlignerFrontend.makeVocalProfile(
            from: .init(onsetProbabilities: onsetProbs, vocalActivityProbabilities: vocalProbs)
        )
        let lines = [
            LyricLine(id: "b0", timestamp: 1.0, text: "纸船靠岸", isSynchronized: true),
            LyricLine(id: "b1", timestamp: 6.0, text: "微风", isSynchronized: true),
            LyricLine(id: "u2", timestamp: 12.0, text: "海雾散开以后", isSynchronized: true),
            LyricLine(id: "u3", timestamp: 18.0, text: "灯塔亮起", isSynchronized: true),
        ]

        let partial = NeuralLyricAlignerFrontend.alignBufferedLines(
            lines: lines,
            profile: profile,
            tier: .audioDSP,
            coveredDuration: 8.0,
            isTruncatedPrefix: true
        )
        #expect(partial.isPartial)
        #expect(partial.syllablesByLineID["b0"] != nil)
        #expect(partial.syllablesByLineID["b1"] != nil)
        // Unbuffered future lines must not be stretched across empty profile frames.
        #expect(partial.syllablesByLineID["u2"] == nil)
        #expect(partial.syllablesByLineID["u3"] == nil)

        let b0LastEnd = try #require(partial.syllablesByLineID["b0"]?.last?.end)
        #expect(b0LastEnd < 2.60)

        // Presentation combines neural timing on buffered lines with tightened prosody (< 3.2 s span) on unbuffered 6-char line.
        let presented = SimulatedWordLyricsPolicy.presentation(of: lines, enabled: true, overlay: partial)
        let unbufferedEnd = try #require(presented.lines[2].syllables?.last?.end)
        #expect(unbufferedEnd - 12.0 < 3.2, "6-char unbuffered line should not lag across 5+ seconds: \(unbufferedEnd - 12.0)")
    }
}
