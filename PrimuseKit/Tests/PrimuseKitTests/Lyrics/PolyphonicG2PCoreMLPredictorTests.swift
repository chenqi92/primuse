import Foundation
import Testing
@testable import PrimuseKit

@Suite("Polyphonic G2P CoreML Predictor & Non-TTML Duet/Translation Enrichment")
struct PolyphonicG2PCoreMLPredictorTests {
    @Test("Converts tone-numbered Pinyin tags to standard Hanyu Pinyin tone marks across all vowel rules")
    func numberedPinyinToToneMarkedRules() {
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-zhang3") == "zhǎng")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-chang2") == "cháng")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-xing2") == "xíng")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-hang2") == "háng")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-yue4") == "yuè")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-le4") == "lè")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-hao3") == "hǎo")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-luo4") == "luò")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-qu3") == "qǔ")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("R-zhe5") == "zhe")
        #expect(PolyphonicG2PCoreMLPredictor.numberedPinyinToToneMarked("dei3") == "děi")
    }

    @Test("Segments PinyinWordAssembler joined tone-marked words back into per-character timed syllables")
    func joinedToneMarkedPinyinSegmentation() {
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("zhǎngdà") == ["zhǎng", "dà"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("tiān'ānmén") == ["tiān", "ān", "mén"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("lèiliú") == ["lèi", "liú"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("chéngháng") == ["chéng", "háng"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("shàonián") == ["shào", "nián"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("kānguǎn") == ["kān", "guǎn"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("dǒngde") == ["dǒng", "de"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("shuìzhe") == ["shuì", "zhe"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("péngyou") == ["péng", "you"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("xǐhuan") == ["xǐ", "huan"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("xiānyuè") == ["xiān", "yuè"])
        #expect(LyricAcousticStructureInference.splitJoinedToneMarkedPinyin("juédìng") == ["jué", "dìng"])

        let syllables = [
            LyricSyllable(text: "泪", start: 1.0, end: 1.3),
            LyricSyllable(text: "流", start: 1.3, end: 1.6),
            LyricSyllable(text: "成", start: 1.6, end: 1.9),
            LyricSyllable(text: "行", start: 1.9, end: 2.4),
        ]
        let projected = LyricAcousticStructureInference.projectRomanizationSyllables(
            romanization: "lèiliú chéngháng",
            onto: syllables
        )
        #expect(projected?.count == 4)
        #expect(projected?.map(\.text) == ["lèi ", "liú ", "chéng ", "háng"])
        #expect(projected?.last?.end == 2.4)

        // Unambiguous multi-character dictionary words stay locked while uncompounded single chars & heteronyms allow override
        #expect(!LyricAcousticStructureInference.shouldAllowContextualPinyinOverride(characterCount: 2, baseSyllables: ["kān", "guǎn"]))
        #expect(!LyricAcousticStructureInference.shouldAllowContextualPinyinOverride(characterCount: 2, baseSyllables: ["shào", "nián"]))
        #expect(LyricAcousticStructureInference.shouldAllowContextualPinyinOverride(characterCount: 2, baseSyllables: ["tóng", "háng"]))
        #expect(LyricAcousticStructureInference.shouldAllowContextualPinyinOverride(characterCount: 2, baseSyllables: ["chéng", "xíng"]))
        #expect(LyricAcousticStructureInference.shouldAllowContextualPinyinOverride(characterCount: 1, baseSyllables: ["huán"]))
    }

    @Test("Parses and strips explicit LRC duet/chorus speaker tags and splits bilingual parenthetical translations")
    func explicitVoicePrefixAndBilingualBackingSplit() {
        let mTag = LyricAcousticStructureInference.parseExplicitVoicePrefix(in: "男：远方灯火摇晃")
        #expect(mTag?.voice == .primary)
        #expect(mTag?.strippedText == "远方灯火摇晃")

        let fTag = LyricAcousticStructureInference.parseExplicitVoicePrefix(in: "(女) 海雾慢慢退场")
        #expect(fTag?.voice == .secondary)
        #expect(fTag?.strippedText == "海雾慢慢退场")

        let gTag = LyricAcousticStructureInference.parseExplicitVoicePrefix(in: "合唱：星光落在船桨")
        #expect(gTag?.voice == .group)
        #expect(gTag?.strippedText == "星光落在船桨")

        // Verify bilingual manualTranslation parenthetical split onto backingLine during enrich + applying.
        let line = LyricLine(
            id: "bilingual_bg",
            timestamp: 1.0,
            text: "Drifting home (soft echo)",
            isSynchronized: true,
            manualTranslation: LyricManualTranslation(
                text: "漂泊归途（轻声回响）",
                languageCode: "zh-Hans",
                source: .embeddedField
            )
        )
        let window = KaraokeLineWindow(lineIndex: 0, lineID: line.id, voice: .primary, start: 1.0, end: 3.6, hasExplicitEnd: true)
        let frameCount = 420
        var probs = [Float](repeating: 0, count: frameCount * 4)
        for f in 100..<350 {
            let isOnset = [104, 155, 225, 280].contains(f)
            probs[f * 4 + 0] = 0.05
            probs[f * 4 + 1] = isOnset ? 0.80 : 0.08
            probs[f * 4 + 2] = isOnset ? 0.12 : 0.82
            probs[f * 4 + 3] = f == 345 ? 0.72 : 0.03
        }
        let preds = NeuralLyricAlignerFrontend.TrackPredictions(
            frameDuration: 0.01,
            onsetProbabilities: (0..<frameCount).map { probs[$0 * 4 + 1] },
            vocalActivityProbabilities: (0..<frameCount).map { probs[$0 * 4 + 1] + probs[$0 * 4 + 2] },
            releaseProbabilities: (0..<frameCount).map { probs[$0 * 4 + 3] }
        )
        let profile = NeuralLyricAlignerFrontend.makeVocalProfile(from: preds)
        let baseOverlay = WordLyricsTimingOverlay(
            tier: .audioDSPVocal,
            lyricsFingerprint: WordLyricsTimingOverlay.fingerprint(for: [line]),
            syllablesByLineID: [:]
        )
        let enriched = LyricAcousticStructureInference.enrich(
            overlay: baseOverlay,
            lines: [line],
            windows: [window],
            profile: profile,
            predictions: preds
        )
        let applied = enriched.applying(to: line)
        #expect(applied?.text == "Drifting home")
        #expect(applied?.manualTranslation?.text == "漂泊归途")
        #expect(applied?.background?.count == 1)
        #expect(applied?.background?.first?.isBackingVocal == true)
        #expect(applied?.background?.first?.text == "(soft echo)")
        #expect(applied?.background?.first?.manualTranslation?.text == "（轻声回响）")
    }

    @Test("Compiles and executes bundled PrimusePolyphonicG2P CoreML v2 model from Primuse/Resources")
    func realExportedCoreMLPolyphonicDisambiguation() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Lyrics
            .deletingLastPathComponent() // PrimuseKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // PrimuseKit
            .deletingLastPathComponent() // repo root
        let resourcesDir = repoRoot.appendingPathComponent("Primuse/Resources", isDirectory: true)
        let modelURL = resourcesDir.appendingPathComponent("PrimusePolyphonicG2P.mlpackage")
        let vocabURL = resourcesDir.appendingPathComponent("PrimusePolyphonicG2P.vocab.json")
        #expect(FileManager.default.fileExists(atPath: modelURL.path))
        #expect(FileManager.default.fileExists(atPath: vocabURL.path))

        let predictor = try PolyphonicG2PCoreMLPredictor(
            location: .init(modelURL: modelURL, vocabularyURL: vocabURL)
        )

        // Context 1: "长大" (zhǎng) vs "漫长" (cháng)
        let growPred = try #require(predictor.predict("我们慢慢长大在海风里"))
        let longPred = try #require(predictor.predict("漫长黑夜里独自等待"))
        let growIdx = Array("我们慢慢长大在海风里").firstIndex(of: "长")!
        let longIdx = Array("漫长黑夜里独自等待").firstIndex(of: "长")!
        #expect(growPred.toneMarkedReadings[growIdx] == "zhǎng")
        #expect(longPred.toneMarkedReadings[longIdx] == "cháng")

        // Context 2: "快乐" (lè) vs "音乐" (yuè)
        let happyPred = try #require(predictor.predict("祝你今夜简单快乐"))
        let musicPred = try #require(predictor.predict("晚风吹动古老音乐"))
        let happyIdx = Array("祝你今夜简单快乐").firstIndex(of: "乐")!
        let musicIdx = Array("晚风吹动古老音乐").firstIndex(of: "乐")!
        #expect(happyPred.toneMarkedReadings[happyIdx] == "lè")
        #expect(musicPred.toneMarkedReadings[musicIdx] == "yuè")

        // Context 3: Heteronymic & single-character traps ("流成行" vs "一路同行", "睡着了")
        let rowPred = try #require(predictor.predict("擦干眼泪流成行"))
        let walkPred = try #require(predictor.predict("并肩一路同行到远方"))
        let sleepPred = try #require(predictor.predict("靠在窗边不知不觉睡着了"))
        #expect(rowPred.toneMarkedReadings[Array("擦干眼泪流成行").firstIndex(of: "行")!] == "háng")
        #expect(walkPred.toneMarkedReadings[Array("并肩一路同行到远方").firstIndex(of: "行")!] == "xíng")
        #expect(sleepPred.toneMarkedReadings[Array("靠在窗边不知不觉睡着了").firstIndex(of: "着")!] == "zháo")

        // Context 3: Trailing parenthetical backing vocal span ("B-BG" / "I-BG")
        let bgPred = try #require(predictor.predict("灯塔照亮归航 (轻声呼唤)"))
        if let bgRange = bgPred.backingCharacterRange {
            let chars = Array("灯塔照亮归航 (轻声呼唤)")
            let extracted = String(chars[bgRange])
            #expect(extracted.contains("轻声呼唤"))
        }
    }
}
