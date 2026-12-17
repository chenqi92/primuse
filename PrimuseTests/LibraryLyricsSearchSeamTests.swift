import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

private actor DeferredSnapshotGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

@MainActor
final class DeferredLibrarySnapshotWorkTests: XCTestCase {
    @MainActor private final class State {
        var value = 1
        var captures = 0
        var results: [Int] = []
    }

    func testCancelledRecoveryNeverCapturesOrRetainsTheQueuedLibrarySnapshot() async {
        let state = State()
        let gate = DeferredSnapshotGate()
        let previous = Task { await gate.wait() }
        let task = DeferredLibrarySnapshotWork.schedule(after: previous, capture: {
            state.captures += 1
            return state.value
        }, perform: { value in await MainActor.run { state.results.append(value) } })
        task.cancel()
        await gate.release()
        await task.value
        XCTAssertEqual(state.captures, 0)
        XCTAssertTrue(state.results.isEmpty)
    }

    func testRecoveryCapturesTheCurrentStateOnlyAfterEarlierWritesFinish() async {
        let state = State()
        let gate = DeferredSnapshotGate()
        let previous = Task { await gate.wait() }
        let task = DeferredLibrarySnapshotWork.schedule(after: previous, capture: {
            state.captures += 1
            return state.value
        }, perform: { value in await MainActor.run { state.results.append(value) } })
        XCTAssertEqual(state.captures, 0)
        state.value = 2
        await gate.release()
        await task.value
        XCTAssertEqual(state.captures, 1)
        XCTAssertEqual(state.results, [2])
    }
}

/// 歌词缓存通知的记录器。转义闭包不能捕获可变局部变量, 所以用一个主线程
/// 隔离的引用类型收集顺序。`storedGeneration` 是回调发生那一刻偏好存储里的
/// 代际值 —— 代际分配与入链之间一旦插进异步跳转, 它就会跑在 `generation`
/// 前面。
@MainActor
private final class LyricsSearchOrderRecorder {
    struct Event {
        let songID: String
        let fallbackText: String?
        let generation: Int
        let storedGeneration: Int
    }

    private(set) var events: [Event] = []

    func record(songID: String, fallbackText: String?, generation: Int, storedGeneration: Int) {
        events.append(
            Event(
                songID: songID,
                fallbackText: fallbackText,
                generation: generation,
                storedGeneration: storedGeneration
            )
        )
    }
}

/// `.primuseLyricsDidCache` 观察者的排序不变量。
///
/// 代际分配 (`LibrarySearchIndex.persistLibraryChangePending`) 必须和入链
/// (`enqueueLyricsSearchIndexRefresh`) 发生在同一个主线程轮次里。中间只要多
/// 一次异步跳转, 后分配的代际就可能先入链, 让
/// `markIncrementalPreparationCompleted` 的连续性检查永久失败 —— 增量索引再也
/// 无法结账, 每次启动都要重跑全库准备。
@MainActor
final class LibraryLyricsSearchSeamTests: XCTestCase {
    private static let generationKey = "primuse.librarySearchIndex.preparationGeneration.v1"

    func testLyricsRefreshSeparatesSurroundingSongWriteGenerations() async throws {
        let directory = try makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "primuse.tests.songBatch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = LyricsSearchOrderRecorder()
        let library = MusicLibrary(
            storageDirectory: directory,
            searchIndexDefaults: defaults,
            lyricsSearchIndexRefresh: { songID, text, generation in
                recorder.record(songID: songID, fallbackText: text, generation: generation,
                                storedGeneration: defaults.integer(forKey: Self.generationKey))
            }
        )
        var song = Song(id: "batch", title: "Batch", fileFormat: .mp3,
                        filePath: "/batch.mp3", sourceID: "source")
        library.addSongs([song], affectedSourceIDs: ["source"])
        try await library.persistNowAndWait().get()
        let start = defaults.integer(forKey: Self.generationKey)
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        let revision = try catalog.songsContentRevision()
        song = try XCTUnwrap(library.song(id: song.id))
        song.duration = 1
        library.replaceSong(song)
        NotificationCenter.default.post(name: .primuseLyricsDidCache, object: nil,
                                        userInfo: ["songID": song.id, "lyricsText": "new lyrics"])
        song.duration = 2
        library.replaceSong(song)
        XCTAssertEqual(recorder.events.map(\.generation), [start + 2])
        XCTAssertEqual(defaults.integer(forKey: Self.generationKey), start + 3)
        try await library.persistIncrementalNowAndWait().get()
        XCTAssertGreaterThanOrEqual(try catalog.songsContentRevision(), revision + 2)
        XCTAssertEqual(try catalog.song(id: song.id)?.duration, 2)
        try await library.persistNowAndWait().get()
    }


