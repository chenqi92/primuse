import Foundation
import Testing
@testable import PrimuseKit

/// 逐字原文下面跟一行同样逐字的读音（粤拼、罗马字）时，两行并成一句、一起逐字高亮；
/// 工具留的空位（只有逐字标记的行、`//`）不当歌词显示。歌词都是自编的。
struct LyricWordTimedReadingPolicyTests {
    /// 粤语歌：原文一行、读音一行，逐字起点相同；第一句是没有读音的署名，读音位置只留了标记。
    private let cantoneseLike = """
    [00:00.00]<00:00.00>晚<00:01.00>风<00:02.00>
    [00:00.00]<00:01.00> <00:02.00>
    [00:05.00]<00:05.00>月<00:05.40>光<00:05.80>照<00:06.20>海<00:06.60>
    [00:05.00]<00:05.00>jyut <00:05.40>gwong <00:05.80>ziu <00:06.20>hoi <00:06.60>
    [00:08.00]<00:08.00>海<00:08.30>风<00:08.60>吹<00:09.00>过 <00:09.40>山<00:09.80>
    [00:08.00]<00:08.00>hoi <00:08.30>fung <00:08.60>ceoi <00:09.00>gwo  <00:09.40>saan <00:09.80>
    [00:11.00]<00:11.00>星<00:11.50>星<00:12.00>点<00:12.40>灯<00:12.90>
    [00:11.00]<00:11.00>sing <00:11.50>sing <00:12.00>dim <00:12.40>dang <00:12.90>
    """

    /// 日文歌：原文、整行译文、罗马字三行；一个字读两个音节时原文的起点仍落在读音的音节上。
    /// 署名行的译文写成 `//`、读音写成只有标记的空位。
    private let japaneseLike = """
    [00:00.00]<00:00.00>作<00:01.00>词<00:02.00>：<00:03.00>某<00:04.00>人<00:05.00>
    [00:00.00]//
    [00:00.00]<00:04.00><00:05.00>
    [00:10.00]<00:10.00>空<00:10.60>に<00:11.00>歌<00:11.80>う<00:12.20>
    [00:10.00]向着天空歌唱
    [00:10.00]<00:10.00>so <00:10.30>ra <00:10.60>ni <00:11.00>u <00:11.40>ta <00:11.80>u <00:12.20>
    [00:13.00]<00:13.00>風<00:13.60>が<00:14.00>吹<00:14.40>く<00:14.90>
    [00:13.00]风在吹
    [00:13.00]<00:13.00>ka <00:13.30>ze <00:13.60>ga <00:14.00>fu <00:14.40>ku <00:14.90>
    [00:16.00]<00:16.00>夜<00:16.50>が<00:16.90>来<00:17.30>る<00:17.80>
    [00:16.00]夜晚来临
    [00:16.00]<00:16.00>yo <00:16.25>ru <00:16.50>ga <00:16.90>ku <00:17.30>ru <00:17.80>
    """

    private func trimmed(_ text: String?) -> String? {
        text?.trimmingCharacters(in: .whitespaces)
    }

    @Test("只有逐字标记的行不当歌词")
    func markerOnlyRowsAreNotLyrics() {
        for options in [LyricsParsingOptions.automatic, .literal] {
            let lines = LyricsContentParser.parse(cantoneseLike, options: options)
            #expect(!lines.contains { $0.text.contains("<") })
        }
        #expect(LyricsContentParser.carriesOnlyWordMarkers("<00:15.70> <00:17.45>"))
        #expect(LyricsContentParser.carriesOnlyWordMarkers("<00:10.78><00:12.93>"))
        #expect(!LyricsContentParser.carriesOnlyWordMarkers("<3 you"))
        #expect(!LyricsContentParser.carriesOnlyWordMarkers("<00:01.00>la"))
    }

    @Test("只有逐字标记的空位行在编辑校验里不算写错")
    func markerOnlyRowsPassValidation() {
        #expect(LyricsContentParser.validateEditableText(cantoneseLike).isValid)
        #expect(LyricsContentParser.validateEditableText(japaneseLike).isValid)
    }

