import Foundation
import Testing
@testable import PrimuseKit

/// 按 id 起播在歌曲模型不在内存里时问目录的那几件事(P1):不排进队列的 id、加权随机的权重、服务器记下播放次数的歌,
/// 与把同一批歌整首解码出来、照装着模型时的算法逐首算的相同 —— 停用的源、删掉的行、不在目录里的 id、重复的 id、
/// 放不了的歌、字符串里带 NUL 的艺人(列里存的是 U+FFFD)、占位署名、极端的播放次数,跨过分段的边界。
@Suite("Catalog queue request answers")
struct LibraryCatalogQueueRequestTests {
    private static func fixture(seed: UInt64) throws -> (temporary: TemporaryCatalog, songs: [Song], asked: [String]) {
        var rng = CatalogTestRandom(seed: seed)
        let songs = (0..<1_950).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: true) }
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs)
        try temporary.catalog.setSourceEnabled(false, sourceID: "src-nas")
        try temporary.catalog.apply(upserts: [], deletingIDs: Array(songs.prefix(7).map(\.id)))
        var asked = songs.map(\.id) + ["no-such-song", "another-missing"] + songs.suffix(60).map(\.id)
        for index in asked.indices.reversed() where index > 0 {
            asked.swapAt(index, rng.int(0...index))
        }
        return (temporary, songs, asked)
    }

    /// 整首解码出来的可见歌(参照)。
    private static func visibleSongs(_ ids: [String], in catalog: LibraryCatalog) throws -> [String: Song] {
        var result: [String: Song] = [:]
        let unique = Array(Set(ids))
        var start = 0
        while start < unique.count {
            let end = min(unique.count, start + LibraryScale.maxMaterializedRows)
            for song in try catalog.songs(ids: Array(unique[start..<end]), scope: .visible) { result[song.id] = song }
            start = end
        }
        return result
    }

    @Test("Exclusions and weights equal the decoded visible songs", arguments: [UInt64(1), 2, 3])
    func answersEqualDecodedSongs(seed: UInt64) throws {
        let (temporary, songs, asked) = try Self.fixture(seed: seed)
        let catalog = temporary.catalog
        let visible = try Self.visibleSongs(asked, in: catalog)
        #expect(!visible.isEmpty)
        #expect(visible.count < Set(asked).count, "some asked ids are hidden or missing")

        for playableOnly in [false, true] {
            let answers = try #require(try catalog.readingOneVersion {
                try $0.queueRequestAnswers(asked, playableOnly: playableOnly, weighting: nil)
            }.value)
            let expected = Set(asked.filter { id in
                guard let song = visible[id] else { return true }
                return playableOnly && !song.isPlayable
            })
            #expect(answers.excludedIDs == expected, "seed \(seed) playableOnly \(playableOnly)")
            #expect(answers.weights.isEmpty)
        }

        // 本机次数给一部分歌(含不可见的、不在目录里的),服务器次数来自歌本身。
        var rng = CatalogTestRandom(seed: seed &+ 100)
        var local: [String: Int] = [:]
        for song in songs where rng.chance(20) { local[song.id] = rng.int(0...40) }
        local["no-such-song"] = 3
        let counted = try catalog.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value
        let counts = ShufflePlayCounts(localCounts: local, countedSongs: counted)
        for preference in ShufflePreference.allCases {
            let weighting = LibraryQueueRequestWeighting(preference: preference, counts: counts)
            let answers = try #require(try catalog.readingOneVersion {
                try $0.queueRequestAnswers(asked, playableOnly: true, weighting: weighting)
            }.value)
            var resolver = ShuffleArtistKeyResolver()
            var mismatches = 0
            for id in Set(asked) where !answers.excludedIDs.contains(id) {
                let song = try #require(visible[id])
                let candidate = ShuffleCandidate(
                    songID: song.id,
                    artistKey: resolver.artistKey(artistName: song.artistName, artistID: song.artistID),
                    serverPlayCount: song.serverPlayCount
                )
                let expected = WeightedShufflePolicy.weight(of: candidate, preference: preference, counts: counts)
                if (answers.weights[id] ?? weighting.defaultWeight) != expected { mismatches += 1 }
            }
            #expect(mismatches == 0, "seed \(seed) \(preference)")
            #expect(answers.weights.keys.allSatisfy { !answers.excludedIDs.contains($0) })
            #expect(answers.weights.values.allSatisfy { $0 != weighting.defaultWeight })
            if preference == .uniform { #expect(answers.weights.isEmpty) }
        }
    }

    @Test("Server-counted songs equal the decoded visible songs in library order", arguments: [UInt64(4), 5])
    func serverCountedSongsEqualDecodedSongs(seed: UInt64) throws {
        let (temporary, _, _) = try Self.fixture(seed: seed)
        let catalog = temporary.catalog
        var expected: [ShuffleCandidate] = []
        var resolver = ShuffleArtistKeyResolver()
        try catalog.forEachSong(.visible) { _, song in
            if let plays = song.serverPlayCount, plays > 0 {
                expected.append(ShuffleCandidate(
                    songID: song.id,
                    artistKey: resolver.artistKey(artistName: song.artistName, artistID: song.artistID),
                    serverPlayCount: song.serverPlayCount
                ))
            }
            return true
        }
        #expect(!expected.isEmpty)
        #expect(try catalog.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value == expected)
    }

    @Test("The window resolves the visible songs by id and a cancelled request gives nil")
    func windowAndCancellation() throws {
        let (temporary, _, asked) = try Self.fixture(seed: 6)
        let catalog = temporary.catalog
        let window = Array(asked.prefix(1_000))
        let fromVersion = try catalog.readingOneVersion { try $0.queueWindowSongs(ids: window) }.value
        let reference = try Self.visibleSongs(window, in: catalog)
        // 夹具里有 NaN 字段,整首比较不成立;比 id、标题和路径。
        #expect(Set(fromVersion.keys) == Set(reference.keys))
        #expect(fromVersion.allSatisfy { id, song in
            reference[id].map { $0.title == song.title && $0.filePath == song.filePath } ?? false
        })
        var calls = 0
        let cancelled = try catalog.readingOneVersion { read in
            try read.queueRequestAnswers(asked, playableOnly: true, weighting: nil) {
                calls += 1
                return calls > 1
            }
        }.value
        #expect(cancelled == nil)
        let empty = try catalog.readingOneVersion { try $0.queueRequestAnswers([], playableOnly: true, weighting: nil) }.value
        #expect(empty == LibraryQueueRequestAnswers())
    }
}
