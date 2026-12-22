import Foundation
import Testing
@testable import PrimuseKit

@Suite("Weighted shuffle preference")
struct WeightedShufflePolicyTests {
    @Test("Mapped counts preserve key boundaries and span more than the recent playback window")
    func lifetimeCountLookup() throws {
        let builder = try ShufflePlayCountIndex.Builder()
        try builder.append(["": 1, "a": 2, "aa": 3, "a\u{0}": 4])
        for start in stride(from: 0, to: 5_301, by: 512) {
            let range = start..<min(5_301, start + 512)
            try builder.append(Dictionary(uniqueKeysWithValues: range.map { (String(format: "id-%05d", $0), $0 + 1) }))
        }
        try builder.append(["星": 20, "星云": 500])
        let index = try builder.finish()
        #expect(index[""] == 1)
        #expect(index["a"] == 2)
        #expect(index["aa"] == 3)
        #expect(index["a\u{0}"] == 4)
        #expect(index["id-00000"] == 1)
        #expect(index["id-05300"] == 5_301)
        #expect(index["星云"] == 500)
        #expect(index["星河"] == 0)
        #expect(index["missing"] == 0)
        var seen = 0
        try index.forEachPage { page in
            #expect(page.count <= 512)
            seen += page.count
        }
        #expect(seen == 5_307)
        let empty = try ShufflePlayCountIndex.Builder().finish()
        #expect(empty["any"] == 0)
    }

    /// SplitMix64: 同一个种子每次给出同一串数, 统计性用例因此可复现。
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func candidates(_ plays: [Int], artist: (Int) -> String? = { _ in nil }) -> [ShuffleCandidate] {
        plays.indices.map { ShuffleCandidate(songID: "s\($0)", artistKey: artist($0), serverPlayCount: plays[$0]) }
    }

    private static func meanPosition(of ids: Set<String>, in order: [ShuffleCandidate]) -> Double {
        let positions = order.enumerated().filter { ids.contains($0.element.songID) }.map { Double($0.offset) }
        return positions.reduce(0, +) / Double(max(positions.count, 1))
    }

    @Test("Fully random is exactly the plain shuffle for the same seed")
    func uniformMatchesPlainShuffle() {
        let songs = Self.candidates(Array(repeating: 3, count: 40) + Array(repeating: 0, count: 40))
        var weightedGenerator = SeededGenerator(state: 7)
        var plainGenerator = SeededGenerator(state: 7)
        let weighted = WeightedShufflePolicy.shuffled(
            songs, preference: .uniform, counts: .empty, candidate: { $0 }, using: &weightedGenerator
        )
        let plain = songs.shuffled(using: &plainGenerator)
        #expect(weighted == plain)
    }

    @Test("Every preference keeps each song exactly once")
    func everyPreferenceIsAPermutation() {
        let songs = Self.candidates((0..<120).map { $0 % 7 * 3 }, artist: { "a\($0 % 5)" })
        let counts = ShufflePlayCounts(localCounts: ["s3": 40], countedSongs: songs)
        for preference in ShufflePreference.allCases {
            var generator = SeededGenerator(state: 11)
            let order = WeightedShufflePolicy.shuffled(
                songs, preference: preference, counts: counts, candidate: { $0 }, using: &generator
            )
            #expect(order.count == songs.count)
            #expect(Set(order.map(\.songID)) == Set(songs.map(\.songID)))
        }
    }

    @Test("The same seed gives the same weighted order, another seed a different one")
    func seededOrderIsReproducible() {
        let songs = Self.candidates((0..<60).map { $0 % 4 })
        var first = SeededGenerator(state: 42)
        var second = SeededGenerator(state: 42)
        var other = SeededGenerator(state: 43)
        let a = WeightedShufflePolicy.shuffled(songs, preference: .rareSongs, counts: .empty, candidate: { $0 }, using: &first)
        let b = WeightedShufflePolicy.shuffled(songs, preference: .rareSongs, counts: .empty, candidate: { $0 }, using: &second)
        let c = WeightedShufflePolicy.shuffled(songs, preference: .rareSongs, counts: .empty, candidate: { $0 }, using: &other)
        #expect(a == b)
        #expect(a != c)
    }

