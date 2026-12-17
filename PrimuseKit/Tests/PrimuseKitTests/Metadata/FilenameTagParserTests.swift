import Foundation
import Testing
@testable import PrimuseKit

@Suite("Filename tag parser")
struct FilenameTagParserTests {

    // MARK: - 规则

    @Test("Artist first splits on the first separator")
    func artistFirst() {
        let tags = FilenameTagParser.parse("孙样露 _ 纸船要回来 _ 2.mp3", pattern: .artistFirst)
        #expect(tags.artist == "孙样露")
        #expect(tags.title == "纸船要回来")
    }

    @Test("Title first uses the tail as artist")
    func titleFirst() {
        let tags = FilenameTagParser.parse("纸船要回来 - 孙样露.mp3", pattern: .titleFirst)
        #expect(tags.artist == "孙样露")
        #expect(tags.title == "纸船要回来")
    }

    @Test("Leading track number is stripped and returned")
    func trackAndTitle() {
        let tags = FilenameTagParser.parse("01. 纸船要回来.mp3", pattern: .trackAndTitle)
        #expect(tags.trackNumber == 1)
        #expect(tags.title == "纸船要回来")
    }

    @Test("Whole-name fallback keeps the stem")
    func titleOnly() {
        let tags = FilenameTagParser.parse("没有歌手只当歌名.mp3", pattern: .titleOnly)
        #expect(tags.title == "没有歌手只当歌名")
    }

    @Test("A separator at the very end does not produce an empty field")
    func danglingSeparatorFallsBack() {
        let tags = FilenameTagParser.parse("歌名 -", pattern: .artistFirst)
        #expect(tags.artist == nil)
        #expect(tags.title == "歌名")
    }

    // MARK: - 清理

    @Test("Parenthesised duplicate counters are dropped from the title")
    func stripsParenthesisedCounter() {
        let tags = FilenameTagParser.parse("纸船要回来 (2).mp3", pattern: .titleOnly)
        #expect(tags.title == "纸船要回来")
    }

    @Test("A bare `_ 2` suffix is dropped only when separated")
    func stripsSeparatedCounter() {
        let tags = FilenameTagParser.parse("孙样露 _ 纸船要回来 _ 2.mp3", pattern: .artistFirst)
        #expect(tags.title == "纸船要回来")
    }

    @Test("Numeric titles like 1994 survive untouched")
    func keepsPureNumericTitles() {
        let tags = FilenameTagParser.parse("1994.mp3", pattern: .titleOnly)
        #expect(tags.title == "1994")
    }

    @Test("Path components and extensions are stripped")
    func normalizesStem() {
        let tags = FilenameTagParser.parse("/music/孙样露/灯下等船来.mp3", pattern: .titleOnly)
        #expect(tags.title == "灯下等船来")
    }

    // MARK: - 批量

    @Test("Suggests artistFirst when the head column is stable across files")
    func suggestsArtistFirst() {
        let pattern = FilenameTagParser.suggestedPattern(for: [
            "孙样露 _ 纸船要回来.mp3",
            "孙样露 _ 月照纸船.mp3",
            "孙样露 _ 千灯渡.mp3",
        ])
        #expect(pattern == .artistFirst)
    }

    @Test("Suggests titleFirst when the tail column is the stable one")
    func suggestsTitleFirst() {
        let pattern = FilenameTagParser.suggestedPattern(for: [
            "A1 - 孙样露.mp3",
            "A2 - 孙样露.mp3",
            "A3 - 孙样露.mp3",
        ])
        #expect(pattern == .titleFirst)
    }

    @Test("Suggests titleOnly for a folder with no separators")
    func suggestsTitleOnly() {
        let pattern = FilenameTagParser.suggestedPattern(for: [
            "无分隔文件名一.mp3",
            "无分隔文件名二.mp3",
        ])
        #expect(pattern == .titleOnly)
    }

    @Test("Neighbouring artists are ranked by frequency")
    func neighbouringArtistsRanking() {
        let artists = FilenameTagParser.neighbouringArtists(from: [
            "孙样露 _ 纸船要回来.mp3",
            "雷测 _ 白纸鸢.mp3",
            "孙样露 _ 月照纸船.mp3",
            "孙样露 _ 千灯渡.mp3",
        ])
        #expect(artists.first == "孙样露")
        #expect(artists.contains("雷测"))
    }

    // MARK: - 候选

    @Test("Candidates deduplicate across rules")
    func candidatesDeduplicate() {
        let candidates = FilenameTagParser.candidates(for: "孙样露 _ 纸船要回来 _ 2.mp3")
        let keys = Set(candidates.map { "\($0.tags.artist ?? "")·\($0.tags.title)" })
        #expect(keys.count == candidates.count)
    }
}
