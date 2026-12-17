import Foundation
import Testing
@testable import PrimuseKit

@Suite("AMLLLyricsLookupPolicy requests")
struct AMLLLyricsLookupPolicyRequestTests {
    @Test func searchURLCarriesTitleArtistAndPageSize() throws {
        let url = try #require(AMLLLyricsLookupPolicy.searchURL(title: " 某首歌 ", artistName: "陈试声"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "api.amll.dev")
        #expect(components.path == "/v1/lyrics/search")
        let items = components.queryItems ?? []
        #expect(items.first { $0.name == "musicName" }?.value == "某首歌")
        #expect(items.first { $0.name == "artistName" }?.value == "陈试声")
        #expect(items.first { $0.name == "pageSize" }?.value == "50")
    }

    @Test func searchURLWithoutArtistOmitsTheField() throws {
        let url = try #require(AMLLLyricsLookupPolicy.searchURL(title: "Idol", artistName: "  "))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.contains { $0.name == "artistName" } == false)
    }

    @Test func searchURLEncodesPlusSoItIsNotReadAsASpace() throws {
        let url = try #require(AMLLLyricsLookupPolicy.searchURL(title: "A+B", artistName: nil))
        #expect(url.absoluteString.contains("musicName=A%2BB"))
    }

    @Test func blankTitleHasNoSearch() {
        #expect(AMLLLyricsLookupPolicy.searchURL(title: " \n", artistName: "Singer") == nil)
    }

    @Test func lyricsURLUsesTheID() {
        #expect(AMLLLyricsLookupPolicy.lyricsURL(id: 7192686136682066)?.absoluteString
            == "https://api.amll.dev/v1/lyrics/get?id=7192686136682066")
        #expect(AMLLLyricsLookupPolicy.lyricsURL(id: -1) == nil)
    }

    @Test func searchArtistIsTheFirstRealName() {
        #expect(AMLLLyricsLookupPolicy.searchArtistName("Nora Sample/Kieran Vale") == "Nora Sample")
        #expect(AMLLLyricsLookupPolicy.searchArtistName("未知歌手") == nil)
        #expect(AMLLLyricsLookupPolicy.searchArtistName("群星、林小测") == "林小测")
        #expect(AMLLLyricsLookupPolicy.searchArtistName(nil) == nil)
    }
}

