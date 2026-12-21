import Foundation
import Testing
@testable import PrimuseKit

@Suite("TTML-equivalent acoustic lyric structure inference")
struct LyricAcousticStructureInferenceTests {
    @Test("v2 multi-head OverlapAccumulator stitches 4-class release, 8-class phoneme and L2-normalized voice features")
    func multiHeadOverlapAccumulatorStitchesCleanly() throws {
        let (totalFrames, windows) = NeuralLyricAlignerFrontend.planWindows(sampleCount: 83_200)
        #expect(totalFrames == 520)
        var acc = NeuralLyricAlignerFrontend.OverlapAccumulator(totalFrames: totalFrames)

        for slice in windows {
            var probs4 = [Float](repeating: 0, count: NeuralLyricAlignerFrontend.framesPerWindow * 4)
            var ph8 = [Float](repeating: 0, count: NeuralLyricAlignerFrontend.framesPerWindow * 8)
            var vf18 = [Float](repeating: 0, count: 75 * 18)
            for local in 0..<slice.validFrames {
                let g = slice.startFrame + local
                probs4[local * 4 + 0] = 0.10 // silence -> vocalActivity = 0.90
                probs4[local * 4 + 1] = (g == 120) ? 0.80 : 0.04
                probs4[local * 4 + 2] = 0.66
                probs4[local * 4 + 3] = (g == 240) ? 0.78 : 0.02
                ph8[local * 8 + 4] = 0.75
                ph8[local * 8 + 0] = 0.25
            }
            let validVf = (slice.validFrames + 3) / 4
            for lv in 0..<validVf {
                vf18[lv * 18 + 0] = 3.0
                vf18[lv * 18 + 1] = 4.0 // L2 norm = 5 -> normalized = (0.6, 0.8)
                vf18[lv * 18 + 16] = 0.70 // duetOverlap
                vf18[lv * 18 + 17] = 0.25 // backingVocal
            }
            acc.addWindow(
                slice: slice,
                frameProbs: probs4,
                classCount: 4,
                phonemeProbs8: ph8,
                voiceFeatures18: vf18
            )
        }

        let pred = acc.finalize()
        let rel = try #require(pred.releaseProbabilities)
        let ph = try #require(pred.phonemeProbabilities)
        let vf = try #require(pred.voiceFeatures)
        #expect(abs(rel[240] - 0.78) < 1e-5)
        #expect(abs(ph[200 * 8 + 4] - 0.75) < 1e-5)
        #expect(abs(vf[30 * 18 + 0] - 0.60) < 1e-4)
        #expect(abs(vf[30 * 18 + 1] - 0.80) < 1e-4)
        #expect(abs(vf[30 * 18 + 16] - 0.70) < 1e-4)
        #expect(abs(vf[30 * 18 + 17] - 0.25) < 1e-4)
    }