    private func makeStorageDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseLyricsSeamTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func waitForEvents(
        _ recorder: LyricsSearchOrderRecorder,
        count: Int,
        timeout: TimeInterval = 5
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while recorder.events.count < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testLyricsCacheNotificationsEnqueueGenerationsInAllocationOrder() async throws {
        let directory = try makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let suiteName = "primuse.tests.lyricsSeam.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recorder = LyricsSearchOrderRecorder()
        let library = MusicLibrary(
            storageDirectory: directory,
            searchIndexDefaults: defaults,
            lyricsSearchIndexRefresh: { songID, fallbackText, generation in
                recorder.record(
                    songID: songID,
                    fallbackText: fallbackText,
                    generation: generation,
                    storedGeneration: defaults.integer(forKey: Self.generationKey)
                )
            }
        )

        let postedCount = 5
        for index in 0..<postedCount {
            NotificationCenter.default.post(
                name: .primuseLyricsDidCache,
                object: nil,
                userInfo: ["songID": "song-\(index)", "lyricsText": "lyrics-\(index)"]
            )
        }
        await waitForEvents(recorder, count: postedCount)

        XCTAssertEqual(recorder.events.count, postedCount)
        // 严格递增、无跳号、无乱序。
        XCTAssertEqual(recorder.events.map(\.generation), Array(1...postedCount))
        XCTAssertEqual(
            recorder.events.map(\.songID),
            (0..<postedCount).map { "song-\($0)" }
        )
        XCTAssertEqual(
            recorder.events.compactMap(\.fallbackText),
            (0..<postedCount).map { "lyrics-\($0)" }
        )
        // 判别性断言: 分配与入链同轮次时, 回调看到的持久化代际就是自己那一代。
        // 中间插一次 Task hop 会让所有回调都看到最后一代。
        for event in recorder.events {
            XCTAssertEqual(event.storedGeneration, event.generation)
        }
        XCTAssertEqual(defaults.integer(forKey: Self.generationKey), postedCount)
        XCTAssertTrue(
            LibrarySearchIndex.hasPendingPreparation(defaults: defaults),
            "A cached lyrics batch must leave the search index marked pending"
        )
        withExtendedLifetime(library) {}
    }

    func testPostsWithoutASongIDAllocateNoGeneration() async throws {
        let directory = try makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let suiteName = "primuse.tests.lyricsSeam.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recorder = LyricsSearchOrderRecorder()
        let library = MusicLibrary(
            storageDirectory: directory,
            searchIndexDefaults: defaults,
            lyricsSearchIndexRefresh: { songID, fallbackText, generation in
                recorder.record(
                    songID: songID,
                    fallbackText: fallbackText,
                    generation: generation,
                    storedGeneration: defaults.integer(forKey: Self.generationKey)
                )
            }
        )

        NotificationCenter.default.post(
            name: .primuseLyricsDidCache,
            object: nil,
            userInfo: ["lyricsText": "orphan"]
        )
        NotificationCenter.default.post(
            name: .primuseLyricsDidCache,
            object: nil,
            userInfo: ["songID": "song-0", "lyricsText": "lyrics-0"]
        )
        await waitForEvents(recorder, count: 1)

        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(recorder.events.first?.songID, "song-0")
        // 没有 songID 的投递直接返回, 不得消耗一个代际。
        XCTAssertEqual(recorder.events.first?.generation, 1)
        XCTAssertEqual(defaults.integer(forKey: Self.generationKey), 1)
        withExtendedLifetime(library) {}
    }
}

@MainActor
final class LibrarySearchProjectionSnapshotTests: XCTestCase {
    func testShortSongTitleSurvivesAlbumMatchesBeyondTheCandidateLimit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var songs = (0..<250).map { i in
            Song(id: "album-\(i)", title: "曲目 \(i)", albumTitle: "路过纸船",
                 fileFormat: .m4a, filePath: "/\(i).m4a", sourceID: "local")
        }
        songs += [
            Song(id: "partial", title: "01 纸船夜航", fileFormat: .m4a, filePath: "/p.m4a", sourceID: "local"),
            Song(id: "exact", title: "纸船", artistName: "王样例", fileFormat: .m4a, filePath: "/e.m4a", sourceID: "local")
        ]
        let index = LibrarySearchIndex(storageDirectory: directory)
        let indexed = await index.search(query: "纸船", songs: songs, albums: [], metadataRevisionKey: "fixture")
        let hits = try XCTUnwrap(indexed).output.songResults
        XCTAssertEqual(hits.count, 120)
        XCTAssertEqual(hits.prefix(2).map(\.id), ["exact", "partial"])
        XCTAssertTrue(hits.allSatisfy { $0.matchKind == .metadata })

