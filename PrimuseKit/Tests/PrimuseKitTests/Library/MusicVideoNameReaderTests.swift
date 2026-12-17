import Testing
@testable import PrimuseKit

@Suite("Music video file names")
struct MusicVideoNameReaderTests {
    /// 有没有一条读法同时给出这个歌名和这位艺人(按曲库匹配用的口径比)。
    private func reads(_ fileName: String, title: String, artist: String, folders: [String] = ["MV"]) -> Bool {
        let clues = MusicVideoNameReader.clues(fileName: fileName, title: fileName, artist: nil, folders: folders)
        let key = ExternalTrackMatchPolicy.normalizedCoreTitle(title)
        let wanted = Set(ExternalTrackMatchPolicy.artistTokens(artist))
        return clues.readings.contains { reading in
            reading.titles.contains { ExternalTrackMatchPolicy.normalizedCoreTitle($0) == key }
                && reading.artists.contains { !wanted.isDisjoint(with: ExternalTrackMatchPolicy.artistTokens($0)) }
        }
    }

    @Test("Common layouts give the right title and artist", arguments: [
        ("陈试声 - 某首歌.mp4", "某首歌", "陈试声"),
        ("陈试声-某首歌.mp4", "某首歌", "陈试声"),
        ("某首歌 - 陈试声.mp4", "某首歌", "陈试声"),
        ("陈试声 - 某首歌 Official MV.mp4", "某首歌", "陈试声"),
        ("陳試聲 Sean Tester【試聽歌 Sample Title】Official MV [aB3dE6gH9jK].mp4", "试听歌", "陈试声"),
        ("林試聲 TJ Lin – 試聽 Sample South (官方完整版MV).mp4", "试听", "林试声"),
        ("陈试声《某首歌》MV.mp4", "某首歌", "陈试声"),
        ("【4K修复】陈试声 - 某首歌.mp4", "某首歌", "陈试声"),
        ("林小测-某首歌(国语)(原版MV).mkv", "某首歌", "林小测"),
        ("某首歌-林小测-国语-流行.mpg", "某首歌", "林小测"),
        ("陈试声_某首歌_MV_1080P.mp4", "某首歌", "陈试声"),
        ("陈试声 某首歌.mp4", "某首歌", "陈试声"),
        ("陈试声 Sample MV.mp4", "Sample", "陈试声"),
        ("某首歌(陈试声、林小测).mpg", "某首歌", "林小测"),
        ("TEST - 某一首歌 现场版.mp4", "某一首歌", "TEST"),
        ("TESTORA「ためし」 Official Music Video.mp4", "ためし", "TESTORA"),
        ("[MV] TU(테스트) _ Sample(샘플) (Feat. A-TES).mp4", "Sample (feat. A-TES)", "TU"),
        ("TESTORA - 'Some Sample Title' M_V.mp4", "Some Sample Title", "TESTORA"),
        ("A-Tes-某一首歌.mkv", "某一首歌", "A-Tes"),
        ("Tes-T-99 Samples.avi", "99 Samples", "TES-T"),
        ("T.S.T-SampleStar.mpg", "SampleStar", "T.S.T"),
        ("Testora.Sample.2015.1080p.WEB-DL.x264.mkv", "Sample", "Testora"),
        ("Testora Some Sample Official Video.mp4", "Some Sample", "Testora"),
        ("Nora Sample - Ejemplo ft. Don Prueba.mp4", "Ejemplo (feat. Don Prueba)", "Nora Sample"),
        ("Cups N' Plates - Sample O' Mine (Official Music Video).mp4", "Sample O' Mine", "Cups N' Plates"),
        ("99 Testballons - Testora.mp4", "99 Testballons", "Testora"),
        ("Nora Sample - Sample Song.mp4", "Sample Song", "Nora Sample"),
        ("林测 - 某首歌 - 某张专辑.mkv", "某首歌", "林测"),
        ("Testora - Music.mp4", "Music", "Testora"),
        ("XY/ZW - Sampled (Official Video)", "Sampled", "XY/ZW"),
        ("Nora Sample - New Song (Official Video).mp4", "New Song", "Nora Sample"),
        ("陈试声 - 流行 - MV.mp4", "流行", "陈试声"),
        ("林小测.某首歌.mkv", "某首歌", "林小测"),
        ("【林小测】某首歌.mkv", "某首歌", "林小测"),
        ("【林小测】《某首歌》 MV 1080P 修复版.mp4", "某首歌", "林小测"),
        ("《某首歌》林小测.mp4", "某首歌", "林小测"),
        ("林小测某首歌.mpg", "某首歌", "林小测"),
        ("某首歌林小测.mpg", "某首歌", "林小测"),
        ("林小测+某首歌.mkv", "某首歌", "林小测"),
        ("林小测 - 某首歌 MTV.mpg", "某首歌", "林小测"),
        ("Testora某一首歌.mkv", "某一首歌", "Testora"),
        ("陈试声 Sean Tester 试听 Sample Day.mkv", "试听", "陈试声"),
        ("测试五人 Testfive [ 試聽錯過 Sample in time ] Official Music Video.mp4", "试听错过", "测试五人"),
        ("华语经典：林小测 - 某首歌.mkv", "某首歌", "林小测"),
        ("0001.陈试声-某首歌.mkv", "某首歌", "陈试声"),
        ("100123-陈试声-某首歌.mkv", "某首歌", "陈试声"),
        ("2974 - 陈试声.mkv", "2974", "陈试声"),
        ("283 Club - 某首歌.mkv", "某首歌", "283 Club"),
        ("Nora + The Samples - Sample Days.mkv", "Sample Days", "Nora + The Samples"),
    ])
    func layouts(_ fileName: String, _ title: String, _ artist: String) {
        #expect(reads(fileName, title: title, artist: artist))
    }