    @Test("Phoneme & release refinement locks legato boundaries, projects romanization syllables and unlocks 4s TTML interludes")
    func phonemeAndReleaseRefinementUnlocksInterludesAndRomanization() throws {
        let totalFrames = 1_200 // 12.0 s
        var onset = [Float](repeating: 0.02, count: totalFrames)
        var vocal = [Float](repeating: 0.03, count: totalFrames)
        var release = [Float](repeating: 0.01, count: totalFrames)
        var ph = [Float](repeating: 0.02, count: totalFrames * 8)

        // Line 0 at [1.00, 2.85], followed by a 5.2 s instrumental interlude before Line 1 at 8.10 s.
        for f in 100..<286 { vocal[f] = 0.92 }
        for of in [100, 145, 192, 238] {
            onset[of - 1] = 0.42; onset[of] = 0.86; onset[of + 1] = 0.42
        }
        // Strong explicit release peak at 2.82 s (frame 282), followed by vocal drop!
        release[281] = 0.55; release[282] = 0.88; release[283] = 0.50
        // Mark sibilant + high-front vowel at frame 100 ("xing"), fricative + back-round at 145 ("guang"),
        // plosive/affricate + open-low at 192 ("chuan"), plosive + back-round at 238 ("guo").
        for f in 100..<145 { ph[f * 8 + 2] = 0.40; ph[f * 8 + 4] = 0.55 }
        for f in 145..<192 { ph[f * 8 + 1] = 0.40; ph[f * 8 + 5] = 0.55 }
        for f in 192..<238 { ph[f * 8 + 1] = 0.45; ph[f * 8 + 5] = 0.50 }
        for f in 238..<286 { ph[f * 8 + 1] = 0.40; ph[f * 8 + 6] = 0.55 }

        for f in 810..<980 { vocal[f] = 0.90 }
        for of in [810, 860, 915] { onset[of] = 0.85 }

        let pred = NeuralLyricAlignerFrontend.TrackPredictions(
            onsetProbabilities: onset,
            vocalActivityProbabilities: vocal,
            releaseProbabilities: release,
            phonemeProbabilities: ph
        )
        let profile = NeuralLyricAlignerFrontend.makeVocalProfile(from: pred)
        let rawLines = [
            LyricLine(id: "l0", timestamp: 1.0, text: "星光穿过", isSynchronized: true, romanization: "xing guang chuan guo"),
            LyricLine(id: "l1", timestamp: 8.1, text: "夜色里", isSynchronized: true),
        ]

        let overlay = NeuralLyricAlignerFrontend.alignBufferedLines(lines: rawLines, profile: profile, predictions: pred)
        let presented = SimulatedWordLyricsPolicy.presentation(of: rawLines, enabled: true, overlay: overlay).lines

        // 1. Explicit release end timestamp ~2.84 s unlocks 4 s TTML interlude window (plain LRC without endTime needs 12 s!).
        let line0End = try #require(presented[0].endTime)
        #expect(abs(line0End - 2.84) <= 0.08, "Unexpected line0 release endTime: \(line0End)")
        let interlude = LyricPlaybackPositionPolicy.interludeWindow(afterLine: 0, in: presented)
        #expect(interlude != nil, "5.2 s gap after explicit neural release end should activate TTML-grade interlude dots")

        // 2. Romanization tokens projected 1:1 onto word-timed syllables (`x-roman` equivalent).
        let romSyls = try #require(presented[0].romanizationSyllables)
        let mainSyls = try #require(presented[0].syllables)
        #expect(romSyls.count == 4)
        #expect(romSyls.map(\.text) == ["xing ", "guang ", "chuan ", "guo"])
        #expect(romSyls.map(\.start) == mainSyls.map(\.start))
        #expect(romSyls.map(\.end) == mainSyls.map(\.end))
    }