        let scoped = LibrarySearchWorker.compute(query: "纸船", songs: songs, albums: [], cache: .init(),
                                                 songLimit: 2)
        XCTAssertEqual(scoped.songResults.map(\.id), ["exact", "partial"])
    }

    func testSingleCharacterExactTitleOutranksEarlierPartialTitlesAndHonorsExclusions() async throws {
        let titles = ["微光", "追光", "晨光", "流光", "星光", "光", "光"]
        let songs = titles.enumerated().map { i, title in
            Song(id: String(i), title: title, fileFormat: .m4a, filePath: "/\(i).m4a", sourceID: "local")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = LibrarySearchIndex(storageDirectory: directory)
        let result = await index.search(query: "光", snapshot: LibrarySearchSongSnapshot(songs), albums: [],
                                        metadataRevisionKey: "fixture", excluding: ["5"], songLimit: 2)
        XCTAssertEqual(try XCTUnwrap(result).output.songResults.map(\.id), ["6", "0"])
    }

    func testLimitedFallbackKeepsTheSameRankAndTiesAsFullScopeSearch() {
        let songs = (0..<200).map { i in
            Song(id: String(i), title: i == 199 ? "Match" : "Match title", fileFormat: .flac,
                 filePath: "/\(i)", sourceID: "source")
        }
        func hits(limit: Int) -> [String] {
            LibrarySearchWorker.compute(query: "Match", songs: songs, albums: [], cache: .init(),
                                        includeLyrics: false, excluding: ["0"], songLimit: limit)
                .songResults.map(\.song.id)
        }
        XCTAssertEqual(hits(limit: 7), Array(hits(limit: songs.count).prefix(7)))
        XCTAssertTrue(hits(limit: 0).isEmpty)
    }

    func testSearchReadsOnlyMatchingIDsAndKeepsItsPublishedRowsAcrossEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await exerciseSearchSnapshot(in: directory)
    }

    private func exerciseSearchSnapshot(in directory: URL) async throws {
        let library = MusicLibrary(storageDirectory: directory)
        var songs = (0..<160).map {
            Song(id: "snapshot-\($0)", title: "普通 \($0)", fileFormat: .mp3, filePath: "/\($0)", sourceID: "snapshot")
        }
        songs[120].title = "独有曲目"
        library.addSongs(songs, affectedSourceIDs: ["snapshot"])
        await library.waitForPendingIndex()
        let captured = library.searchSongSnapshot()
        let lookup = try XCTUnwrap(captured.lookup)
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let recorded = LibrarySearchSongSnapshot(captured.songs) { id in
            reads.withLock { $0.append(id) }
            return lookup(id)
        }
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let shortCaptured = try await LibrarySearchCatalogSnapshot.make(
            reader: reader, query: "独", matchKinds: [.metadata], wantsAlbums: false, songLimit: 120, sourceTypes: [:]
        )
        let index = LibrarySearchIndex(storageDirectory: directory.appendingPathComponent("isolated-index"))
        await index.applyChanges(upserts: [songs[120]], deletingIDs: [], generation: 1)
        let matched = await index.search(query: "独有曲目", snapshot: recorded, albums: [], metadataRevisionKey: "same")
        XCTAssertEqual(try XCTUnwrap(matched).output.songResults.map(\.song.id), [songs[120].id])
        XCTAssertEqual(reads.withLock { $0 }, [songs[120].id])
        let excluded = await index.search(query: "独", snapshot: shortCaptured, albums: [], metadataRevisionKey: "same",
                                          excluding: [songs[120].id], matchKinds: [.metadata])
        XCTAssertTrue(try XCTUnwrap(excluded).output.songResults.isEmpty)
        _ = library.deleteSong(songs[120])
        await library.waitForPendingIndex()
        let retainedShort = await index.search(query: "独", snapshot: shortCaptured, albums: [], metadataRevisionKey: "same",
                                               matchKinds: [.metadata])
        XCTAssertEqual(try XCTUnwrap(retainedShort).output.songResults.map(\.song.id), [songs[120].id])
        let current = await index.search(query: "独有曲目", snapshot: library.searchSongSnapshot(), albums: [],
                                         metadataRevisionKey: "same")
        XCTAssertTrue(try XCTUnwrap(current).output.songResults.isEmpty)
        guard case .success = await library.persistNowAndWait() else {
            await library.stopCatalogMirror()
            return XCTFail("Fixture failed to persist")
        }
        await library.stopCatalogMirror()
    }

