import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home Hero Carousel Selection")
struct HomeHeroCarouselSelectionTests {
    private typealias Candidate = HomeHeroCarouselSelection.Candidate

    private func candidates(_ prefix: String, albums: Int, songsPerAlbum: Int = 1) -> [Candidate] {
        (0..<albums).flatMap { album in
            (0..<songsPerAlbum).map { song in
                Candidate(songID: "\(prefix)-a\(album)-s\(song)", albumKey: "\(prefix)-album-\(album)")
            }
        }
    }

    private func pool(
        _ songs: [(id: String, album: String, track: Int?)],
        played: Set<String> = [],
        seed: UInt64 = 20261004,
        limit: Int = 32
    ) -> [Candidate] {
        var pool = HomeHeroCarouselSelection.RediscoveryPool(
            seed: seed,
            playedAlbumKeys: played,
            limit: limit
        )
        for song in songs {
            pool.consider(songID: song.id, albumKey: song.album, trackNumber: song.track)
        }
        return pool.candidates()
    }

    @Test("记住的排名去掉放过的专辑,与带着放过的重扫一遍相同;不够判断时要求重扫")
    func rankingAnswersForAnyPlayedAlbums() throws {
        typealias Ranking = HomeHeroCarouselSelection.RediscoveryRanking
        var random = SystemRandomNumberGenerator()
        for albums in [3, 40, 400] {
            let songs = (0..<albums * 3).map { index in
                (id: "s\(index)", album: "album-\(index % albums)", track: Int?.some((index * 7) % 11))
            }.shuffled(using: &random)
            let everything = Set(songs.map(\.album)).sorted()
            var wide = HomeHeroCarouselSelection.RediscoveryPool(
                seed: 9, playedAlbumKeys: [], limit: Ranking.width(playedAlbums: 20, limit: 32)
            )
            for song in songs { wide.consider(songID: song.id, albumKey: song.album, trackNumber: song.track) }
            let ranking = wide.ranking()
            for count in [0, 1, 20, 50] {
                let played = Set(everything.shuffled(using: &random).prefix(count))
                let kept = try #require(ranking.candidates(excluding: played, limit: 32))
                #expect(kept == pool(songs, played: played, seed: 9, limit: 32), "albums=\(albums) played=\(count)")
            }
            #expect((ranking.candidates(excluding: Set(everything), limit: 32) == nil) == (albums == 400))
        }
    }

    @Test("三组各占名额,一张专辑只出一张卡,总数 8")
    func quotasAndAlbumDedup() {
        let recent = candidates("r", albums: 10, songsPerAlbum: 3)
        let added = candidates("n", albums: 10, songsPerAlbum: 3)
        let rediscovery = candidates("o", albums: 10)
        let picked = HomeHeroCarouselSelection.pick(
            recent: recent, added: added, rediscovery: rediscovery, seed: 20261004,
            count: HomeHeroCarouselSelection.featuredCount
        )
        #expect(picked.count == HomeHeroCarouselSelection.featuredCount)
        #expect(picked.filter { $0.hasPrefix("r-") }.count == 3)
        #expect(picked.filter { $0.hasPrefix("o-") }.count == 3)
        #expect(picked.filter { $0.hasPrefix("n-") }.count == 2)
        let albums = picked.map { $0.split(separator: "-").prefix(2).joined(separator: "-") }
        #expect(Set(albums).count == picked.count)
    }

    @Test("一圈摆满:正中 8 张仍按配额,往外三组轮流接着摆,专辑不重复")
    func fullLapKeepsFeaturedCenter() {
        let picked = HomeHeroCarouselSelection.pick(
            recent: candidates("r", albums: 30),
            added: candidates("n", albums: 30),
            rediscovery: candidates("o", albums: 30),
            seed: 20261004
        )
        #expect(picked.count == HomeHeroCarouselSelection.cardCount)
        #expect(Set(picked).count == picked.count)
        // 前 8 张从正中往两边摆,落在 [正中 - 3, 正中 + 4]。
        let center = HomeHeroCarouselSelection.initialIndex(count: picked.count)
        let featured = picked[(center - 3)...(center + 4)]
        #expect(featured.filter { $0.hasPrefix("r-") }.count == 3)
        #expect(featured.filter { $0.hasPrefix("o-") }.count == 3)
        #expect(featured.filter { $0.hasPrefix("n-") }.count == 2)
        for prefix in ["r-", "o-", "n-"] {
            #expect(picked.filter { $0.hasPrefix(prefix) }.count >= 15)
        }
    }

    @Test("一圈里某一组用完时其余组接着轮,候选不够就有多少摆多少")
    func fullLapWithUnevenGroups() {
        let picked = HomeHeroCarouselSelection.pick(
            recent: candidates("r", albums: 2),
            added: [],
            rediscovery: candidates("o", albums: 100),
            seed: 20261004
        )
        #expect(picked.count == HomeHeroCarouselSelection.cardCount)
        #expect(picked.filter { $0.hasPrefix("r-") }.count == 2)

        let few = HomeHeroCarouselSelection.pick(
            recent: candidates("r", albums: 4),
            added: candidates("n", albums: 4),
            rediscovery: candidates("o", albums: 4),
            seed: 20261004
        )
        #expect(few.count == 12)
        #expect(Set(few).count == 12)
    }

