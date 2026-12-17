import Testing
@testable import PrimuseKit

@Suite("Music video artist spellings")
struct MusicVideoArtistKeysTests {
    @Test("Case, width, accents, Traditional forms, spaces and punctuation do not matter", arguments: [
        ("陳試聲", "陈试声"), ("林試杰", "林试杰"), ("T.S.T", "TST"), ("Téstora", "TESTORA"), ("ＴＳＴ４８", "TST48"), ("A-Tes", "A Tes"),
        ("诺拉·示例", "诺拉示例"), ("Cups N' Plates", "Cups N’ Plates"), ("Te\u{301}stora", "Téstora"),
    ])
    func wholeNames(_ first: String, _ second: String) {
        var keys = MusicVideoArtistKeys()
        #expect(keys.keys(of: first).whole == keys.keys(of: second).whole)
    }

    @Test("Names written side by side can be found by either part")
    func parts() {
        var keys = MusicVideoArtistKeys()
        #expect(keys.keys(of: "陳試聲 (Sean Tester)").parts == ["陈试声", "seantester"])
        #expect(keys.keys(of: "T.G.M.陳試聲").parts == ["陈试声", "tgm"])
        #expect(keys.keys(of: "陈试声&林小测").parts == ["陈试声", "林小测"])
        #expect(keys.keys(of: "TU (테스트)").parts == ["테스트", "tu"])
        #expect(keys.keys(of: "Cup, Plate & Fork").parts.isEmpty)
        #expect(keys.keys(of: "Official試奏dism").parts == ["试奏"])
        #expect(keys.keys(of: "陈试声").parts.isEmpty)
    }

    @Test("Short Latin words are only looked up when written in capitals")
    func searchKeys() {
        var keys = MusicVideoArtistKeys()
        #expect(keys.searchKey(for: "TEA") == "tea")
        #expect(keys.searchKey(for: "Tea") == nil)
        #expect(keys.searchKey(for: "Testora") == "testora")
        #expect(keys.searchKey(for: "林测") == "林测")
        #expect(keys.searchKey(for: "林") == nil)
    }
}
