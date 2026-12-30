import Foundation
import Testing
@testable import PrimuseKit

struct SynchronizedTextExportTests {
    private func cue(_ time: Double, _ text: String, end: Double? = nil) -> LyricLine {
        LyricLine(timestamp: time, text: text, isSynchronized: true, endTimestamp: end)
    }

    @Test func simultaneousRowsStopAtFirstLaterBlankUnlessAnEndIsSupplied() throws {
        let rows = [cue(3, "桨声落在雾里"), cue(3, "海风轻轻翻页", end: 5.5), cue(3.75, "  "), cue(8, "小岛亮灯")]
        let text = try #require(LyricsExportPolicy.subRip(rows))
        #expect(text.hasPrefix("1\n00:00:03,000 --> 00:00:03,750\n桨声落在雾里\n\n2\n00:00:03,000 --> 00:00:05,500\n海风轻轻翻页"))
        #expect(text.contains("\n\n3\n00:00:08,000 -->"))
    }

    @Test func millisecondRoundingAndHugeTimestampsKeepValidLinesNumbered() throws {
        let rows = [cue(59.9996, "纸船回港", end: 60.0001), cue(Double.greatestFiniteMagnitude, "遥远的灯")]
        let text = try #require(LyricsExportPolicy.subRip(rows))
        #expect(text == "1\n00:01:00,000 --> 00:01:00,001\n纸船回港\n")
        #expect(LyricsExportPolicy.timecode(.infinity) == "00:00:00,000")
    }

    @Test func longUnisonPassageKeepsInputOrder() throws {
        var rows = (0..<1_200).map { cue(4, "小岛灯火 \($0)") }
        rows.append(cue(5, ""))
        let text = try #require(LyricsExportPolicy.subRip(rows))
        #expect(text.components(separatedBy: " --> 00:00:05,000").count == 1_201)
        #expect(text.hasSuffix("1200\n00:00:04,000 --> 00:00:05,000\n小岛灯火 1199\n"))
    }
}
