import Foundation
import Testing
@testable import PrimuseKit

/// 整库遍历里每首歌都要问的两个判断先走逐字预筛，预筛之后的答案必须与原来的写法一字不差。
@Suite("Album title marker prefilter")
struct AlbumTitleMarkerPrefilterTests {
    /// 加预筛之前的写法。
    private static func referenceCompilation(title: String?, releaseType: String?) -> Bool {
        let marker = #/(?i)\b(?:compilation|soundtrack|original score|ost)\b|合[辑輯]|原[声聲]|配[乐樂]/#
        return releaseType?.contains(marker) == true || title?.contains(marker) == true
    }

    private static func referenceSingle(_ trackTitle: String?, albumTitle: String?) -> Bool {
        func trimmed(_ value: String?) -> String? {
            let result = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return result?.isEmpty == false ? result : nil
        }
        guard let title = trimmed(trackTitle), let album = trimmed(albumTitle) else { return false }
        if title == album { return true }
        guard let prefix = album.range(of: title, options: [.anchored, .caseInsensitive, .widthInsensitive]) else {
            return false
        }
        if prefix.upperBound == album.endIndex { return true }
        return album[prefix.upperBound...]
            .wholeMatch(of: #/(?i)\h*(?:[-–—]\h*single|[(（](?:single|单曲|單曲)[)）])/#) != nil
    }

    private static let titles: [String?] = [
        nil, "", " ", "Paper Lantern", "paper lantern", "PAPER LANTERN - Single", "Paper Lantern (Single)", "Paper Lantern（单曲）",
        "Paper Lantern(單曲)", "Paper Lantern – single", "Paper Lantern Songs", "Paper Lantern (Live)", "Paper", "Paper Lantern e",
        "Harbor OST", "Harbor Ost.", "OST", "ost", "Ghost Harbor", "The Lost Harbor", "Post_ost", "ost_2", "ost2", "2ost", "x-ost-y",
        "Harbor.ost", "Harbor'ost", "Soundtrack", "The Soundtracks", "Motion Picture Soundtrack", "soundtrac\u{212A}", "SOUNDTRACK!",
        "Original Score", "original  score", "Original\u{A0}Score", "Original Scores", "Compilation", "comp\u{131}lation",
        "comp\u{130}lation", "Compilations", "co\u{17F}t", "o\u{17F}t", "ost\u{301}", "os\u{301}t", "\u{E9}ost", "ost\u{E9}", "雾港ost",
        "ost雾港", "雾港 OST 2", "雾港原声带", "霧港原聲帶", "原 声", "原\u{FE00}声", "雾港配乐", "霧港配樂", "霧港配\u{F914}", "霧港配\u{F95C}",
        "霧港配\u{F9BF}", "雾港合辑", "霧港合輯", "合集", "原声", "声原", "配", "乐", "雾港", "雾港（单曲）", "雾港单曲", "雾港 - Single",
        "Ｐａｐｅｒ Ｌａｎｔｅｒｎ", "ﾀﾞｲﾔ", "ダイヤ", "Stra\u{DF}e", "STRASSE", "strasse", "caf\u{E9}", "cafe\u{301}", "cafe", "CAFE\u{301} - single",
        "\u{212A}ite", "kite", "Kite - Single", "ﬁne", "fine", "a\u{301}b", "a", "ab", "100", "100%", "100% (Single)", "1\u{20E3}",
        "Emoji \u{1F3B5}", "Emoji", "\u{200B}zero", "zero", "コンピレーション Compilation", "one\r\ntwo ost", "\u{3000}ost\u{3000}",
    ]

    @Test func compilationMarkerAnswersAreUnchanged() {
        for title in Self.titles {
            #expect(
                AlbumReleaseClassification.indicatesCompilation(title: title, releaseType: nil)
                    == Self.referenceCompilation(title: title, releaseType: nil), "title \(title ?? "nil")"
            )
            #expect(
                AlbumReleaseClassification.indicatesCompilation(title: nil, releaseType: title)
                    == Self.referenceCompilation(title: nil, releaseType: title), "type \(title ?? "nil")"
            )
        }
    }

    @Test func singleTitleAnswersAreUnchanged() {
        for title in Self.titles {
            for album in Self.titles {
                #expect(
                    AlbumArtistInferencePolicy.matchesSingleTitle(title, albumTitle: album)
                        == Self.referenceSingle(title, albumTitle: album), "\(title ?? "nil") / \(album ?? "nil")"
                )
            }
        }
    }

    @Test func randomTitlesKeepTheirAnswers() {
        var random = SplitMix64(seed: 20_261_223)
        let pieces = ["ost", "OST", "Sound", "track", "soundtrack", "original", " ", "score", "compil", "ation", "single", "-", "–", "(", ")",
                      "（", "）", "合", "辑", "輯", "原", "声", "聲", "配", "乐", "樂", "单曲", "a", "e", "1", "_", ".", "'", "\u{301}", "\u{17F}",
                      "\u{212A}", "Ａ", "雾"]
        for _ in 0..<4_000 {
            let title = (0..<Int.random(in: 0...5, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            let album = Bool.random(using: &random)
                ? title + (0..<Int.random(in: 0...4, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
                : (0..<Int.random(in: 0...5, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            #expect(
                AlbumReleaseClassification.indicatesCompilation(title: album, releaseType: title)
                    == Self.referenceCompilation(title: album, releaseType: title), "\(title) / \(album)"
            )
            #expect(
                AlbumArtistInferencePolicy.matchesSingleTitle(title, albumTitle: album)
                    == Self.referenceSingle(title, albumTitle: album), "\(title) / \(album)"
            )
        }
    }

    /// 没有预筛时下面这些歌名每问一次就编译一次正则；预筛要把它们全部挡在正则之前。
    @Test func ordinaryTitlesNeverReachTheRegularExpression() {
        for title in ["Paper Lantern", "Ghost Harbor", "The Lost Harbor", "Post", "Cosmos", "Sounds", "Origin", "Company", "雾港", "合集", "原野", "配角",
                      "声", "Cöl", "Öst", "São", "ダイヤ", "Stra\u{DF}e"] {
            #expect(!AlbumReleaseClassification.mayHaveCompilationMarker(title), "\(title)")
        }
        for (title, album) in [("Paper Lantern", "Ghost Harbor"), ("Lantern", "Lamp"), ("雾港", "雾岛"), ("Paper Lantern", "Paper"), ("1", "a")] {
            #expect(AlbumArtistInferencePolicy.isCertainlyNotPrefix(title, of: album), "\(title) / \(album)")
        }
    }

    private struct SplitMix64: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }
}