    @Test("同一张专辑出现在两组里只算一次")
    func crossGroupDedup() {
        let shared = Candidate(songID: "recent-song", albumKey: "same-album")
        let again = Candidate(songID: "added-song", albumKey: "same-album")
        let picked = HomeHeroCarouselSelection.pick(
            recent: [shared], added: [again], rediscovery: [], seed: 1
        )
        #expect(picked == ["recent-song"])
    }

    @Test("某一组不够时由其余组补满")
    func shortGroupsAreFilled() {
        let picked = HomeHeroCarouselSelection.pick(
            recent: [],
            added: candidates("n", albums: 3),
            rediscovery: candidates("o", albums: 20),
            seed: 20261004,
            count: HomeHeroCarouselSelection.featuredCount
        )
        #expect(picked.count == 8)
        #expect(picked.filter { $0.hasPrefix("n-") }.count == 2)
        #expect(picked.filter { $0.hasPrefix("o-") }.count == 6)
    }

    @Test("同一个种子反复计算不变,候选顺序不影响结果,换个种子换一组")
    func stableForSeed() {
        let recent = candidates("r", albums: 12)
        let added = candidates("n", albums: 12)
        let rediscovery = candidates("o", albums: 12)
        let today = HomeHeroCarouselSelection.pick(
            recent: recent, added: added, rediscovery: rediscovery, seed: 20261004
        )
        for _ in 0..<10 {
            #expect(HomeHeroCarouselSelection.pick(
                recent: recent, added: added, rediscovery: rediscovery, seed: 20261004
            ) == today)
        }
        #expect(HomeHeroCarouselSelection.pick(
            recent: recent.reversed(), added: added.reversed(), rediscovery: rediscovery,
            seed: 20261004
        ) == today)
        #expect(HomeHeroCarouselSelection.pick(
            recent: recent, added: added, rediscovery: rediscovery, seed: 20261005
        ) != today)
    }

    @Test("从中间往两边摆:排第一的在正中,相邻两张不来自同一组")
    func centerOutArrangement() {
        #expect(HomeHeroCarouselSelection.centerOut(["0", "1", "2", "3", "4", "5", "6", "7"])
            == ["6", "4", "2", "0", "1", "3", "5", "7"])
        #expect(HomeHeroCarouselSelection.centerOut(["0", "1", "2"]) == ["2", "0", "1"])
        #expect(HomeHeroCarouselSelection.initialIndex(count: 8) == 3)
        #expect(HomeHeroCarouselSelection.initialIndex(count: 3) == 1)
        #expect(HomeHeroCarouselSelection.initialIndex(count: 0) == 0)

        let picked = HomeHeroCarouselSelection.pick(
            recent: candidates("r", albums: 5),
            added: candidates("n", albums: 5),
            rediscovery: candidates("o", albums: 5),
            seed: 20261004,
            count: HomeHeroCarouselSelection.featuredCount
        )
        #expect(picked[HomeHeroCarouselSelection.initialIndex(count: picked.count)].hasPrefix("r-"))
        for index in picked.indices.dropLast() {
            #expect(picked[index].prefix(1) != picked[index + 1].prefix(1))
        }
    }

    @Test("正中那张出自哪一组由种子定,领头的组空着就轮到下一组")
    func seedPicksLeadGroup() {
        let recent = candidates("r", albums: 5)
        let added = candidates("n", albums: 5)
        let rediscovery = candidates("o", albums: 5)
        func centered(_ seed: UInt64, recent: [Candidate]) -> String {
            let picked = HomeHeroCarouselSelection.pick(
                recent: recent, added: added, rediscovery: rediscovery, seed: seed
            )
            return String(picked[HomeHeroCarouselSelection.initialIndex(count: picked.count)].prefix(2))
        }
        #expect(centered(30, recent: recent) == "r-")
        #expect(centered(31, recent: recent) == "o-")
        #expect(centered(32, recent: recent) == "n-")
        #expect(centered(30, recent: []) == "o-")
    }

    @Test("专辑键:有专辑用专辑,没有专辑按封面,都没有不进候选")
    func albumKeys() {
        #expect(HomeHeroCarouselSelection.albumKey(albumID: "abc", coverRef: "x.jpg") == "abc")
        #expect(HomeHeroCarouselSelection.albumKey(albumID: "", coverRef: "x.jpg") == "cover:x.jpg")
        #expect(HomeHeroCarouselSelection.albumKey(albumID: nil, coverRef: nil) == nil)
    }

    @Test("整库扫描只留近期没放过的专辑,代表曲取轨号最小的那首且与遍历顺序无关")
    func rediscoveryPool() {
        let songs: [(id: String, album: String, track: Int?)] = (0..<200).flatMap { album in
            [
                (id: "a\(album)-t3", album: "album-\(album)", track: 3),
                (id: "a\(album)-t1", album: "album-\(album)", track: 1),
                (id: "a\(album)-none", album: "album-\(album)", track: nil),
            ]
        }
        let played = Set((0..<100).map { "album-\($0)" })
        let forward = pool(songs, played: played, limit: 16)
        let backward = pool(songs.reversed(), played: played, limit: 16)
        #expect(forward == backward)
        #expect(forward.count == 16)
        #expect(forward.allSatisfy { !played.contains($0.albumKey) })
        #expect(forward.allSatisfy { $0.songID.hasSuffix("-t1") })
    }

    @Test("整库扫描的结果等于对全部专辑按种子排名取前若干")
    func rediscoveryPoolMatchesFullRanking() {
        let songs: [(id: String, album: String, track: Int?)] = (0..<500).map {
            (id: "s\($0)", album: "album-\($0 % 250)", track: $0 / 250)
        }
        let picked = pool(songs, limit: 20).map(\.albumKey)
        let expected = HomeHeroCarouselSelection.ranked(
            (0..<250).map { Candidate(songID: "s\($0)", albumKey: "album-\($0)") },
            seed: 20261004
        ).prefix(20).map(\.albumKey)
        #expect(picked == Array(expected))
    }

    @Test("近期放过的专辑哪怕当天排名靠前也不进")
    func playedAlbumsNeverEnter() {
        let songs: [(id: String, album: String, track: Int?)] = (0..<10).map {
            (id: "s\($0)", album: "album-\($0)", track: 1)
        }
        let all = Set((0..<10).map { "album-\($0)" })
        #expect(pool(songs, played: all, limit: 4).isEmpty)
        let picked = pool(songs, played: all.subtracting(["album-7"]), limit: 4)
        #expect(picked.map(\.albumKey) == ["album-7"])
    }
}