@Suite("AMLLLyricsLookupPolicy responses")
struct AMLLLyricsLookupPolicyResponseTests {
    @Test func decodesSearchItemsAndIgnoresExtraFields() throws {
        let body = #"""
        {"status":200,"data":{"items":[{"id":7192686136682066,"filename":"1730652389036-10000001-d1511ea9.ttml",
        "createdAt":1730652389036,"musicNames":["某首歌"],"artistNames":["陈试声"],"albumNames":["某张专辑"],
        "ncmMusicIds":["100001"],"qqMusicIds":["20002"],"appleMusicIds":["300000003"],"spotifyIds":[],
        "isrcs":["XXA000000001"],"authorIds":["10000001"],"authorUsernames":["tester1218"]}],
        "pagination":{"page":1,"pageSize":50,"total":1,"totalPages":1,"hasMore":false}}}
        """#
        let items = try AMLLLyricsLookupPolicy.decodeSearch(Data(body.utf8))
        #expect(items == [AMLLLyricsLookupPolicy.SongItem(
            id: 7192686136682066, musicNames: ["某首歌"], artistNames: ["陈试声"], albumNames: ["某张专辑"]
        )])
    }

    @Test func emptySearchDecodesToNoItems() throws {
        let body = #"{"status":200,"data":{"items":[],"pagination":{"page":1,"pageSize":50,"total":0,"totalPages":0,"hasMore":false}}}"#
        #expect(try AMLLLyricsLookupPolicy.decodeSearch(Data(body.utf8)).isEmpty)
    }

    @Test func decodesTheLyricsOfAGetResponse() throws {
        let body = #"{"status":200,"data":{"id":1,"musicNames":["Song"],"artistNames":["Singer"],"albumNames":[],"lyrics":"<tt/>","format":"ttml"}}"#
        #expect(try AMLLLyricsLookupPolicy.decodeSong(Data(body.utf8)).lyrics == "<tt/>")
    }
}

@Suite("AMLLLyricsLookupPolicy matching")
struct AMLLLyricsLookupPolicyMatchingTests {
    typealias Item = AMLLLyricsLookupPolicy.SongItem
    typealias Query = AMLLLyricsLookupPolicy.Query

    private func ids(_ query: Query, _ items: [Item]) -> [Int64] {
        AMLLLyricsLookupPolicy.rankedCandidates(for: query, in: items).map(\.id)
    }

    @Test func titleAndArtistMatch() {
        let items = [Item(id: 1, musicNames: ["某首歌"], artistNames: ["陈试声"], albumNames: ["某张专辑"])]
        #expect(ids(Query(title: "某首歌", artist: "陈试声"), items) == [1])
    }

    @Test func featuringSuffixAndAliasTitlesStillMatch() {
        let items = [
            Item(id: 1, musicNames: ["SAMPLE! (feat. Kieran Vale of Glass! At The Harbor)"], artistNames: ["Nora Sample", "Kieran Vale"]),
            Item(id: 2, musicNames: ["灯塔守望者", "Lighthouse keeper"], artistNames: ["陈试声"]),
        ]
        #expect(ids(Query(title: "SAMPLE!", artist: "Nora Sample"), items) == [1])
        #expect(ids(Query(title: "Lighthouse Keeper", artist: "陈试声"), items) == [2])
    }

    @Test func differentArtistIsRejected() {
        let items = [Item(id: 1, musicNames: ["某首歌"], artistNames: ["陈试声"])]
        #expect(ids(Query(title: "某首歌", artist: "孙测音"), items).isEmpty)
    }

    @Test func differentVersionIsRejected() {
        let items = [
            Item(id: 1, musicNames: ["纸船 (Remix摇滚版)"], artistNames: ["陈试声"]),
            Item(id: 2, musicNames: ["纸船"], artistNames: ["陈试声"]),
        ]
        #expect(ids(Query(title: "纸船", artist: "陈试声"), items) == [2])
        #expect(ids(Query(title: "某首歌 (Live)", artist: "陈试声"), [Item(id: 3, musicNames: ["某首歌"], artistNames: ["陈试声"])]).isEmpty)
    }

    @Test func manualSelectionAllowsArtistAliasesButStillRequiresTheSameTitleAndVersion() {
        let items = [
            Item(id: 1, musicNames: ["某首歌"], artistNames: ["陈试声"]),
            Item(id: 2, musicNames: ["某首歌 (Live)"], artistNames: ["陈试声"]),
            Item(id: 3, musicNames: ["雨天"], artistNames: ["Sean Tester"]),
        ]
        let query = Query(title: "某首歌", artist: "Sean Tester")
        #expect(ids(query, items).isEmpty)
        #expect(AMLLLyricsLookupPolicy.rankedCandidates(for: query, in: items, allowArtistMismatch: true).map(\.id) == [1])
    }

    @Test func ambiguousArtistsAreShownOnlyForManualSelection() {
        let items = [
            Item(id: 1, musicNames: ["Hello"], artistNames: ["Testora"]),
            Item(id: 2, musicNames: ["Hello"], artistNames: ["Mira Sol"]),
        ]
        let query = Query(title: "Hello", artist: nil)
        #expect(ids(query, items).isEmpty)
        #expect(AMLLLyricsLookupPolicy.rankedCandidates(for: query, in: items, allowArtistMismatch: true).map(\.id) == [1, 2])
    }

    @Test func eitherOfSeveralArtistsIsEnough() {
        let items = [Item(id: 1, musicNames: ["SAMPLE!"], artistNames: ["Kieran Vale", "Nora Sample"])]
        #expect(ids(Query(title: "SAMPLE!", artist: "Nora Sample / Kieran Vale"), items) == [1])
        #expect(ids(Query(title: "SAMPLE!", artist: "Nora Sample feat. Someone Else"), items) == [1])
    }

    @Test func sameAlbumAndMoreSharedArtistsRankFirst() {
        let items = [
            Item(id: 1, musicNames: ["SAMPLE!"], artistNames: ["Nora Sample"], albumNames: ["SAMPLE! - Single"]),
            Item(id: 2, musicNames: ["SAMPLE!"], artistNames: ["Nora Sample", "Kieran Vale"], albumNames: ["SAMPLE! - Single"]),
            Item(id: 3, musicNames: ["SAMPLE!"], artistNames: ["Nora Sample"], albumNames: ["Sample Days"]),
        ]
        #expect(ids(Query(title: "SAMPLE!", artist: "Nora Sample/Kieran Vale", album: "Sample Days"), items) == [3, 2, 1])
        #expect(ids(Query(title: "SAMPLE!", artist: "Nora Sample/Kieran Vale"), items) == [2, 1, 3])
    }

    @Test func withoutArtistOnlyAnUnambiguousSongIsKept() {
        let one = [
            Item(id: 1, musicNames: ["Some Sample Title"], artistNames: ["Ellis Mock"]),
            Item(id: 2, musicNames: ["Some Sample Title"], artistNames: ["Ellis Mock"]),
        ]
        #expect(ids(Query(title: "Some Sample Title", artist: nil), one) == [1, 2])
        let two = [
            Item(id: 1, musicNames: ["Hello"], artistNames: ["Testora"]),
            Item(id: 2, musicNames: ["Hello"], artistNames: ["Mira Sol"]),
        ]
        #expect(ids(Query(title: "Hello", artist: nil), two).isEmpty)
        #expect(ids(Query(title: "Hello", artist: "未知歌手"), two).isEmpty)
    }

    @Test func untitledQueryHasNoCandidates() {
        let items = [Item(id: 1, musicNames: ["某首歌"], artistNames: ["陈试声"])]
        #expect(ids(Query(title: "（）", artist: "陈试声"), items).isEmpty)
    }
}

@Suite("AMLLLyricsLookupPolicy duration")
struct AMLLLyricsLookupPolicyDurationTests {
    @Test func lyricsWithinTheSongFit() {
        #expect(AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: 265.5, songDuration: 269, artistKnown: true))
        #expect(AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: 271, songDuration: 269, artistKnown: false))
    }

    @Test func lyricsRunningPastTheSongAreALongerVersion() {
        #expect(!AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: 280, songDuration: 269, artistKnown: true))
    }

    @Test func lyricsCoveringTooLittleAreAShortVersion() {
        #expect(!AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: 85, songDuration: 240, artistKnown: true))
        #expect(AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: 150, songDuration: 360, artistKnown: true))
    }

    @Test func unknownDurationNeedsAMatchedArtist() {
        #expect(AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: 200, songDuration: nil, artistKnown: true))
        #expect(!AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: 200, songDuration: 0, artistKnown: false))
        #expect(!AMLLLyricsLookupPolicy.lyricsFit(lastLyricEnd: nil, songDuration: 200, artistKnown: true))
    }

    @Test func comparableArtistIgnoresPlaceholders() {
        #expect(AMLLLyricsLookupPolicy.hasComparableArtist(.init(title: "x", artist: "陈试声")))
        #expect(!AMLLLyricsLookupPolicy.hasComparableArtist(.init(title: "x", artist: "Various Artists")))
        #expect(!AMLLLyricsLookupPolicy.hasComparableArtist(.init(title: "x", artist: nil)))
    }
}