    @Test("Speaker embeddings cluster 2-singer duets into primary/secondary and chorus overlaps into group while leaving solo tracks untouched")
    func infersDuetAndChorusVoicesWithoutFalseSplittingSoloSongs() throws {
        let totalFrames = 2_400 // 24.0 s -> 600 voice frames (40 ms)
        var onset = [Float](repeating: 0.02, count: totalFrames)
        var vocal = [Float](repeating: 0.02, count: totalFrames)
        var vf = [Float](repeating: 0, count: 600 * 18)

        let rows: [(id: String, start: TimeInterval, text: String, singer: Int, isChorus: Bool)] = [
            ("d0", 1.0, "海风吹过旧码头", 0, false),
            ("d1", 5.0, "远方灯火在闪烁", 1, false),
            ("d2", 9.0, "纸船漂向天尽头", 0, false),
            ("d3", 13.0, "月色照亮归来路", 1, false),
            ("d4", 17.5, "我们并肩迎着光", 0, true),
        ]

        for row in rows {
            let sF = Int(row.start * 100)
            for f in sF..<(sF + 240) { vocal[f] = 0.92 }
            for k in 0..<7 { onset[sF + k * 32] = 0.84 }
            let vfStart = sF / 4
            let vfEnd = (sF + 240) / 4
            for vIdx in vfStart..<vfEnd {
                if row.isChorus {
                    vf[vIdx * 18 + 0] = 0.707
                    vf[vIdx * 18 + 1] = 0.707
                    vf[vIdx * 18 + 16] = 0.88 // duetOverlap -> .group!
                } else if row.singer == 0 {
                    vf[vIdx * 18 + 0] = 0.98
                    vf[vIdx * 18 + 1] = 0.15
                } else {
                    vf[vIdx * 18 + 0] = -0.20
                    vf[vIdx * 18 + 1] = 0.98
                }
            }
        }

        let duetPred = NeuralLyricAlignerFrontend.TrackPredictions(
            onsetProbabilities: onset,
            vocalActivityProbabilities: vocal,
            voiceFeatures: vf
        )
        let profile = NeuralLyricAlignerFrontend.makeVocalProfile(from: duetPred)
        let rawLines = rows.map { LyricLine(id: $0.id, timestamp: $0.start, text: $0.text, isSynchronized: true) }
        let overlay = NeuralLyricAlignerFrontend.alignBufferedLines(lines: rawLines, profile: profile, predictions: duetPred)
        let presented = SimulatedWordLyricsPolicy.presentation(of: rawLines, enabled: true, overlay: overlay).lines

        #expect(presented.map(\.voice) == [.primary, .secondary, .primary, .secondary, .group])
        #expect(KaraokeDuetGatePolicy.hasDuetParts(presented))
        let snapshot = KaraokeLyricsSnapshot(lines: rawLines, overlay: overlay)
        #expect(snapshot.hasDuetParts)
        #expect(snapshot.windows.map(\.voice) == presented.map(\.voice))

        // 同样的两组稳定音色在独唱录音中也可能来自真假声切换。
        func aligned(_ lines: [LyricLine], artists: [String]) -> [LyricLine] {
            let song = Song(
                id: "harbor", title: "纸船", artistName: artists.first, sourceArtistNames: artists,
                albumArtistName: "群星", fileFormat: .flac, filePath: "harbor.flac", sourceID: "local"
            )
            let timing = NeuralLyricAlignerFrontend.alignBufferedLines(
                lines: lines, profile: profile, predictions: duetPred,
                infersVoices: LyricAcousticStructureInference.allowsVoiceInference(for: song)
            )
            return SimulatedWordLyricsPolicy.presentation(of: lines, enabled: true, overlay: timing).lines
        }
        let solo = aligned(rawLines, artists: ["青舟"])
        #expect(!PlayerLyricsDocument(solo).isDuet)
        #expect(solo.allSatisfy { $0.voice == .primary })
        #expect(solo.map(\.syllables) == presented.map(\.syllables))
        #expect(aligned(rawLines, artists: ["青舟", "云帆"]).map(\.voice) == presented.map(\.voice))
        #expect(aligned(rawLines, artists: []).map(\.voice) == presented.map(\.voice))

        var tagged = rawLines
        tagged[0].text = "男：" + tagged[0].text
        tagged[1].text = "女：" + tagged[1].text
        tagged[4].text = "合唱：" + tagged[4].text
        let roles = aligned(tagged, artists: ["纸船乐队"])
        #expect(roles.map(\.voice) == [.primary, .secondary, .primary, .primary, .group])
        #expect(PlayerLyricsDocument(roles).isDuet)
        var authored = rawLines
        authored[2].voice = .secondary
        authored[3].voice = .group
        #expect(aligned(authored, artists: ["纸船乐队"]).map(\.voice) == authored.map(\.voice))

        // Solo song (all lines share nearly identical singer timbre) must NOT false-split into duet!
        var soloVf = [Float](repeating: 0, count: 600 * 18)
        for vIdx in 0..<600 {
            soloVf[vIdx * 18 + 0] = 0.96
            soloVf[vIdx * 18 + 1] = 0.28
        }
        let soloPred = NeuralLyricAlignerFrontend.TrackPredictions(
            onsetProbabilities: onset,
            vocalActivityProbabilities: vocal,
            voiceFeatures: soloVf
        )
        let soloOverlay = NeuralLyricAlignerFrontend.alignBufferedLines(lines: rawLines, profile: profile, predictions: soloPred)
        let soloPresented = SimulatedWordLyricsPolicy.presentation(of: rawLines, enabled: true, overlay: soloOverlay).lines
        #expect(soloPresented.allSatisfy { $0.voice == .primary })
    }

    @Test("A solo vocal changing register within phrases keeps the preferred alignment")
    func variableTimbreDoesNotMoveUnmarkedLyricsToOppositeSides() {
        let lines = ["纸灯落进海湾", "星屑停在船边", "晨光翻过高塔", "云影敲响石阶"].enumerated().map {
            LyricLine(id: String($0.offset), timestamp: Double($0.offset) * 3, text: $0.element)
        }
        let frameCount = 1200
        let dim = LyricAcousticStructureInference.voiceFeatureDim
        var features = [Float](repeating: 0, count: frameCount / 4 * dim)
        // 两段的行均值正交，但后一段在每句内部持续变换音色。
        for frame in 0..<(frameCount / 4) {
            let base = frame * dim
            if frame < 150 {
                features[base] = 1
            } else {
                features[base + 1] = 0.75
                features[base + 2] = (frame / 5).isMultiple(of: 2) ? 0.6614 : -0.6614
            }
        }
        let predictions = NeuralLyricAlignerFrontend.TrackPredictions(
            onsetProbabilities: (0..<frameCount).map { $0.isMultiple(of: 50) ? 0.9 : 0 },
            vocalActivityProbabilities: [Float](repeating: 0.95, count: frameCount),
            voiceFeatures: features
        )
        let overlay = NeuralLyricAlignerFrontend.alignBufferedLines(
            lines: lines, profile: NeuralLyricAlignerFrontend.makeVocalProfile(from: predictions), predictions: predictions
        )
        let timed = SimulatedWordLyricsPolicy.presentation(of: lines, enabled: true, overlay: overlay)
        #expect(timed.tier == .audioDSP)
        #expect(timed.lines.map(\.timestamp) == lines.map(\.timestamp))
        #expect(!PlayerLyricsDocument(timed.lines).isDuet)
    }

