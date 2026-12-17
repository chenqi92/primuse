import Foundation
import Testing
@testable import PrimuseKit

struct LyricTranslationContentPolicyTests {
    private func line(_ id: String, _ text: String, at time: Double = 0) -> LyricLine {
        LyricLine(id: id, timestamp: time, text: text)
    }

    @Test(arguments: [
        "作词：A-TES", "作詞 / 作曲：A-TES", "词曲：Someone", "编曲 Someone", "編曲：Someone",
        "Lyrics by: Someone", "Lyrics by Someone", "Music and lyrics: Someone", "Written by Someone",
        "Executive producer: Someone", "Produced by Someone", "Mixed by: Someone", "Mastered by Someone",
        "Guitar solo: Someone", "Backing vocals: Someone", "录音师：Someone", "制作统筹：Someone",
        "Title: English Title", "Artist：English Name", "Album: English Album", "[by:Uploader]",
        "[ti:English Title]", "[ar:English Name]", "[al:English Album]", "[offset:100]",
        "作詞：Someone", "作曲 Someone", "작사: Someone", "편곡 Someone", "Paroles: Someone",
        "© 2026 Some Records", "℗ 2026 Some Records",
        "作词 (Lyrics by): Someone", "作曲 Composer：Someone", "音乐总监：Someone", "人声录音：Someone",
        "配唱制作人：Someone", "配唱製作人：Someone", "混音室：Hot Music Studio", "混音工作室：Someone",
        "制作团队：KingStar音乐社团", "製作團隊：Someone", "企划营销：Someone", "企劃營銷：Someone",
        "人声编辑：Someone", "母带工程师：Someone", "母帶工程師：Someone", "联合制作人：Someone",
        "执行制作人：Someone", "執行製作人：Someone", "弦乐录音师：Someone", "音频混音工程师：Someone",
        "配唱制作人 Someone", "混音室 Someone", "制作团队 (Production team)：Someone",
        "Vocal producer: Someone", "Vocal production: Someone", "Mixing studio: Someone",
        "Recording engineer: Someone", "Mastering engineer: Someone", "Production team: Someone",
    ])
    func explicitMetadataNeverBecomesATranslationCandidate(_ credit: String) {
        let lines = [line("before", "第一句歌词", at: 10), line("credit", credit, at: 20), line("after", "第二句歌词", at: 30)]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines).map(\.id) == ["before", "after"])
        #expect(lines[1].text == credit)
    }

    @Test func extendedProductionCreditsAreExcludedThroughoutTheIntro() {
        let credits = [
            "蒋试驹 (驹驹) - 纸船悲歌", "作词：蒋试驹", "作曲：蒋试驹", "编曲：邱试阳",
            "录音：测测、kent王样", "混音：殇小测", "吉他：邱试阳", "和声：kent王样、示月",
            "和声编写：kent王样、示月", "制作人：kent王样", "配唱制作人：kent王样",
            "录音室：1803 Studio", "混音室：Hot Music Studio", "制作团队：KingStar音乐社团",
            "企划营销：梦童娱乐", "监制：三测", "OP：千和世纪",
        ]
        let intro = credits.enumerated().map { line("credit\($0.offset)", $0.element, at: Double($0.offset)) }
        let body = [line("zh", "我们一起走在回家的路上", at: 19), line("en", "Small boats cross blue bays", at: 25)]
        let song = LyricTranslationSongContext(title: "纸船悲歌", artist: "蒋试驹[驹驹]")
        #expect(LyricTranslationContentPolicy.contentLines(in: intro + body, song: song) == body)
    }

    @Test(arguments: [
        "谁在试听这首歌(Live)-林样嘉(Tess Lin)",
        "林样嘉（Tess Lin） — 谁在试听这首歌（Live）",
    ])
    func matchesSongIdentityInsteadOfGuessingHeaderLanguage(_ title: String) {
        let lines = [line("title", title), line("lyric", "小纸船停在蓝色的岸边", at: 30)]
        let song = LyricTranslationSongContext(title: "谁在试听这首歌", artist: "林样嘉")
        #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song).map(\.id) == ["lyric"])
    }

    @Test func lrcMetadataAlsoSuppliesSongIdentity() {
        var header = line("title", "Some Song (Live) - Some Singer")
        header.metadataLines = ["[ti:Some Song]", "[ar:Some Singer]"]
        #expect(LyricTranslationContentPolicy.contentLines(in: [header, line("lyric", "中文歌词", at: 10)]).map(\.id) == ["lyric"])
    }

    @Test func labelledHeaderSuppliesIdentityForUnlabelledRows() {
        let lines = [line("title", "Title: Some Song"), line("artist", "Artist: Some Singer"),
                     line("pair", "Some Singer - Some Song"), line("lyric", "中文歌词", at: 10)]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines).map(\.id) == ["lyric"])
    }

    @Test func separateHeaderFieldsRequireCorroborationAndKeepLaterChoruses() {
        let song = LyricTranslationSongContext(title: "Hello", artist: "Testora")
        let lines = [line("title", "Hello"), line("artist", "Testora", at: 1), line("credit", "Lyrics by: Testora", at: 2),
                     line("chorus", "Hello", at: 10), line("verse", "I drew a paper boat beside the bridge", at: 15)]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song).map(\.id) == ["chorus", "verse"])
        let bareChorus = [line("chorus", "Hello"), line("verse", "I drew a paper boat beside the bridge", at: 15)]
        #expect(LyricTranslationContentPolicy.contentLines(in: bareChorus, song: song) == bareChorus)
    }

    @Test func repeatedTitleAtStartIsNotRemovedWithHeader() {
        let song = LyricTranslationSongContext(title: "Hello", artist: "Testora")
        let lines = [line("title", "Hello"), line("artist", "Testora"), line("chorus", "Hello"), line("verse", "How are you?", at: 10)]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song).map(\.id) == ["chorus", "verse"])
    }

    @Test func shortDocumentDoesNotTreatItsOnlyChorusAsAFooter() {
        let song = LyricTranslationSongContext(title: "Hello", artist: "Testora")
        for header in [[line("title", "Hello"), line("artist", "Testora")], [line("pair", "Testora - Hello")]] {
            let lines = header + [line("chorus", "Hello")]
            #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song).map(\.id) == ["chorus"])
        }
    }

    @Test func punctuationAndHyphensInsideNamesRemainMatchable() {
        let song = LyricTranslationSongContext(title: "Re-entry", artist: "Tes-T")
        let lines = [line("title", "Re-entry - Tes-T"), line("verse", "你好世界", at: 10)]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song).map(\.id) == ["verse"])
    }

    @Test func keepsRealMixedLanguageLyricsAndOrdinaryColons() {
        let lines = [line("title", "Song - Singer"), line("credit", "作词：Singer", at: 2),
                     line("en", "Small boats cross blue bays", at: 10), line("zh", "我说：我爱你", at: 15),
                     line("jp", "君に会いたい", at: 20), line("fr", "Je voudrais te revoir", at: 25),
                     line("prefix", "曲终人散：我还在原地", at: 30), line("noun", "Music is all I need", at: 35),
                     line("vocals", "Vocals fade: we keep dancing", at: 40),
                     line("production", "制作梦想：Together we can fly", at: 45),
                     line("studio", "走出录音室：I miss you", at: 50),
                     line("unknown", "她说：I love you", at: 55)]
        let song = LyricTranslationSongContext(title: "Song", artist: "Singer")
        #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song) == Array(lines.dropFirst(2)))
    }

    @Test func wordTimingAndSecondaryVoicesProtectUnlabelledSungText() {
        let song = LyricTranslationSongContext(title: "Hello", artist: "Testora")
        var timed = line("timed", "Hello")
        timed.syllables = [.init(text: "Hello", start: 0, end: 1)]
        var background = line("background", "Testora")
        background.voice = .secondary
        let lines = [line("credit", "Lyrics by: Testora"), timed, background]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song).map(\.id) == ["timed", "background"])
    }

    @Test func trailingCreditsAreExcludedWithoutDroppingLastSungTitle() {
        let song = LyricTranslationSongContext(title: "Hello", artist: "Testora")
        let lines = [line("verse", "How are you?", at: 10), line("chorus", "Hello", at: 20),
                     line("pair", "Testora - Hello", at: 25), line("credit", "Produced by: Someone", at: 30)]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines, song: song).map(\.id) == ["verse", "chorus"])
    }

    @Test func doesNotInventIdentityForUnknownHyphenatedLines() {
        let lines = [line("unknown", "Stay - come back to me"), line("lyric", "再见", at: 10)]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines) == lines)
    }

    @Test func creditsOnlyAndPunctuationDoNotNeedTranslation() {
        let lines = [line("credit", "Composer: Someone"), line("dots", "♪ … ♪"), line("blank", "")]
        #expect(LyricTranslationContentPolicy.contentLines(in: lines).isEmpty)
    }
}

