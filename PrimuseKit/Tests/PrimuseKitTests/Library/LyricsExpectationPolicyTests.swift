import Testing
@testable import PrimuseKit

@Suite("Lyrics expectation")
struct LyricsExpectationPolicyTests {
    private func expects(_ genre: String?, title: String = "Paper Boats") -> Bool {
        LyricsExpectationPolicy.expectsLyrics(title: title, genre: genre)
    }

    @Test("Classical tags in the languages of the app", arguments: [
        "Classical", "classical music", "Classical Guitar", "Modern Classical", "20th Century Classical", "Baroque Era", "Chamber Music",
        "String Quartet", "Piano Concerto", "Symphony", "Orchestral", "Neo-Classical", "Neoclassical", "Klassik", "Klassische Musik",
        "Musique classique", "Música clásica", "Música Clássica", "Música Erudita", "Muzyka klasyczna", "Muzyka poważna", "Klasik Müzik",
        "Классическая музыка", "Класична музика",
        "古典", "古典音乐", "古典音樂", "西方古典音乐", "交响乐", "交響樂", "钢琴协奏曲", "室内乐", "クラシック", "クラシック音楽", "室内楽", "交響曲",
        "클래식", "클래식 음악", "คลาสสิก", "موسيقى كلاسيكية", "Classical; Piano", "Classical;Symphony",
    ])
    func classical(_ genre: String) {
        #expect(!expects(genre))
    }

    @Test("Instrumental tags, also next to other genres", arguments: [
        "Instrumental", "INSTRUMENTAL", "Instrumental Rock", "Instrumental Hip-Hop", "Pop; Instrumental", "Instrumentalmusik",
        "Musique instrumentale", "Инструментальная музыка", "Enstrümantal", "Solo Piano", "纯音乐", "純音樂", "器乐", "轻音乐", "輕音樂",
        "演奏曲", "钢琴曲", "钢琴独奏", "小提琴獨奏", "インストゥルメンタル", "연주곡", "บรรเลง", "वाद्य संगीत", "古典;流行;纯音乐",
    ])
    func instrumental(_ genre: String) {
        #expect(!expects(genre))
    }

    @Test("Sung, mixed and unclear genres still expect lyrics", arguments: [
        "", "Pop", "Classic", "Classic Rock", "Opera", "Classical; Opera", "Classical Crossover", "Classical Vocal", "Symphonic Metal",
        "Neoclassical Metal", "Baroque Pop", "Chamber Pop", "Orchestral Pop", "Choral", "Lied", "Renaissance", "Soundtrack", "Score",
        "Jazz", "Blues", "Electronic", "Ambient", "New Age", "Easy Listening", "Lounge", "Piano", "Guitar", "Solo", "Romantic", "Contemporary R&B",
        "20th Century", "Music", "音乐", "钢琴", "古典跨界", "古典流行", "中国古典音乐", "古典声乐", "歌剧", "合唱", "交响金属", "影视原声", "爵士",
        "新世纪", "民乐", "Indian Classical", "Klasik Türk Müziği", "Classical; Pop", "クラシック; ポップ",
    ])
    func stillExpected(_ genre: String) {
        #expect(expects(genre))
    }

    @Test("No genre at all expects lyrics")
    func noGenre() {
        #expect(expects(nil))
    }

    @Test("Titles that say so", arguments: [
        "Paper Boats (Instrumental)", "Paper Boats INSTRUMENTAL ver.", "Paper Boats -off vocal ver.-", "纸船 (伴奏)", "纸船（伴奏）", "纸船【伴奏】",
        "纸船[伴奏]", "纸船［伴奏］", "纸船-伴奏", "纸船_伴奏", "纸船 伴奏", "纸船\u{3000}伴奏", "纸船(纯伴奏)", "纸船 纯音乐版", "紙船(純音樂)", "纸船(消音版)", "紙の舟(オフボーカル)", "종이배 (인스트루멘탈)",
    ])
    func titles(_ title: String) {
        #expect(!expects("Pop", title: title))
    }

    @Test("Titles that only mention an accompaniment or a genre", arguments: [
        "无伴奏合唱", "钢琴伴奏", "伴奏", "カラオケ行こう", "Sonata", "Symphony No. 5", "Piano", "Off", "Vocal",
    ])
    func plainTitles(_ title: String) {
        #expect(expects("Pop", title: title))
        #expect(expects(nil, title: title))
    }

    @Test("Every title mark is one the app already reads as a version without vocals")
    func marksAreKnown() {
        for mark in LyricsExpectationPolicy.titleMarks + [LyricsExpectationPolicy.backingTrackMark] {
            #expect(KaraokeCompanionPolicy.markers.contains(mark) || ExternalTrackMatchPolicy.isTitleAnnotation(mark), "\(mark)")
            #expect(mark == mark.lowercased(), "\(mark)")
        }
    }
}