    @Test("The folder names the artist when the file does not")
    func artistFolders() {
        #expect(reads("某首歌.mkv", title: "某首歌", artist: "陈试声", folders: ["陈试声", "MV"]))
        #expect(reads("01.某首歌.mkv", title: "某首歌", artist: "陈试声", folders: ["某张专辑", "陈试声MV合集"]))
        let clues = MusicVideoNameReader.clues(fileName: "某首歌.mkv", title: "某首歌", artist: nil, folders: ["欧美", "MV"])
        #expect(!clues.artists.contains("欧美"))
        #expect(!clues.artists.contains("MV"))
    }

    @Test("Names without a separator only give guesses, and a bare title gives no artist")
    func guesses() {
        func clues(_ fileName: String) -> MusicVideoNameClues {
            MusicVideoNameReader.clues(fileName: fileName, title: fileName, artist: nil, folders: ["MV"])
        }
        #expect(clues("林小测某首歌.mpg").artists.isEmpty)
        #expect(clues("林小测某首歌.mpg").guessedArtists.contains("林小测"))
        #expect(clues("Nora.Sample.Some.Title.1982.BluRay.1080p.mkv").guessedArtists.contains("Nora Sample"))
        #expect(clues("Testora.Sample.2015.1080p.mkv").guessedArtists.contains("Testora"))
        // 两个字的、一个英文词的太容易是歌名的一部分。
        #expect(!clues("银杏树下的路口.mkv").guessedArtists.contains("银杏"))
        #expect(!clues("Sample of Titles.mkv").guessedArtists.contains("Sample"))
        #expect(clues("试听.mkv").artists.isEmpty && clues("试听.mkv").guessedArtists.isEmpty)
    }

    /// 下载来的外语 MV 常带着中文的附注。
    @Test("Subtitles and quality notes do not make a song Chinese", arguments: [
        ("Testora - Sample【中英字幕】.mp4", nil), ("【中字】TESTORA - Sample Title.mp4", nil), ("Testora《Sample》中英字幕 1080P.mp4", nil),
        ("【4K60帧】Testora - Sample【收藏级画质】.mkv", nil), ("[MV] TU(테스트) _ Sample(샘플).mp4", MusicVideoRegion.korean),
        ("Sean Tester【試聽歌】Official MV.mp4", .chinese), ("陈试声 - Sample.mp4", .chinese), ("TESTORA「ためし」.mp4", .japanese),
    ] as [(String, MusicVideoRegion?)])
    func script(_ fileName: String, _ region: MusicVideoRegion?) {
        let clues = MusicVideoNameReader.clues(fileName: fileName, title: fileName, artist: nil)
        #expect(MusicVideoClassifier.scriptRegion(of: clues.text) == region)
    }

    @Test("Written genre and language notes are kept, places and arrangements are not")
    func notes() {
        func note(_ fileName: String) -> MusicGenreMeaning {
            MusicVideoNameReader.clues(fileName: fileName, title: fileName, artist: nil).note
        }
        #expect(note("陈试声-某首歌粤语版.mkv").region == .cantonese)
        #expect(note("Testora - 某首歌(粤语)[1080P].mkv").region == .cantonese)
        #expect(note("某首歌-林小测-国语-流行.mpg").region == .chinese)
        #expect(note("【古风】陈试声-某首歌.mp4").styles == [.chineseTraditional])
        #expect(note("测试乐团 - 某首歌 (DJ版).mp4").styles == [.electronic])
        #expect(note("林小测 - 某首歌 (Live in 香港演唱会 1999).mkv").isEmpty)
        #expect(note("陈试声 - 某首歌 (钢琴版).mp4").isEmpty)
        #expect(note("某首歌-林小测-国语-合唱.mpg").styles.isEmpty)
        // 歌名本身像曲风名。
        #expect(note("TESTORA「アニメ」 Official Music Video.mp4").isEmpty)
        #expect(note("TESTORA - アニメ.mp4").isEmpty)
    }
}