    @Test("Inline trailing parenthetical backing vocal splits into timed x-bg background sub-line")
    func splitsInlineParentheticalBackingVocal() throws {
        let totalFrames = 600 // 6.0 s
        var onset = [Float](repeating: 0.02, count: totalFrames)
        var vocal = [Float](repeating: 0.02, count: totalFrames)
        var vf = [Float](repeating: 0, count: 150 * 18)

        // Main phrase [1.0, 2.5], backing vocal "(轻轻回响)" [2.6, 4.1] with high backing_vocal_prob!
        for f in 100..<415 { vocal[f] = 0.90 }
        for of in [102, 138, 175, 212, 264, 300, 336, 372] { onset[of] = 0.85 }
        for vIdx in 65..<104 {
            vf[vIdx * 18 + 0] = 1.0
            vf[vIdx * 18 + 17] = 0.86 // backing_vocal_prob
        }
        vf[55 * 18 + 17] = 0.95 // A transient without adjacent backing frames.
        vf[91 * 18 + 17] = 0.99 // The loudest note is late in the backing phrase.

        let pred = NeuralLyricAlignerFrontend.TrackPredictions(
            onsetProbabilities: onset,
            vocalActivityProbabilities: vocal,
            voiceFeatures: vf
        )
        let profile = NeuralLyricAlignerFrontend.makeVocalProfile(from: pred)
        let lines = [
            LyricLine(id: "bg0", timestamp: 1.0, text: "穿过云海 (轻轻回响)", isSynchronized: true),
            LyricLine(id: "bg1", timestamp: 4.5, text: "微风吹散晨雾", isSynchronized: true),
        ]

        let overlay = NeuralLyricAlignerFrontend.alignBufferedLines(lines: lines, profile: profile, predictions: pred)
        let presented = SimulatedWordLyricsPolicy.presentation(of: lines, enabled: true, overlay: overlay).lines

        #expect(presented[0].text == "穿过云海")
        #expect(presented[0].syllables?.map(\.text).joined() == "穿过云海")
        let bg = try #require(presented[0].background?.first)
        #expect(bg.isBackingVocal)
        #expect(bg.text == "(轻轻回响)")
        #expect(bg.syllables?.map(\.text).joined() == "(轻轻回响)")
        #expect(bg.timestamp >= 2.45 && bg.timestamp <= 2.85)
    }

    /// #617：多音字模型在别的文字上标出的和声区间不能拿来切句，也不能把区间后面的字丢掉。
    @Test("An English lead cannot be reduced to its first letter or contraction prefix")
    func englishLeadSurvivesSpuriousBackingRange() throws {
        for (text, split) in [("Yellow lanterns drift", 1), ("I’ll follow paper boats", 2)] {
            #expect(LyricAcousticStructureInference.modelBackingSplit(in: text, range: split..<text.count) == nil)
        }
        let authored = try #require(LyricAcousticStructureInference.splitTrailingParenthetical(in: "Quiet sails (echo)"))
        #expect(authored.lead == "Quiet sails")
        #expect(authored.backing == "(echo)")
    }

    @Test("Model-tagged backing span only splits Han-dominant lines and never drops trailing words")
    func modelBackingSpanIsLimitedToHanLines() throws {
        // 虚构的西班牙语歌词：切在单词中间、或者从词边界一直到句尾，都不切。
        let spanish = "Camino solo bajo la lluvia de abril"
        #expect(LyricAcousticStructureInference.modelBackingSplit(in: spanish, range: 8..<20) == nil)
        #expect(LyricAcousticStructureInference.modelBackingSplit(in: spanish, range: 12..<35) == nil)
        // 有假名的句子不切。
        #expect(LyricAcousticStructureInference.modelBackingSplit(in: "星のかけらを集めて", range: 5..<9) == nil)
        // 区间后面还有唱词：整句保留。
        #expect(LyricAcousticStructureInference.modelBackingSplit(in: "风吹过山岗再回到海边", range: 5..<7) == nil)
        // 中文为主夹着英文词，切点落在英文词中间也不切。
        #expect(LyricAcousticStructureInference.modelBackingSplit(in: "我们一起唱 hello baby", range: 9..<16) == nil)

        let han = try #require(LyricAcousticStructureInference.modelBackingSplit(in: "风吹过山岗 回到海边", range: 6..<10))
        #expect(han.lead == "风吹过山岗")
        #expect(han.backing == "(回到海边)")
    }
}
