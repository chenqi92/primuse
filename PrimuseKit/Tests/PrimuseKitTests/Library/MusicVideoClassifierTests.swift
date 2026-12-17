import Testing
@testable import PrimuseKit

@Suite("Music video classification")
struct MusicVideoClassifierTests {
    private func tag(_ text: String) -> MusicGenreMeaning { MusicGenreVocabulary.meaning(ofTag: text) }

    private func artist(_ genres: [(String, Int)]) -> MusicVideoArtistProfile {
        var profile = MusicVideoArtistProfile()
        for (genre, count) in genres { profile.add(tag(genre), count: count) }
        return profile
    }

    @Test("Evidence is taken in order of trust")
    func order() {
        var evidence = MusicVideoEvidence()
        evidence.folders = [tag("爵士")]
        #expect(MusicVideoClassifier.classify(evidence).styles == [.jazzBlues])
        #expect(MusicVideoClassifier.classify(evidence).styleEvidence == .folder)
        evidence.artist = artist([("Rock", 10)])
        #expect(MusicVideoClassifier.classify(evidence).styles == [.rock])
        evidence.sameSongs = [.none, tag("Folk")]
        #expect(MusicVideoClassifier.classify(evidence).styles == [.folk])
        evidence.note = tag("DJ")
        #expect(MusicVideoClassifier.classify(evidence).styles == [.electronic])
        evidence.tag = tag("Hip-Hop")
        #expect(MusicVideoClassifier.classify(evidence).styles == [.hipHop])
        #expect(MusicVideoClassifier.classify(evidence).styleEvidence == .tag)
    }

    /// 现场版、综艺版几乎都被标成「华语流行」。
    @Test("Regional pop yields to a specific style and still counts as pop without one")
    func regionalPop() {
        var evidence = MusicVideoEvidence(tag: tag("华语流行"))
        #expect(MusicVideoClassifier.classify(evidence).styles == [.pop])
        #expect(MusicVideoClassifier.classify(evidence).region == .chinese)
        evidence.artist = artist([("Chinese Hip-Hop", 8), ("Hip-Hop/Rap", 7), ("Mandopop", 1)])
        #expect(MusicVideoClassifier.classify(evidence).styles == [.hipHop])
        #expect(MusicVideoClassifier.classify(evidence).region == .chinese)
        evidence.isUserEdited = true
        #expect(MusicVideoClassifier.classify(evidence).styles == [.pop])
    }

    @Test("A folder named after a style beats a generic pop artist")
    func folderBeatsGenericPop() {
        let evidence = MusicVideoEvidence(artist: artist([("Pop", 5)]), folders: [tag("摇滚")])
        #expect(MusicVideoClassifier.classify(evidence).styles == [.rock])
    }

    @Test("An artist's main style needs real weight")
    func artistStyle() {
        // 一百首华语流行里夹着几首别的,说明不了什么。
        #expect(artist([("Mandopop", 92), ("Rock", 1)]).styles == [.pop])
        #expect(artist([("Mandopop", 79), ("Cantopop/HK-Pop", 12), ("Soundtrack", 2), ("Pop", 1)]).styles == [.pop])
        #expect(artist([("华语说唱", 1), ("华语流行", 1)]).styles == [.pop])
        // 原声、纯音乐多半说的是用途。
        #expect(artist([("Mandopop", 3), ("Instrumental", 2)]).styles == [.pop])
        #expect(artist([("Soundtrack", 30), ("Classical", 5)]).styles == [.soundtrack])
        #expect(artist([("Folk", 48), ("Mandopop", 3)]).styles == [.folk])
        #expect(artist([("Pop; Rock", 10)]).styles == [.pop, .rock])
        // 什么都唱:说不准。
        #expect(artist([("Rock", 4), ("Jazz", 4), ("Electronic", 4)]).styles.isEmpty)
        #expect(artist([("Music", 12)]).styles.isEmpty)
    }