    func testReorderedOrFilteredSnapshotNeverReusesStaleSongOffsets() async throws {
        let first = Song(id: "projection-a", title: "歌曲甲", fileFormat: .mp3, filePath: "/a.mp3", sourceID: "projection")
        let second = Song(id: "projection-b", title: "歌曲乙", fileFormat: .mp3, filePath: "/b.mp3", sourceID: "projection")
        let initial = [first, second]
        let result = await LibrarySearchIndex.shared.search(query: "歌", songs: initial, albums: [],
            metadataRevisionKey: "same", matchKinds: [.metadata])
        XCTAssertEqual(Set(try XCTUnwrap(result).output.songResults.map(\.song.id)), [first.id, second.id])
        var hiddenMatch = first
        hiddenMatch.title = "无匹配"
        let reordered = [second, hiddenMatch]
        let changed = await LibrarySearchIndex.shared.search(query: "歌", songs: reordered, albums: [],
            metadataRevisionKey: "same", matchKinds: [.metadata])
        XCTAssertEqual(try XCTUnwrap(changed).output.songResults.map(\.song.id), [second.id])
        let filtered = await LibrarySearchIndex.shared.search(query: "歌", songs: [hiddenMatch], albums: [],
            metadataRevisionKey: "same", matchKinds: [.metadata])
        XCTAssertTrue(try XCTUnwrap(filtered).output.songResults.isEmpty)
    }
}

@MainActor
final class LibrarySearchPathCacheTests: XCTestCase {
    func testServerPathMatchesUpdatesAndHidesLegacyID() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = LibrarySearchIndex(storageDirectory: directory)
        let types: [String: MusicSourceType] = ["server": .navidrome, "files": .smb]
        var track = Song(id: "track", title: "Song", fileFormat: .flac,
                         filePath: "/songs/remote-42.flac", sourceID: "server")
        let local = Song(id: "file", title: "Song", fileFormat: .flac,
                         filePath: track.filePath, sourceID: "files")