    @Test("Zero, negative, NaN and infinite weights do not crash and sort into tiers")
    func degenerateWeights() {
        let weights: [Double] = [0, -3, .nan, .infinity, 1, 2, 0, .infinity, -.infinity, 5]
        var generator = SeededGenerator(state: 3)
        let order = WeightedShufflePolicy.shuffled(Array(weights.indices), weight: { weights[$0] }, using: &generator)
        #expect(order.sorted() == Array(weights.indices))
        // 正无穷的两个在最前, 有限正权重的三个在中间, 0、负数、NaN 在最后。
        #expect(Set(order.prefix(2)) == [3, 7])
        #expect(Set(order.dropFirst(2).prefix(3)) == [4, 5, 9])
        #expect(Set(order.suffix(5)) == [0, 1, 2, 6, 8])
    }

    @Test("Extreme finite weights stay random instead of collapsing to input order")
    func extremeWeightsStayRandom() {
        let tiny = Array(repeating: Double.leastNonzeroMagnitude, count: 30)
        let huge = Array(repeating: Double.greatestFiniteMagnitude, count: 30)
        for weights in [tiny, huge] {
            var orders = Set<[Int]>()
            for seed in UInt64(1)...5 {
                var generator = SeededGenerator(state: seed)
                let order = WeightedShufflePolicy.shuffled(Array(weights.indices), weight: { weights[$0] }, using: &generator)
                #expect(order.sorted() == Array(weights.indices))
                orders.insert(order)
            }
            #expect(orders.count == 5)
            #expect(!orders.contains(Array(weights.indices)))
        }
    }

    @Test("Empty and single-element lists come back unchanged")
    func trivialLists() {
        var generator = SeededGenerator(state: 1)
        #expect(WeightedShufflePolicy.shuffled([Int](), weight: { _ in 1 }, using: &generator).isEmpty)
        #expect(WeightedShufflePolicy.shuffled([9], weight: { _ in .nan }, using: &generator) == [9])
    }

    @Test("Weights are finite, positive and ordered by preference")
    func weightCurve() {
        for preference in ShufflePreference.allCases {
            for plays in [-5, 0, 1, 20, Int.max] {
                let weight = WeightedShufflePolicy.weight(playCount: plays, preference: preference)
                #expect(weight.isFinite && weight > 0)
            }
            #expect(WeightedShufflePolicy.weight(playCount: 0, preference: preference) == 1)
            #expect(WeightedShufflePolicy.weight(playCount: -5, preference: preference) == 1)
        }
        var previous = 1.0
        for plays in [1, 5, 20, 100, 1_000, 10_000, Int.max] {
            let frequent = WeightedShufflePolicy.weight(playCount: plays, preference: .frequentSongs)
            let rare = WeightedShufflePolicy.weight(playCount: plays, preference: .rareSongs)
            #expect(frequent > previous && frequent <= 5)
            #expect(abs(frequent * rare - 1) < 1e-12)
            previous = frequent
        }
        #expect(WeightedShufflePolicy.weight(playCount: 99, preference: .frequentArtists) == 10)
        #expect(WeightedShufflePolicy.weight(playCount: 7, preference: .uniform) == 1)
    }

