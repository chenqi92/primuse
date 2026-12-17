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
        ("周杰伦 - 告白气球.mp4", "告白气球", "周杰伦"),
        ("周杰伦-告白气球.mp4", "告白气球", "周杰伦"),
        ("告白气球 - 周杰伦.mp4", "告白气球", "周杰伦"),
        ("周杰伦 - 告白气球 Official MV.mp4", "告白气球", "周杰伦"),
        ("周杰倫 Jay Chou【告白氣球 Love Confession】Official MV [bu7nU9Mhpyo].mp4", "告白气球", "周杰伦"),
        ("林俊傑 JJ Lin – 江南 River South (官方完整版MV).mp4", "江南", "林俊杰"),
        ("陈奕迅《十年》MV.mp4", "十年", "陈奕迅"),
        ("【4K修复】陈奕迅 - 十年.mp4", "十年", "陈奕迅"),
        ("蔡依林-说爱你(国语)(原版MV).mkv", "说爱你", "蔡依林"),
        ("说爱你-蔡依林-国语-流行.mpg", "说爱你", "蔡依林"),
        ("周杰伦_告白气球_MV_1080P.mp4", "告白气球", "周杰伦"),
        ("周杰伦 告白气球.mp4", "告白气球", "周杰伦"),
        ("周杰伦 Mojito MV.mp4", "Mojito", "周杰伦"),
        ("屋顶(周杰伦、温岚).mpg", "屋顶", "温岚"),
        ("GAI - 沧海一声笑 现场版.mp4", "沧海一声笑", "GAI"),
        ("YOASOBI「アイドル」 Official Music Video.mp4", "アイドル", "YOASOBI"),
        ("[MV] IU(아이유) _ Palette(팔레트) (Feat. G-DRAGON).mp4", "Palette (feat. G-DRAGON)", "IU"),
        ("BLACKPINK - 'How You Like That' M_V.mp4", "How You Like That", "BLACKPINK"),
        ("A-Lin-有一种悲伤.mkv", "有一种悲伤", "A-Lin"),
        ("Jay-Z-99 Problems.avi", "99 Problems", "JAY-Z"),
        ("S.H.E-SuperStar.mpg", "SuperStar", "S.H.E"),
        ("Adele.Hello.2015.1080p.WEB-DL.x264.mkv", "Hello", "Adele"),
        ("Eminem Without Me Official Video.mp4", "Without Me", "Eminem"),
        ("Luis Fonsi - Despacito ft. Daddy Yankee.mp4", "Despacito (feat. Daddy Yankee)", "Luis Fonsi"),
        ("Guns N' Roses - Sweet Child O' Mine (Official Music Video).mp4", "Sweet Child O' Mine", "Guns N' Roses"),
        ("99 Luftballons - Nena.mp4", "99 Luftballons", "Nena"),
        ("Elton John - Your Song.mp4", "Your Song", "Elton John"),
        ("王菲 - 红豆 - 唱游.mkv", "红豆", "王菲"),
        ("Madonna - Music.mp4", "Music", "Madonna"),
        ("AC/DC - Thunderstruck (Official Video)", "Thunderstruck", "AC/DC"),
        ("Howard Jones - New Song (Official Video).mp4", "New Song", "Howard Jones"),
        ("周杰伦 - 流行 - MV.mp4", "流行", "周杰伦"),
    ])
    func layouts(_ fileName: String, _ title: String, _ artist: String) {
        #expect(reads(fileName, title: title, artist: artist))
    }

    @Test("The folder names the artist when the file does not")
    func artistFolders() {
        #expect(reads("告白气球.mkv", title: "告白气球", artist: "周杰伦", folders: ["周杰伦", "MV"]))
        #expect(reads("01.告白气球.mkv", title: "告白气球", artist: "周杰伦", folders: ["床边故事", "周杰伦MV合集"]))
        let clues = MusicVideoNameReader.clues(fileName: "告白气球.mkv", title: "告白气球", artist: nil, folders: ["欧美", "MV"])
        #expect(!clues.artists.contains("欧美"))
        #expect(!clues.artists.contains("MV"))
    }

    /// 下载来的外语 MV 常带着中文的附注。
    @Test("Subtitles and quality notes do not make a song Chinese", arguments: [
        ("Adele - Hello【中英字幕】.mp4", nil), ("【中字】BLACKPINK - Pink Venom.mp4", nil), ("Adele《Hello》中英字幕 1080P.mp4", nil),
        ("【4K60帧】Coldplay - Yellow【收藏级画质】.mkv", nil), ("[MV] IU(아이유) _ Palette(팔레트).mp4", MusicVideoRegion.korean),
        ("Jay Chou【告白氣球】Official MV.mp4", .chinese), ("周杰伦 - Mojito.mp4", .chinese), ("YOASOBI「アイドル」.mp4", .japanese),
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
        #expect(note("陈奕迅-富士山下粤语版.mkv").region == .cantonese)
        #expect(note("Beyond - 海阔天空(粤语)[1080P].mkv").region == .cantonese)
        #expect(note("说爱你-蔡依林-国语-流行.mpg").region == .chinese)
        #expect(note("【古风】河图-倾尽天下.mp4").styles == [.chineseTraditional])
        #expect(note("凤凰传奇 - 最炫民族风 (DJ版).mp4").styles == [.electronic])
        #expect(note("刘德华 - 忘情水 (Live in 香港演唱会 1999).mkv").isEmpty)
        #expect(note("周杰伦 - 告白气球 (钢琴版).mp4").isEmpty)
        #expect(note("忘情水-刘德华-国语-合唱.mpg").styles.isEmpty)
        // 歌名本身像曲风名。
        #expect(note("YOASOBI「アイドル」 Official Music Video.mp4").isEmpty)
        #expect(note("YOASOBI - アイドル.mp4").isEmpty)
    }
}