        func matches(_ query: String) async throws -> Set<String> {
            let snapshot = LibrarySearchSongSnapshot([track, local], sourceTypes: types)
            let result = await index.search(query: query, snapshot: snapshot, albums: [],
                                            metadataRevisionKey: "paths", matchKinds: [.path])
            return Set(try XCTUnwrap(result).output.songResults.map(\.song.id))
        }
        // An older index treated both copies of this string as filesystem paths.
        await index.applyChanges(upserts: [track, local], deletingIDs: [], generation: 1)
        let legacy = try await matches("remote-42")
        XCTAssertEqual(legacy, [local.id])
        track.serverFilePath = "唱片/Disc One/01 #7.flac"
        await index.applyChanges(upserts: [track], deletingIDs: [], generation: 2, sourceTypes: types)
        for query in ["唱", "#", "#7", "Disc One"] {
            let hit = try await matches(query)
            XCTAssertEqual(hit, [track.id])
            let scoped = LibrarySearchWorker.compute(query: query, songs: [track, local], albums: [],
                cache: LibrarySearchCache(), sourceTypes: types, includeLyrics: false, matchKinds: [.path])
            XCTAssertEqual(scoped.songResults.map(\.song.id), [track.id])
        }
        track.serverFilePath = "改名/Archive.flac"
        await index.applyChanges(upserts: [track], deletingIDs: [], generation: 3, sourceTypes: types)
        let old = try await matches("Disc One")
        let renamed = try await matches("Archive")
        XCTAssertTrue(old.isEmpty)
        XCTAssertEqual(renamed, [track.id])
        track.serverFilePath = nil
        await index.applyChanges(upserts: [track], deletingIDs: [], generation: 4, sourceTypes: types)
        let removed = try await matches("改")
        let hidden = try await matches("remote-42")
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(hidden, [local.id])
        XCTAssertEqual(track.filePath, "/songs/remote-42.flac")
    }

    func testIncrementalWriteLeavesReportedPathIndexMigrationPending() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldRow = Song(id: "old", title: "Track", fileFormat: .flac, filePath: "/songs/abc.flac",
                          sourceID: "server", serverFilePath: "Records/Archive.flac")
        let other = Song(id: "other", title: "Another", fileFormat: .mp3, filePath: "elsewhere.mp3", sourceID: "local")
        let types: [String: MusicSourceType] = ["server": .navidrome, "local": .local]

        // Finish a generation before the next database applies its path migration.
        let previous = LibrarySearchIndex(storageDirectory: directory.appendingPathComponent("previous"))
        await previous.prepare(songs: [], generation: LibrarySearchIndex.persistLibraryChangePending())
        let index = LibrarySearchIndex(storageDirectory: directory.appendingPathComponent("migrated"))
        let generation = LibrarySearchIndex.persistLibraryChangePending()
        await index.applyChanges(upserts: [other], deletingIDs: [], generation: generation, sourceTypes: types)
        XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation)
        await index.prepare(songs: [oldRow, other], generation: generation, sourceTypes: types)

        let result = await index.search(query: "Archive", snapshot: LibrarySearchSongSnapshot([oldRow, other], sourceTypes: types),
                                        albums: [], metadataRevisionKey: "after-migration", matchKinds: [.path])
        XCTAssertEqual(try XCTUnwrap(result).output.songResults.map(\.song.id), [oldRow.id])
    }

    func testRenameDeletionAndSameIDReplacementCannotReuseOldPaths() async throws {
        var song = Song(id: "path-cache", title: "Title", fileFormat: .mp3, filePath: "/旧目录/track.mp3", sourceID: "source-a")
        func matches(_ query: String, _ songs: [Song]) async throws -> [String] {
            let result = await LibrarySearchIndex.shared.search(query: query, songs: songs, albums: [], metadataRevisionKey: "same", matchKinds: [.path])
            return try XCTUnwrap(result).output.songResults.map(\.song.id)
        }
        let first = try await matches("旧", [song])
        XCTAssertEqual(first, [song.id])
        song.filePath = "/新目录/track.mp3"
        song.sourceID = "source-b"
        let stale = try await matches("旧", [song])
        let renamed = try await matches("新", [song])
        XCTAssertTrue(stale.isEmpty)
        XCTAssertEqual(renamed, [song.id])
        let deleted = try await matches("新", [])
        XCTAssertTrue(deleted.isEmpty)
        song.filePath = "/另一个/track.mp3"
        let replaced = try await matches("新", [song])
        XCTAssertTrue(replaced.isEmpty)
    }

    func testRepeatedShortQueriesAcrossLargeLibraryKeepCorrectResults() async throws {
        let songs = (0..<32_032).map { Song(id: "path-scale-\($0)", title: "Title", fileFormat: .m4a,
            filePath: "/音乐/艺人\($0 / 50)/专辑/track\($0).m4a", sourceID: "path-scale") }
        var times: [TimeInterval] = []
        for query in ["无", "没", "无", "没"] {
            let start = Date()
            let result = await LibrarySearchIndex.shared.search(query: query, songs: songs, albums: [], metadataRevisionKey: "large", matchKinds: [.path])
            times.append(Date().timeIntervalSince(start))
            XCTAssertTrue(try XCTUnwrap(result).output.songResults.isEmpty)
        }
        print("SEARCH_PATH_32032 seconds=\(times)")
    }

    func testLazyDatabaseOpenSkipsCreationDuringTrimAndClearsStaleCollectionRowsOnDemand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("library-search.sqlite").path

        let index = LibrarySearchIndex(storageDirectory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbPath), "init must not synchronously open SQLite")

        await index.releaseReadCaches()
        await index.applyChanges(upserts: [], deletingIDs: [], generation: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbPath), "memory trim or empty delta must not create SQLite")

        let firstIndex = await index.makeCollectionSearchIndex()
        let writerIndex = try XCTUnwrap(firstIndex)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbPath))
        let seeded = await writerIndex.search(
            query: "moon",
            albums: [Album(id: "a1", title: "Moonlight")],
            artists: [Artist(id: "r1", name: "Moon Band")]
        )
        XCTAssertEqual(seeded.albums.map(\.id), ["a1"])
        let hadRows = try await index.hasStoredCollectionSearchRows()
        XCTAssertTrue(hadRows)

        let relaunched = LibrarySearchIndex(storageDirectory: directory)
        let secondIndex = await relaunched.makeCollectionSearchIndex()
        _ = try XCTUnwrap(secondIndex)
        let clearedRows = try await relaunched.hasStoredCollectionSearchRows()
        XCTAssertFalse(clearedRows)

        let catalogIndex = LibraryCatalogSearchIndex(usesSharedSearchDatabase: true)
        let initialPreparations = await catalogIndex.preparationCount
        XCTAssertEqual(initialPreparations, 0)
        let output = await catalogIndex.search(
            query: "qlx",
            albums: [Album(id: "jay", title: "七里香")],
            artists: [Artist(id: "ar", name: "周杰伦")],
            includePinyin: true
        )
        XCTAssertEqual(output.albums.map(\.id), ["jay"])
        let finalPreparations = await catalogIndex.preparationCount
        XCTAssertEqual(finalPreparations, 2)
    }
}
