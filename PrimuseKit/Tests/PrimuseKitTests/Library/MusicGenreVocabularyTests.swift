import Testing
@testable import PrimuseKit

@Suite("Music genre vocabulary")
struct MusicGenreVocabularyTests {
    private func styles(_ tag: String) -> [MusicVideoStyle] { MusicGenreVocabulary.meaning(ofTag: tag).styles }
    private func region(_ tag: String) -> MusicVideoRegion? { MusicGenreVocabulary.meaning(ofTag: tag).region }

    @Test("Every spelling of hip-hop is one style", arguments: [
        "Hip-Hop", "Hip Hop", "HipHop", "hip-hop/rap", "Rap", "说唱", "說唱", "嘻哈", "嘻哈/饶舌", "嘻哈/饒舌", "ヒップホップ/ラップ", "힙합/랩", "Хип-хоп/рэп",
    ])
    func hipHopSpellings(_ tag: String) {
        #expect(styles(tag) == [.hipHop])
    }

    @Test("Names used by stores and players map onto their style", arguments: [
        ("R&B/Soul", MusicVideoStyle.rnb), ("節奏藍調/靈魂樂", .rnb), ("节奏布鲁斯", .rnb), ("Rhythm and Blues", .rnb), ("R'n'B", .rnb),
        ("Drum & Bass", .electronic), ("Jungle/Drum'n'bass", .electronic), ("Trip-Hop", .electronic), ("舞曲", .electronic),
        ("Alternative", .rock), ("后摇", .rock), ("Death Metal/Black Metal", .rock), ("New Wave", .rock),
        ("蓝调", .jazzBlues), ("Singer/Songwriter", .folk), ("校园民谣", .folk), ("乡村", .country), ("New Age", .easyListening), ("纯音乐", .easyListening),
        ("古风", .chineseTraditional), ("中国古典音乐", .chineseTraditional), ("Chinese Opera", .chineseTraditional), ("京剧", .chineseTraditional),
        ("Reggaeton", .latin), ("雷鬼顿", .latin), ("Lovers Rock", .reggae), ("レゲエ", .reggae), ("影视原声", .soundtrack), ("アニメ", .soundtrack),
        ("儿歌", .children), ("Christian & Gospel", .religious), ("ビッグ・バンド", .jazzBlues), ("世界音乐", .world),
    ] as [(String, MusicVideoStyle)])
    func commonNames(_ tag: String, _ style: MusicVideoStyle) {
        #expect(styles(tag) == [style])
    }

    @Test("A qualifier yields to the style next to it")
    func qualifiers() {
        #expect(styles("Alternative Rap") == [.hipHop])
        #expect(styles("Indie Folk") == [.folk])
        #expect(styles("Instrumental Rock") == [.rock])
        #expect(styles("Indian Pop") == [.pop])
        #expect(region("Indian Pop") == .other)
        #expect(styles("民谣摇滚") == [.folk, .rock])
    }

    @Test("Regional pop says where, not what")
    func regionalPop() {
        for tag in ["Mandopop", "华语流行", "華語流行樂", "C-Pop", "K-Pop", "J-Pop", "French Pop"] {
            #expect(MusicGenreVocabulary.meaning(ofTag: tag).isRegionalPop)
            #expect(MusicGenreVocabulary.meaning(ofTag: tag).specificStyles.isEmpty)
        }
        #expect(!MusicGenreVocabulary.meaning(ofTag: "Pop").isRegionalPop)
        #expect(!MusicGenreVocabulary.meaning(ofTag: "中国摇滚").isRegionalPop)
        #expect(region("华语流行") == .chinese)
        #expect(region("Cantopop/HK-Pop") == .cantonese)
        #expect(region("Korean Hip-Hop") == .korean)
        #expect(region("Anime") == .japanese)
        #expect(region("Britpop") == .western)
        #expect(region("日韩") == nil)
        #expect(styles("欧美").isEmpty)
    }

    /// 下载工具把视频网站的分类写进流派字段。
    @Test("Video categories and placeholders are not genres", arguments: [
        "Music", "Entertainment", "People & Blogs", "Film & Animation", "Education", "Gaming", "Other", "Unknown", "其他", "音乐", "MV", "",
    ])
    func placeholders(_ tag: String) {
        #expect(MusicGenreVocabulary.meaning(ofTag: tag).isEmpty)
    }

    @Test("A long keyword list only counts the entries that are genre names")
    func keywordLists() {
        let keywords = "周杰伦, 告白气球, 翻唱, 弹钢琴的人, 爵士春秋, 4K, 华语流行, 说唱"
        #expect(styles(keywords) == [.pop, .hipHop])
        #expect(styles("Folk; Rock; Pop; Jazz; Blues; Latin").count == 3)
    }

    @Test("A folder counts only when the whole name is a genre")
    func labels() {
        func meaning(_ text: String) -> MusicGenreMeaning? { MusicGenreVocabulary.meaning(ofLabel: text) }
        #expect(meaning("摇滚")?.styles == [.rock])
        #expect(meaning("中国摇滚现场")?.styles == [.rock])
        #expect(meaning("中国摇滚现场")?.region == .chinese)
        #expect(meaning("欧美MV合集")?.region == .western)
        #expect(meaning("K-Pop MV 2023")?.region == .korean)
        #expect(meaning("爵士春秋") == nil)
        #expect(meaning("Rock and Roll Circus") == nil)
        #expect(meaning("周杰伦") == nil)
        #expect(meaning("MV") == nil)
        #expect(MusicGenreVocabulary.meaning(ofLabel: "钢琴版", ignoringArrangements: true) == nil)
    }
}