    @Test("An artist's region comes from tags first, then from how the titles are written")
    func artistRegion() {
        #expect(artist([("Mandopop", 6), ("Cantopop", 4)]).region == .chinese)
        #expect(artist([("Cantopop", 9), ("Mandopop", 1)]).region == .cantonese)
        #expect(artist([("K-Pop", 9), ("J-Pop", 1)]).region == .korean)
        #expect(artist([("J-Pop", 5), ("K-Pop", 5)]).region == nil)
        func titles(_ count: Int, kana: Int = 0, hangul: Int = 0, han: Int = 0, western: Int = 0) -> MusicVideoRegion? {
            var profile = MusicVideoArtistProfile()
            profile.addTitles(count, kana: kana, hangul: hangul, han: han, western: western)
            return profile.region
        }
        #expect(titles(10, western: 10) == .western)
        #expect(titles(2, western: 2) == nil)
        #expect(titles(10, hangul: 3, western: 7) == .korean)
        #expect(titles(10, kana: 4, han: 4, western: 2) == .japanese)
        #expect(titles(10, kana: 2, han: 8) == .chinese)
        #expect(titles(0) == nil)
    }

    @Test("Spellings of one artist are counted together")
    func mergedSpellings() {
        var merged = artist([("Rock", 1)])
        #expect(merged.styles == [.rock])
        merged.merge(artist([("Mandopop", 30)]))
        #expect(merged.styles == [.pop])
        #expect(merged.region == .chinese)
        #expect(!artist([]).isKnown && merged.isKnown)
    }

    @Test("The written language is the last resort for the region")
    func scripts() {
        #expect(MusicVideoClassifier.scriptRegion(of: "TESTORA ためし") == .japanese)
        #expect(MusicVideoClassifier.scriptRegion(of: "見本太郎 桜道") == .japanese)
        #expect(MusicVideoClassifier.scriptRegion(of: "TESTORA 테스트") == .korean)
        #expect(MusicVideoClassifier.scriptRegion(of: "陈试声 Sample") == .chinese)
        #expect(MusicVideoClassifier.scriptRegion(of: "示例の歌") == .chinese)
        #expect(MusicVideoClassifier.scriptRegion(of: "Nora Sample First Title") == nil)
        #expect(MusicVideoClassifier.scriptRegion(of: "诺拉·示例 First Title") == .western)
        let evidence = MusicVideoEvidence(artist: artist([("J-Pop", 3)]), text: "見本太郎 試聴")
        #expect(MusicVideoClassifier.classify(evidence).region == .japanese)
    }

    @Test("Without evidence a video stays unclassified")
    func unclassified() {
        #expect(MusicVideoClassifier.classify(MusicVideoEvidence(tag: tag("Music"), text: "video 01")) == .unclassified)
    }

    // MARK: 筛选

    private let videos: [MusicVideoClassification] = [
        .init(styles: [.pop], styleEvidence: .tag, region: .chinese, regionEvidence: .tag),
        .init(styles: [.pop, .rock], styleEvidence: .tag, region: .cantonese, regionEvidence: .tag),
        .init(styles: [.rock], styleEvidence: .artist, region: .western, regionEvidence: .artist),
        .init(region: .chinese, regionEvidence: .script),
        .unclassified,
    ]

    @Test("Mandarin lists Cantonese too, and unclassified is reachable")
    func filtering() {
        func count(_ filter: MusicVideoFilter) -> Int { videos.filter(filter.matches).count }
        #expect(count(MusicVideoFilter()) == 5)
        #expect(count(.init(style: .value(.rock))) == 2)
        #expect(count(.init(region: .value(.chinese))) == 3)
        #expect(count(.init(region: .value(.cantonese))) == 1)
        #expect(count(.init(style: .unclassified)) == 2)
        #expect(count(.init(style: .unclassified, region: .value(.chinese))) == 1)
        #expect(!MusicVideoFilter().isActive)
    }

    @Test("Menu counts match what choosing the entry lists")
    func optionCounts() {
        for filter in [MusicVideoFilter(), .init(style: .value(.rock)), .init(region: .value(.chinese)), .init(style: .unclassified)] {
            let options = MusicVideoFilterOptions(videos, filter: filter)
            for option in options.styles {
                #expect(option.count == videos.filter(MusicVideoFilter(style: option.choice, region: filter.region).matches).count)
            }
            for option in options.regions {
                #expect(option.count == videos.filter(MusicVideoFilter(style: filter.style, region: option.choice).matches).count)
            }
        }
        let options = MusicVideoFilterOptions(videos, filter: .init(region: .value(.western)))
        #expect(options.styles.map(\.choice) == [.any, .value(.rock)])
        #expect(options.offersStyles && options.offersRegions)
    }

    @Test("Nothing to choose from hides the menus")
    func noOptions() {
        let options = MusicVideoFilterOptions([MusicVideoClassification.unclassified], filter: MusicVideoFilter())
        #expect(!options.offersStyles && !options.offersRegions)
    }
}