struct SpokenWordTranslationRequestPolicyTests {
    @Test func onlySpokenWordUnderOnRequestWaitsForTheListener() {
        #expect(SpokenWordTranslationRequestPolicy.awaitsRequest(
            timing: .onRequest, isSpokenWord: true, itemID: "ep", approvedItemIDs: []))
        #expect(!SpokenWordTranslationRequestPolicy.awaitsRequest(
            timing: .automatic, isSpokenWord: true, itemID: "ep", approvedItemIDs: []))
        #expect(!SpokenWordTranslationRequestPolicy.awaitsRequest(
            timing: .onRequest, isSpokenWord: false, itemID: "song", approvedItemIDs: []))
        #expect(!SpokenWordTranslationRequestPolicy.awaitsRequest(
            timing: .onRequest, isSpokenWord: true, itemID: nil, approvedItemIDs: []))
        #expect(!SpokenWordTranslationRequestPolicy.awaitsRequest(
            timing: .onRequest, isSpokenWord: true, itemID: "", approvedItemIDs: []))
    }

    @Test func anApprovedItemTranslatesAutomaticallyAfterwards() {
        let approved = SpokenWordTranslationRequestPolicy.approving("ep", in: [])
        #expect(!SpokenWordTranslationRequestPolicy.awaitsRequest(
            timing: .onRequest, isSpokenWord: true, itemID: "ep", approvedItemIDs: approved))
        #expect(SpokenWordTranslationRequestPolicy.awaitsRequest(
            timing: .onRequest, isSpokenWord: true, itemID: "other", approvedItemIDs: approved))
    }

    @Test func approvingMovesTheItemLastAndForgetsTheOldest() {
        #expect(SpokenWordTranslationRequestPolicy.approving("a", in: ["a", "b"]) == ["b", "a"])
        #expect(SpokenWordTranslationRequestPolicy.approving("d", in: ["a", "b", "c"], limit: 3) == ["b", "c", "d"])
        #expect(SpokenWordTranslationRequestPolicy.approving("x", in: ["a", "b"], limit: 0) == ["x"])
    }

    @Test func timingDecodesFromItsRawValue() {
        #expect(SpokenWordTranslationTiming(rawValue: "onRequest") == .onRequest)
        #expect(SpokenWordTranslationTiming(rawValue: "automatic") == .automatic)
        #expect(SpokenWordTranslationTiming(rawValue: "later") == nil)
    }
}