    @Test("Least-played first puts never-played songs ahead overall")
    func rareSongsFavorUnplayed() {
        let songs = Self.candidates(Array(repeating: 20, count: 50) + Array(repeating: 0, count: 50))
        let unplayed = Set(songs.filter { $0.serverPlayCount == 0 }.map(\.songID))
        var unplayedInFirstHalf = 0
        var meanUnplayed = 0.0
        var meanPlayed = 0.0
        for seed in UInt64(100)..<120 {
            var generator = SeededGenerator(state: seed)
            let order = WeightedShufflePolicy.shuffled(songs, preference: .rareSongs, counts: .empty, candidate: { $0 }, using: &generator)
            unplayedInFirstHalf += order.prefix(50).filter { unplayed.contains($0.songID) }.count
            meanUnplayed += Self.meanPosition(of: unplayed, in: order)
            meanPlayed += Self.meanPosition(of: Set(songs.map(\.songID)).subtracting(unplayed), in: order)
        }
        // 两组各占一半。没听过的歌整体靠前，但听过的歌也应有机会进入前半段。
        #expect((0.60...0.80).contains(Double(unplayedInFirstHalf) / (20 * 50)))
        #expect((meanPlayed - meanUnplayed) / 20 > 16)
    }

    @Test("A favorite moves up on average without always leading the queue")
    func frequentSongsFavorPlayed() {
        let songs = Self.candidates([100] + Array(repeating: 0, count: 99))
        let seeds = UInt64(200)..<328
        var meanPosition = 0.0
        for seed in seeds {
            var generator = SeededGenerator(state: seed)
            let order = WeightedShufflePolicy.shuffled(songs, preference: .frequentSongs, counts: .empty, candidate: { $0 }, using: &generator)
            meanPosition += Double(order.firstIndex { $0.songID == "s0" } ?? 99)
        }
        #expect((10.0...32.0).contains(meanPosition / Double(seeds.count)))
    }

    @Test("Extreme counts favor a small group without making the same songs open every shuffle")
    func openingTracksAcrossRounds() {
        let fixtures: [(ShufflePreference, [Int])] = [
            (.rareSongs, [0, 0, 1, 1] + Array(repeating: 50, count: 96)),
            (.frequentSongs, [500, 1_000, 5_000, 10_000] + Array(repeating: 3, count: 96)),
        ]
        let rounds = 512, openingCount = 10
        for (preference, plays) in fixtures {
            let songs = Self.candidates(plays)
            let indices = Array(songs.indices)
            var hits = Array(repeating: 0, count: songs.count)
            var favoredStarts = 0
            var lookups = 0
            for seed in 1...rounds {
                var generator = SeededGenerator(state: UInt64(seed))
                let order = WeightedShufflePolicy.shuffled(
                    indices, preference: preference, counts: .empty,
                    candidate: { index in
                        lookups += 1
                        return songs[index]
                    },
                    using: &generator
                )
                if order[0] < 4 { favoredStarts += 1 }
                for index in order.prefix(openingCount) { hits[index] += 1 }
            }
            // 均匀时这四首合计占 4% 的位置。偏好应有提升，也要给其他歌曲留出开场机会。
            let share = Double(hits.prefix(4).reduce(0, +)) / Double(rounds * openingCount)
            #expect((0.06...0.16).contains(share))
            #expect(favoredStarts < rounds / 5)
            #expect((hits.max() ?? 0) < rounds * 2 / 5)
            #expect(lookups == songs.count * rounds)
        }
    }

    @Test("Recent playback still cools down even the most extreme song preference")
    func recencyOutweighsLifetimeOutliers() {
        let signals = SmartShuffleSignals(
            recency: SmartShuffleRecency(songLastPlayedAt: ["recent": 900], referenceTimestamp: 1_000),
            isLiked: { $0 == "recent" }
        )
        for preference in [ShufflePreference.frequentSongs, .rareSongs] {
            let frequent = preference == .frequentSongs
            let recent = WeightedShufflePolicy.weight(playCount: frequent ? .max : 1, preference: preference)
                * signals.multiplier(songID: "recent", artistKey: nil, albumID: nil, preference: preference)
            let fresh = WeightedShufflePolicy.weight(playCount: frequent ? 0 : .max, preference: preference)
            #expect(recent < fresh)
        }
    }