@Suite("Home Hero Carousel Seeds")
struct HomeHeroCarouselSeedsTests {
    private final class Draws {
        var values: [UInt64]
        init(_ values: [UInt64]) { self.values = values }
        func next() -> UInt64 { values.removeFirst() }
    }

    @Test("冷启动沿用上次准备好的种子,同时抽好下次的")
    func launchAdoptsPreparedSeed() {
        let draws = Draws([7])
        let seeds = HomeHeroCarouselSeeds(prepared: 42, dayStamp: 20261006, random: draws.next)
        #expect(seeds.current == 42)
        #expect(seeds.next == 7)
        #expect(draws.values.isEmpty)
    }

    @Test("没有准备好的种子就现抽,下次的不会和这次撞上")
    func launchWithoutPreparedSeed() {
        let draws = Draws([5, 5])
        let seeds = HomeHeroCarouselSeeds(prepared: nil, dayStamp: 20261006, random: draws.next)
        #expect(seeds.current == 5)
        #expect(seeds.next != seeds.current)
    }

    @Test("同一天不换;跨了天换成准备好的下一组,再抽新的下次")
    func advancesOnlyAcrossDays() {
        let draws = Draws([7, 9])
        var seeds = HomeHeroCarouselSeeds(prepared: 42, dayStamp: 20261006, random: draws.next)
        let sameDay = seeds.advance(toDay: 20261006, random: draws.next)
        #expect(!sameDay)
        #expect(seeds.current == 42 && seeds.next == 7)
        let nextDay = seeds.advance(toDay: 20261007, random: draws.next)
        #expect(nextDay)
        #expect(seeds.current == 7)
        #expect(seeds.next == 9)
        #expect(seeds.dayStamp == 20261007)
    }
}

@Suite("Home Hero Carousel Loop")
struct HomeHeroCarouselLoopTests {
    private typealias Loop = HomeHeroCarouselLoop

    @Test("轮播槽位数量不随歌曲数量或循环次数增长")
    func slotCount() {
        #expect(Loop.slotCount(itemCount: 0) == 0)
        for count in [1, 3, 7, 48, 500, 5_000] {
            #expect(Loop.slotCount(itemCount: count) == 13)
        }
    }

    @Test("跨越首尾和多圈滑动后仍对应正确歌曲")
    func slotIndexMapping() {
        for count in [1, 3, 48, 5_000] {
            for index in 0..<min(count, 48) {
                for lap in [-1_000, -1, 0, 1, 1_000] {
                    #expect(Loop.index(ofSlot: index + count * lap, itemCount: count) == index)
                }
            }
            #expect(Loop.index(ofSlot: -1, itemCount: count) == count - 1)
            #expect(Loop.index(ofSlot: count, itemCount: count) == 0)
        }
        #expect(Loop.index(ofSlot: 10, itemCount: 0) == 0)
    }
}
