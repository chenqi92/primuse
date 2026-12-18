import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 按 id 起播在歌曲模型不在内存里时问目录的那几件事(P1):不排进队列的 id、加权随机的权重、服务器记下播放次数的歌,
/// 与把同一批歌整首解码出来、照装着模型时的算法逐首算的相同 —— 停用的源、删掉的行、不在目录里的 id、重复的 id、
/// 放不了的歌、字符串里带 NUL 的艺人(列里存的是 U+FFFD)、占位署名、极端的播放次数,跨过分段的边界。
@Suite("Catalog queue request answers")
struct LibraryCatalogQueueRequestTests {
    @Test("Lifetime artist weighting counts visible tracks once and applies new plays over the server floor")
    func lifetimeArtistExcess() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = (0..<4).map { i -> Song in
            var song = Song(id: "song-\(i)", title: "Track \(i)", artistName: "Solace",
                            fileFormat: .flac, filePath: "/\(i).flac", sourceID: i == 3 ? "hidden" : "visible")
            song.artistID = "artist"
            song.serverPlayCount = [5, 3, 0, 20][i]
            return song
        }
        try catalog.apply(upserts: songs)
        try catalog.setSourceEnabled(false, sourceID: "hidden")
        let server = try catalog.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value
        let builder = try ShufflePlayCountIndex.Builder()
        try builder.append(["song-0": 2, "song-1": 8, "song-2": 12, "song-3": 100, "missing": 99])
        let index = try builder.finish()
        let excess = try catalog.shuffleLocalArtistExcess(index)
        let artist = try #require(server.first?.artistKey)
        let third = ShuffleCandidate(songID: "song-2", artistKey: artist, serverPlayCount: 0)
        let initial = ShufflePlayCounts(localCounts: [:], countedSongs: server, songIndex: index, artistExcess: excess)
        #expect(initial.songPlayCount(third) == 12)
        #expect(initial.artistPlayCount(third) == 25)
        let updated = ShufflePlayCounts(localCounts: ["song-0": 4, "song-1": 9, "song-2": 14],
                                        countedSongs: server + [third], songIndex: index, artistExcess: excess)
        #expect(updated.songPlayCount(third) == 14)
        #expect(updated.artistPlayCount(third) == 28)
    }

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

    @Test("Smart shuffle signals and oversized album counts equal decoded visible songs")
    func smartSignalsEqualDecodedSongs() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var songs: [Song] = []
        // One oversized 20-track album (> 12) + two small 5-track albums.
        for i in 0..<20 {
            var song = Song(
                id: "ost-\(i)", title: "OST \(i)", albumID: nil, artistID: "artist-ost",
                albumTitle: "Grand OST", artistName: "Composer", trackNumber: i + 1,
                duration: 180, fileFormat: .flac, filePath: "/ost/\(i).flac", sourceID: "src-local"
            )
            song.serverPlayCount = i.isMultiple(of: 4) ? 10 : nil
            songs.append(song)
        }
        for album in 0..<2 {
            for i in 0..<5 {
                songs.append(Song(
                    id: "small-\(album)-\(i)", title: "Small \(album)-\(i)", albumID: nil, artistID: "artist-\(album)",
                    albumTitle: "Studio \(album)", artistName: "Band \(album)", trackNumber: i + 1,
                    duration: 180, fileFormat: .flac, filePath: "/small/\(album)/\(i).flac", sourceID: "src-local"
                ))
            }
        }
        // Populate derived artistID & albumID using LibraryGroupingReference just as MusicLibrary indexing does.
        for idx in songs.indices {
            LibraryGroupingReference.fillDerivedIDs(&songs[idx], unknownArtist: "Unknown Artist")
        }
        try catalog.apply(upserts: songs)

        let oversized = try catalog.readingOneVersion { try $0.oversizedAlbumTrackCounts() }.value
        let ostAlbumID = try #require(songs.first?.albumID)
        let ostArtistID = try #require(songs.first?.artistID)
        let small0ArtistID = try #require(songs[20].artistID)
        #expect(oversized == [ostAlbumID: 20])

        let now: TimeInterval = 1_750_000_000
        let recency = SmartShuffleRecency(
            events: [
                ("ost-0", ostArtistID, now - 1800),
                ("small-0-1", small0ArtistID, now - 40_000),
            ],
            referenceTimestamp: now
        )
        let likedSet: Set<String> = ["small-1-0", "ost-2"]
        let smartSignals = SmartShuffleSignals(
            recency: recency,
            isLiked: { likedSet.contains($0) },
            oversizedAlbumTrackCounts: oversized
        )
        let counted = try catalog.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value
        let counts = ShufflePlayCounts(localCounts: ["small-0-0": 6], countedSongs: counted)
        let asked = songs.map(\.id)
        let visible = try Self.visibleSongs(asked, in: catalog)

        // Batch artist metadata lookup resolves artistName + artistID without materializing full Songs.
        let artistMeta = try catalog.readingOneVersion { try $0.shuffleArtistMetadata(forIDs: ["ost-0", "small-0-1", "missing"]) }.value
        #expect(artistMeta.count == 2)
        #expect(artistMeta["ost-0"]?.artistID == ostArtistID)
        #expect(artistMeta["small-0-1"]?.artistID == small0ArtistID)

        for preference in ShufflePreference.allCases {
            let weighting = LibraryQueueRequestWeighting(
                preference: preference, counts: counts, smartSignals: smartSignals
            )
            let answers = try #require(try catalog.readingOneVersion {
                try $0.queueRequestAnswers(asked, playableOnly: true, weighting: weighting)
            }.value)
            var resolver = ShuffleArtistKeyResolver()
            for id in asked {
                let song = try #require(visible[id])
                let candidate = ShuffleCandidate(
                    songID: song.id,
                    artistKey: resolver.artistKey(artistName: song.artistName, artistID: song.artistID),
                    serverPlayCount: song.serverPlayCount
                )
                let base = WeightedShufflePolicy.weight(of: candidate, preference: preference, counts: counts)
                let factor = smartSignals.multiplier(
                    songID: song.id,
                    artistKey: candidate.artistKey,
                    albumID: song.albumID,
                    preference: preference
                )
                let expected = base * factor
                let actual = answers.weights[id] ?? weighting.defaultWeight
                #expect(abs(actual - expected) < 1e-12, "preference \(preference) song \(id)")
            }
            #expect(answers.weights.values.allSatisfy { $0 != weighting.defaultWeight })
            if preference == .uniform {
                #expect(answers.weights.isEmpty, "uniform shuffle must stay unweighted")
            } else {
                #expect(!answers.weights.isEmpty, "smart signals must adjust weights under \(preference)")
            }
        }
    }

    private final class CapturedStatements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []

        func append(_ sql: String) { lock.withLock { seen.append(sql) } }
        var all: [String] { lock.withLock { seen } }
    }

    @Test("Batch artist metadata and smart queue-request lookups with >= 3 ids search the id index, not a kind index")
    func shuffleArtistMetadataAndSmartQueueRequestUseIDIndex() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 93, count: 60)
        let ids = Array(fixture.songs.prefix(12).map(\.id))
        #expect(ids.count >= 3)

        let statements = CapturedStatements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }

        let traced = try LibraryCatalog(path: fixture.temporary.path)
        defer { traced.close() }

        let smartSignals = SmartShuffleSignals(
            recency: .empty,
            isLiked: { $0 == ids.first },
            oversizedAlbumTrackCounts: [:]
        )
        let weighting = LibraryQueueRequestWeighting(
            preference: .frequentSongs,
            counts: ShufflePlayCounts(localCounts: [:], countedSongs: []),
            smartSignals: smartSignals
        )
        _ = try traced.readingOneVersion { version in
            _ = try version.shuffleArtistMetadata(forIDs: ids)
            _ = try version.queueRequestAnswers(ids, playableOnly: true, weighting: weighting)
        }

        let byID = Set(statements.all.filter { $0.contains("s.id IN (") })
        let artistMetadataSQL = byID.filter {
            $0.contains("SELECT s.id, s.artistName, s.artistID")
        }
        let smartQueueSQL = byID.filter {
            $0.contains("SELECT s.id, s.flags") && $0.contains("s.albumID")
        }
        #expect(!artistMetadataSQL.isEmpty, "shuffleArtistMetadata(forIDs:) emitted a by-id query")
        #expect(!smartQueueSQL.isEmpty, "queueRequestAnswers with smartSignals emitted a by-id query")

        let expectedScopeSQL = try traced.pool.read { db in
            try LibrarySongScope.visible.whereClause(in: db, filterOnly: true).sql
        }

        for sql in artistMetadataSQL.union(smartQueueSQL) {
            #expect(
                sql.contains(expectedScopeSQL),
                "by-id query must use filterOnly: true scope clause: \(sql)"
            )
            let placeholders = sql.filter { $0 == "?" }.count
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { row -> String in
                    row["detail"]
                }
            }
            let description = plan.joined(separator: " | ")
            #expect(!plan.contains { $0 == "SCAN s" || $0.hasPrefix("SCAN s ") }, "scans the song table: \(description)")
            #expect(
                !plan.contains { $0.hasPrefix("SEARCH s ") && $0.contains("(kind=?") },
                "a kind-led index drives the lookup: \(description)"
            )
            #expect(
                plan.contains { $0.contains("song_id") || $0.contains("sqlite_autoindex_song") },
                "expected id index search plan, got: \(description)"
            )
        }
    }

    @Test("serverCountedShuffleCandidates uses partial index song_serverPlayCount instead of scanning song")
    func serverCountedShuffleCandidatesUsesPartialIndex() throws {
        let (temporary, _, _) = try Self.fixture(seed: 972)
        let catalog = temporary.catalog

        let statements = CapturedStatements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }

        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }
        let expected = try traced.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value
        #expect(!expected.isEmpty)

        let query = try #require(statements.all.first { $0.contains("s.serverPlayCount > 0") })
        let placeholders = query.filter { $0 == "?" }.count
        let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
        let plan = try traced.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(query)", arguments: arguments)
                .map { $0["detail"] as String }
        }
        let description = plan.joined(separator: " | ")
        #expect(
            plan.contains { $0.contains("USING INDEX \(LibraryCatalogSchema.serverPlayCountIndexName)") },
            "expected song_serverPlayCount partial index, got: \(description)"
        )
        #expect(!plan.contains { $0 == "SCAN s" || ($0.hasPrefix("SCAN s ") && !$0.contains("USING INDEX")) },
                "full table scan: \(description)")

        try catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX \(LibraryCatalogSchema.serverPlayCountIndexName)")
            try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.sortIndexesPending, in: db)
        }
        traced.close()
        let reopened = try LibraryCatalog(path: temporary.path)
        defer { reopened.close() }
        #expect(try reopened.hasPendingSortIndexes())
        var built: [String] = []
        #expect(try reopened.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built == [LibraryCatalogSchema.serverPlayCountIndexName])
        let afterRebuild = try reopened.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value
        #expect(afterRebuild == expected)
    }
}