    @Test("逐字读音并进原文并保留逐字时间")
    func wordTimedReadingJoinsItsSource() {
        let lines = LyricsContentParser.parse(cantoneseLike)

        #expect(lines.map(\.text) == ["晚风", "月光照海", "海风吹过 山", "星星点灯"])
        #expect(lines[0].manualTranslation == nil)
        let reading = lines[1].manualTranslation
        #expect(trimmed(reading?.text) == "jyut gwong ziu hoi")
        let starts = reading?.syllables?.map(\.start) ?? []
        #expect(starts.count == 4)
        #expect(zip(starts, [5.0, 5.4, 5.8, 6.2]).allSatisfy { abs($0 - $1) < 0.001 })
        #expect(lines[1].syllables?.count == 4)

        let items = LyricCompanionTextPolicy.items(for: lines[2], translatedText: nil)
        #expect(items.count == 1)
        #expect(items.first?.isWordLevel == true)
    }

    @Test("三行一组时读音提到译文前面，`//` 占位不显示")
    func readingComesFirstAndSlashPlaceholderIsDropped() {
        let lines = LyricsContentParser.parse(japaneseLike)

        #expect(lines.count == 4)
        #expect(!lines.contains { $0.text == "//" || $0.text.contains("<") })
        #expect(lines[0].manualTranslation == nil)
        for line in lines.dropFirst() {
            #expect(line.manualTranslation?.syllables?.isEmpty == false)
            #expect(line.alternateManualTranslations.count == 1)
            #expect(line.alternateManualTranslations.first?.syllables == nil)
        }
        #expect(trimmed(lines[1].manualTranslation?.text) == "so ra ni u ta u")
        #expect(lines[1].alternateManualTranslations.first?.text == "向着天空歌唱")

        let kinds = LyricCompanionTextPolicy.items(for: lines[1], translatedText: nil).map(\.isWordLevel)
        #expect(kinds == [true, false])
    }

    @Test("读音照逐字时间认出来，拼写正则认不全也算")
    func timedReadingsAreReadings() {
        let lines = LyricsContentParser.parse(cantoneseLike)
        let ids = Set(lines.compactMap { $0.manualTranslation?.id })

        #expect(ids.count == 3)
        #expect(LyricRomanizedReadingPolicy.readingIDs(in: lines) == ids)
    }

    @Test("起点对不上的两行逐字不配对")
    func misalignedWordTimedRowsStaySeparate() {
        let lines = LyricsContentParser.parse("""
        [00:05.00]<00:05.00>月<00:05.40>光<00:05.80>照<00:06.20>海<00:06.60>
        [00:05.00]<00:05.10>moon <00:05.70>light <00:06.30>on <00:06.90>sea <00:07.40>
        [00:08.00]<00:08.00>海<00:08.30>风<00:08.60>吹<00:09.00>过<00:09.40>
        [00:08.00]<00:08.20>sea <00:08.90>wind <00:09.50>blows <00:10.10>by <00:10.60>
        [00:11.00]<00:11.00>星<00:11.50>星<00:12.00>点<00:12.40>灯<00:12.90>
        [00:11.00]<00:11.20>stars <00:11.80>light <00:12.30>the <00:12.70>lamps <00:13.20>
        """)

        #expect(lines.count == 6)
        #expect(lines.allSatisfy { $0.manualTranslation == nil })
    }

    @Test("同种文字的两行逐字即使起点对得上也不配对")
    func alignedSameScriptRowsStaySeparate() {
        let lines = LyricsContentParser.parse("""
        [00:05.00]<00:05.00>月<00:05.40>光<00:05.80>照<00:06.20>海<00:06.60>
        [00:05.00]<00:05.00>风<00:05.40>声<00:05.80>入<00:06.20>梦<00:06.60>
        [00:08.00]<00:08.00>海<00:08.30>风<00:08.60>吹<00:09.00>过<00:09.40>
        [00:08.00]<00:08.00>山<00:08.30>雨<00:08.60>欲<00:09.00>来<00:09.40>
        """)

        #expect(lines.count == 4)
        #expect(lines.allSatisfy { $0.manualTranslation == nil })
    }