    @Test("Artist preferences weigh each song by its artist's total plays")
    func artistPreferencesUseArtistTotals() {
        // 歌手 a 每首都听过几次, b 一首也没有; 两边各 30 首。
        let songs = (0..<60).map {
            ShuffleCandidate(songID: "s\($0)", artistKey: $0 < 30 ? "a" : "b", serverPlayCount: $0 < 30 ? 2 : 0)
        }
        let counts = ShufflePlayCounts(localCounts: [:], countedSongs: songs)
        let artistA = Set((0..<30).map { "s\($0)" })
        var frequentMean = 0.0
        var rareMean = 0.0
        for seed in UInt64(300)..<320 {
            var frequent = SeededGenerator(state: seed)
            var rare = SeededGenerator(state: seed)
            frequentMean += Self.meanPosition(of: artistA, in: WeightedShufflePolicy.shuffled(
                songs, preference: .frequentArtists, counts: counts, candidate: { $0 }, using: &frequent))
            rareMean += Self.meanPosition(of: artistA, in: WeightedShufflePolicy.shuffled(
                songs, preference: .rareArtists, counts: counts, candidate: { $0 }, using: &rare))
        }
        // 完全随机时两组的平均位置都是 29.5。
        #expect(frequentMean / 20 < 22)
        #expect(rareMean / 20 > 37)
    }

    @Test("Song counts take the larger of local and server, artists add songs once")
    func playCounts() {
        let songs = [
            ShuffleCandidate(songID: "x", artistKey: "a", serverPlayCount: 5),
            ShuffleCandidate(songID: "y", artistKey: "a", serverPlayCount: nil),
            ShuffleCandidate(songID: "y", artistKey: "a", serverPlayCount: nil),
            ShuffleCandidate(songID: "z", artistKey: nil, serverPlayCount: -4),
        ]
        let counts = ShufflePlayCounts(localCounts: ["x": 3, "y": 4, "z": 6], countedSongs: songs)
        #expect(counts.songPlayCount(songs[0]) == 5)
        #expect(counts.songPlayCount(songs[1]) == 4)
        #expect(songs[3].serverPlayCount == 0)
        // x 取 5、y 取 4, 重复的 y 只算一次。
        #expect(counts.artistPlayCount(songs[0]) == 9)
        // 认不出歌手的按它自己的次数。
        #expect(counts.artistPlayCount(songs[3]) == 6)
        // 不在累计名单里的歌, 歌手次数至少是它自己的次数。
        let newcomer = ShuffleCandidate(songID: "w", artistKey: "c", serverPlayCount: 8)
        #expect(counts.artistPlayCount(newcomer) == 8)
        // 次数大到相加会溢出时封顶, 不崩。
        let overflowing = ShufflePlayCounts(localCounts: [:], countedSongs: [
            ShuffleCandidate(songID: "p", artistKey: "a", serverPlayCount: .max),
            ShuffleCandidate(songID: "q", artistKey: "a", serverPlayCount: .max),
        ])
        #expect(overflowing.artistPlayCount(newcomer.withArtist("a")) == .max)
    }

    @Test("Placeholder and missing artists are not an artist")
    func artistKeys() {
        var resolver = ShuffleArtistKeyResolver()
        #expect(resolver.artistKey(artistName: "Various Artists", artistID: "va") == nil)
        #expect(resolver.artistKey(artistName: "群星", artistID: "qx") == nil)
        #expect(resolver.artistKey(artistName: "  ", artistID: "blank") == nil)
        #expect(resolver.artistKey(artistName: "Testora", artistID: nil) == nil)
        #expect(resolver.artistKey(artistName: "Testora", artistID: "") == nil)
        #expect(resolver.artistKey(artistName: "Testora", artistID: "testora-id") == "testora-id")
        #expect(resolver.artistKey(artistName: "Testora", artistID: "testora-id") == "testora-id")
    }
}

private extension ShuffleCandidate {
    func withArtist(_ key: String) -> ShuffleCandidate {
        ShuffleCandidate(songID: songID, artistKey: key, serverPlayCount: serverPlayCount)
    }
}
