import Foundation
import Testing
@testable import PrimuseKit

struct LyricSpeakerLabelPairingTests {
    @Test("Bilingual lines that name the same speaker pair even when the name is one character")
    func sameSingleCharacterSpeakerPairs() {
        let lyrics = """
        [00:58.00]飛鳥：行くよ、みんな！
        [00:58.00]飞鸟：走吧，大家！
        [01:04.50]焔：くっ……飛鳥！お前誰の味方だ！
        [01:04.50]焰：唔……飞鸟！你到底是站在哪一边的！
        [01:09.00]紫：わたしは……ここにいる
        [01:09.00]紫：我……就在这里
        """
        let lines = LyricsContentParser.parse(lyrics)
        #expect(lines.map(\.text) == [
            "飛鳥：行くよ、みんな！",
            "焔：くっ……飛鳥！お前誰の味方だ！",
            "紫：わたしは……ここにいる",
        ])
        #expect(lines.map { $0.manualTranslation?.text } == [
            "飞鸟：走吧，大家！",
            "焰：唔……飞鸟！你到底是站在哪一边的！",
            "紫：我……就在这里",
        ])
    }

    @Test("Different or missing speakers on the same timestamp stay separate lines")
    func differentSpeakersStaySeparate() {
        let duet = """
        [00:01.00]A：사랑해
        [00:01.00]B: I love you
        [00:05.00]男：今夜别走
        [00:05.00]女：Don't go tonight
        """
        let duetLines = LyricsContentParser.parse(duet)
        #expect(duetLines.count == 4)
        #expect(duetLines.allSatisfy { $0.manualTranslation == nil })

        let oneSided = """
        [00:01.00]焔：くっ……飛鳥！お前誰の味方だ！
        [00:01.00]唔……飞鸟！你到底是站在哪一边的！
        """
        let oneSidedLines = LyricsContentParser.parse(oneSided)
        #expect(oneSidedLines.count == 2)
        #expect(oneSidedLines.allSatisfy { $0.manualTranslation == nil })
    }

    @Test("Speaker names compare across width, case and Han variants")
    func speakerComparison() {
        #expect(LyricSpeakerLabelPolicy.allowsPairing(sourceText: "焔：くっ", companionText: "焰：唔"))
        #expect(LyricSpeakerLabelPolicy.allowsPairing(sourceText: "Ａ: hello", companionText: "a：你好"))
        #expect(LyricSpeakerLabelPolicy.allowsPairing(sourceText: "飛鳥：行くよ", companionText: "飞鸟：走吧"))
        #expect(!LyricSpeakerLabelPolicy.allowsPairing(sourceText: "男：今夜别走", companionText: "B: I have to leave"))
        #expect(!LyricSpeakerLabelPolicy.allowsPairing(sourceText: "男：今夜别走", companionText: "女：别走"))
        #expect(!LyricSpeakerLabelPolicy.allowsPairing(sourceText: "焔：くっ", companionText: "唔"))
        #expect(LyricSpeakerLabelPolicy.label(in: "飛鳥：行くよ") == nil)
        #expect(LyricSpeakerLabelPolicy.label(in: "Chorus: la la") == "chorus")
    }
}