    @Test("写回时读音行保留逐字时间，读回来还是一句")
    func serializedReadingKeepsWordTiming() {
        let lines = LyricsContentParser.parse(cantoneseLike)
        let text = LyricsContentParser.serialize(lines)

        #expect(text.contains("[00:05.000]<00:05.000>jyut <00:05.400>gwong "))
        let reparsed = LyricsContentParser.parse(text)
        #expect(reparsed.map(\.text) == lines.map(\.text))
        #expect(reparsed.map { $0.manualTranslation?.syllables?.count } == lines.map {
            $0.manualTranslation?.syllables?.count
        })
    }

    @Test("转成 LRC 时读音行的逐字时间留得下，不提示丢失")
    func lrcConversionKeepsReadingTiming() throws {
        let converted = try LyricsFileConverter.convert(cantoneseLike, to: .lrc)

        #expect(!converted.dropsCompanionWordTiming)
        #expect(converted.output.contains("<00:05.000>jyut <00:05.400>gwong "))
        #expect(try LyricsFileConverter.convert(cantoneseLike, to: .srt).dropsCompanionWordTiming)
    }

    @Test("音节比原文少、或缺了原文里英文词的逐字行不算读音")
    func sparseOrDifferentLatinRowsAreNotReadings() {
        let source = LyricsContentParser.parse("[00:01.00]<00:01.00>星<00:01.50>空 <00:02.00>galaxy<00:03.00>")[0]
        let sparse = LyricsContentParser.parse("[00:01.00]<00:01.00>sing <00:02.00>galaxy<00:03.00>")[0]
        let otherWords = LyricsContentParser.parse("[00:01.00]<00:01.00>sing <00:01.50>hung <00:02.00>star<00:03.00>")[0]
        let reading = LyricsContentParser.parse("[00:01.00]<00:01.00>sing <00:01.50>hung <00:02.00>galaxy<00:03.00>")[0]

        #expect(!LyricWordTimedReadingPolicy.isReading(sparse, of: source))
        #expect(!LyricWordTimedReadingPolicy.isReading(otherWords, of: source))
        #expect(LyricWordTimedReadingPolicy.isReading(reading, of: source))
    }

    @Test("旧缓存里的空位行去掉、读音重新并进原文，文档信息留在新的第一行")
    func cachedDocumentIsNormalized() {
        var cached = LyricsContentParser.parse(cantoneseLike, options: .literal)
        var marker = LyricLine(timestamp: 0, text: "<00:01.00> <00:02.00>", isSynchronized: true)
        marker.metadataLines = ["[ti:test]"]
        cached.insert(marker, at: 0)

        let normalized = LyricBilingualPairingPolicy.normalizingCachedLines(cached)

        #expect(normalized.map(\.text) == ["晚风", "月光照海", "海风吹过 山", "星星点灯"])
        #expect(normalized.first?.metadataLines == ["[ti:test]"])
        #expect(normalized.dropFirst().allSatisfy { $0.manualTranslation?.syllables?.isEmpty == false })
    }

    @Test("单独的译文里写 `//` 的行不当译文")
    func slashRowsInTranslationTrackAreEmpty() {
        let primary = LyricsContentParser.parse("""
        [00:00.00]作词：某人
        [00:05.00]月光照海
        [00:08.00]海风吹过山
        [00:11.00]星星点灯
        """)
        let translation = LyricsContentParser.parse("""
        [00:00.00]//
        [00:05.00]Moonlight on the sea
        [00:08.00]Sea wind over the hill
        [00:11.00]Stars light the lamps
        """)

        let merged = LyricsTranslationTrackPolicy.merging(
            primary: primary, translation: translation, languageCode: "en"
        )

        #expect(merged?.first?.manualTranslation == nil)
        #expect(merged?.dropFirst().allSatisfy { $0.manualTranslation != nil } == true)
    }

    @Test("旧缓存里并进来的 `//` 译文去掉")
    func cachedSlashTranslationIsDropped() {
        var credit = LyricLine(timestamp: 0, text: "作词：某人", isSynchronized: true)
        credit.manualTranslation = LyricManualTranslation(text: "//", source: .embeddedField)
        var body = LyricLine(timestamp: 5, text: "月光照海", isSynchronized: true)
        body.manualTranslation = LyricManualTranslation(text: "Moonlight on the sea", source: .embeddedField)

        let normalized = LyricBilingualPairingPolicy.normalizingCachedLines([credit, body])

        #expect(normalized.count == 2)
        #expect(normalized[0].manualTranslation == nil)
        #expect(normalized[1].manualTranslation?.text == "Moonlight on the sea")
    }
}
