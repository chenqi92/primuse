import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// T1:歌曲页在曲库目录上排出的列表,键完全相等的几首(同一位艺人、同一格式、同一年、同一时刻加入、同一时长、
/// 同一张专辑的同一轨同名、同名文件……)与内存路径一样按 id 排 —— 模型在内存里、真放掉、从没装过三种状态下,
/// 每种排序两个方向、带查找词、单个源,都是同样的 id、同样的先后;「全部播放」与点歌经 P1 的排队装上同一窗,
/// 多选的顺序与「定位」的位置也一样。放掉、没装过时不装模型、不读整库数组。
@MainActor
final class SongsPageTieOrderTests: LibraryReleasedTwinTestCase {
    /// 一百多首音乐,写入顺序与 id 的先后无关(id 是写入序号的一个排列):几位艺人各占一大组(含全角写法的同名艺人),
    /// 两种格式,三个年份与缺年份的,十首同一时刻加入,三种时长,一张专辑里六首同碟同轨同名,同名文件在不同目录。
    static func tieFixture(_ prefix: String) -> [Song] {
        let artists = ["Kai", "Ｋａｉ", "Lumi", "Mo", ""]
        let count = 120
        return (0..<count).map { n in
            var song = Song(
                id: String(format: "\(prefix)-t%03d", (n * 37) % count),
                title: n % 9 == 0 ? "Intro" : (n % 11 == 0 ? "intro" : "Song \(n)"),
                albumID: n % 10 == 3 ? "\(prefix)-twin" : "\(prefix)-album-\(n % 6)",
                albumTitle: n % 10 == 3 ? "Twin Album" : "Album \(n % 6)",
                artistName: artists[n % artists.count],
                trackNumber: n % 10 == 3 ? 1 : n / 6 + 1,
                discNumber: 1,
                duration: [120.0, 180.0, 240.0][n % 3],
                fileFormat: n % 4 == 0 ? .mp3 : .flac,
                filePath: n % 7 == 0 ? "/Music/Dir \(n)/01 Intro.flac" : "/Music/Album \(n % 6)/\(n).flac",
                sourceID: n % 8 == 5 ? Self.sourceB : Self.sourceA,
                year: [1999, 2005, nil, 2005][n % 4]
            )
            if n % 10 == 3 { song.title = "Same" }
            song.dateAdded = Date(timeIntervalSince1970: n % 12 == 0 ? 1_700_400_000 : 1_700_400_000 + Double(n))
            return song
        }
    }

    /// 歌曲页在 iOS 上给得出的排序(「已下载」等离线状态补全才给,另判)。iOS 的内存排序值是空的。
    static var orders: [LibrarySongSortOrder] {
        LibrarySongSortOrder.allCases.filter { SongListCatalogPolicy.supports($0) }
    }

    struct PageAnswer: Equatable {
        var ids: [String]
        var sections: [SongListSectionIndexEntry]
        var selection: [String]?
        var positions: [Int?]
    }

    /// 页面在目录上给的列表(与 `SongListView` 同样的键):id、分节、多选的 id、几首歌的「定位」位置。
    func catalogPage(
        _ library: MusicLibrary, order: LibrarySongSortOrder, scope: LibrarySongScope, find: String? = nil, locating: [String]
    ) async throws -> PageAnswer {
        let host = try XCTUnwrap(library.catalogHost)
        let list = SongListCatalogList()
        defer { list.reset() }
        var key = SongListCatalogList.Key(order: order, scope: scope, baseScope: scope, find: find.flatMap(LibraryFindPolicy.query))
        if order.criterion == .playCount { key.playCounts = LibrarySongPlayCounts(revision: nil, counts: [:]) }
        let ready = await list.prepare(key: key, host: host)
        XCTAssertTrue(ready, "\(order.rawValue) find=\(find ?? "-")")
        let ordered = await list.orderedSongIDs()
        let ids = try XCTUnwrap(ordered)
        list.setWantsSelectionIDs(true)
        let deadline = ContinuousClock.now + .seconds(10)
        while list.selectionIDs == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        var positions: [Int?] = []
        for id in locating { positions.append(await list.position(of: id)) }
        return PageAnswer(ids: ids, sections: list.sections, selection: list.selectionIDs, positions: positions)
    }

    /// 内存路径(模型在内存里、目录不可读时页面走的那条路)给的同一页。
    static func inMemoryPage(
        _ songs: [Song], order: LibrarySongSortOrder, find: String? = nil, locating: [String]
    ) -> PageAnswer {
        let snapshot = SongListSnapshotBuilder.build(songs: songs, order: order, sortValues: .empty)
        guard let query = find.flatMap(LibraryFindPolicy.query) else {
            let ids = snapshot.orderedSongIDs
            return PageAnswer(ids: ids, sections: snapshot.sectionIndexEntries, selection: ids,
                              positions: locating.map { ids.firstIndex(of: $0) })
        }
        let byID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        let ids = snapshot.orderedSongIDs.filter { byID[$0].map { LibraryFindPolicy.matches(query, song: $0) } ?? false }
        return PageAnswer(ids: ids, sections: [], selection: ids, positions: locating.map { ids.firstIndex(of: $0) })
    }

    struct Case {
        let name: String
        let order: LibrarySongSortOrder
        let scope: LibrarySongScope
        var find: String?
    }

    static func cases() -> [Case] {
        var cases = orders.map { Case(name: $0.rawValue, order: $0, scope: .visibleMusic) }
        for order in [LibrarySongSortOrder.artist, .artistDescending, .album, .yearDescending, .formatDescending] {
            cases.append(Case(name: "\(order.rawValue) find kai", order: order, scope: .visibleMusic, find: "kai"))
        }
        let source = LibrarySongScope(kinds: [.music, .collectionOnly], sourceID: sourceA)
        for order in [LibrarySongSortOrder.artist, .titleDescending, .dateAdded, .duration, .source] {
            cases.append(Case(name: "\(order.rawValue) one source", order: order, scope: source))
        }
        return cases
    }

    /// 每个情形在目录上的页面答案。
    func pages(_ library: MusicLibrary, prefix: String) async throws -> [String: PageAnswer] {
        let locating = ["\(prefix)-t000", "\(prefix)-t037", "\(prefix)-t074", "\(prefix)-t111"]
        var result: [String: PageAnswer] = [:]
        for item in Self.cases() {
            result[item.name] = try await catalogPage(library, order: item.order, scope: item.scope, find: item.find, locating: locating)
        }
        return result
    }

    static func references(_ music: [Song], prefix: String) -> [String: PageAnswer] {
        let locating = ["\(prefix)-t000", "\(prefix)-t037", "\(prefix)-t074", "\(prefix)-t111"]
        var result: [String: PageAnswer] = [:]
        for item in cases() {
            let songs = item.scope.sourceID.map { source in music.filter { $0.sourceID == source } } ?? music
            result[item.name] = inMemoryPage(songs, order: item.order, find: item.find, locating: locating)
        }
        return result
    }

    func assertSamePages(
        _ actual: [String: PageAnswer], _ expected: [String: PageAnswer], _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(Set(actual.keys), Set(expected.keys), step, file: file, line: line)
        for (name, wanted) in expected.sorted(by: { $0.key < $1.key }) {
            guard let got = actual[name] else { continue }
            if got.ids != wanted.ids {
                let at = zip(got.ids, wanted.ids).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1
                XCTFail("\(step) \(name): ids differ at \(at) (\(got.ids.count)/\(wanted.ids.count))", file: file, line: line)
            }
            XCTAssertEqual(got.sections, wanted.sections, "\(step) \(name): sections", file: file, line: line)
            XCTAssertEqual(got.selection, wanted.selection, "\(step) \(name): selection order", file: file, line: line)
            XCTAssertEqual(got.positions, wanted.positions, "\(step) \(name): locate", file: file, line: line)
        }
    }

    func makePlayer(_ library: MusicLibrary, _ name: String) throws -> AudioPlayerService {
        let suite = "t1-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let sessionDirectory = directory.appendingPathComponent("\(name)-player", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        let musicMemory = MusicSessionMemoryStore(defaults: defaults, url: sessionDirectory.appendingPathComponent("music-memory.json"))
        addTeardownBlock { @MainActor in await musicMemory.waitForPendingPersistence() }
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: sessionDirectory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: musicMemory,
            queueBookmarkStore: QueueBookmarkStore(directory: sessionDirectory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in XCTFail("T1 tests must not start audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .off
        return player
    }

    /// 「全部播放」与点中一组并列中间的那首:经 P1 的排队装上的一窗(id 与选中的位置)。
    func queues(_ player: AudioPlayerService, pageIDs: [String], tapping id: String) async -> [String] {
        var result: [String] = []
        let requests: [(Int, LargeQueueRequestOrder, Bool)] = [
            (0, .asGiven, true), (pageIDs.firstIndex(of: id) ?? 0, .rotatedToStart, false),
        ]
        for (start, order, playableOnly) in requests {
            guard case .prepared(let prepared, _, _) = await player.prepareQueue(
                ids: pageIDs, startingAt: start, order: order, playableOnly: playableOnly
            ) else {
                result.append("nothing")
                continue
            }
            result.append("\(prepared.selectedIndex):" + prepared.items.map(\.id).joined(separator: ","))
        }
        return result
    }

    func testEveryOrderListsTiedSongsLikeTheInMemorySortAfterARealRelease() async throws {
        let prefix = "t1r"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.tieFixture(prefix))
        await assertShadowMatches(library, "fixture")
        let expected = Self.references(library.musicSongs, prefix: prefix)

        // 模型在内存里:目录可读时页面本来就走目录这一份。
        let loaded = try await pages(library, prefix: prefix)
        assertSamePages(loaded, expected, "loaded")
        let byArtist = try XCTUnwrap(loaded[LibrarySongSortOrder.artistDescending.rawValue]?.ids)
        let player = try makePlayer(library, "\(prefix)-loaded")
        let loadedQueues = await queues(player, pageIDs: byArtist, tapping: "\(prefix)-t074")
        let referenceQueues = await queues(
            player, pageIDs: try XCTUnwrap(expected[LibrarySongSortOrder.artistDescending.rawValue]?.ids), tapping: "\(prefix)-t074"
        )
        XCTAssertEqual(loadedQueues, referenceQueues)

        let before = try await releaseForReal(library)
        let released = try await pages(library, prefix: prefix)
        assertSamePages(released, expected, "released")
        let releasedPlayer = try makePlayer(library, "\(prefix)-released")
        let releasedIDs = try XCTUnwrap(released[LibrarySongSortOrder.artistDescending.rawValue]?.ids)
        let releasedQueues = await queues(releasedPlayer, pageIDs: releasedIDs, tapping: "\(prefix)-t074")
        XCTAssertEqual(releasedQueues, referenceQueues, "play all and tap a song queue the same window")
        assertNoLoadAndNoArrayRead(library, since: before, "songs page orders while released")
    }

    func testEveryOrderListsTiedSongsLikeTheInMemorySortInALaunchThatNeverLoaded() async throws {
        let prefix = "t1n"
        let (source, storage) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.tieFixture(prefix))
        await assertShadowMatches(source, "fixture")
        source.markPortableSnapshotDirtyForTesting()
        guard case .success = await source.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await source.waitForCatalogMirror()
        await source.stopCatalogMirror()
        let loaded = await launch(try copyOfDirectory(storage, "\(prefix)-loaded"), unloaded: false)
        let neverLoaded = await launch(try copyOfDirectory(storage, "\(prefix)-never"), unloaded: true)
        try await waitUntilUsable(neverLoaded)
        XCTAssertTrue(loaded.isReady)
        guard !neverLoaded.isReady else { throw XCTSkip("the unloaded launch fell back to a load on a busy machine") }
        let expected = Self.references(loaded.musicSongs, prefix: prefix)
        await loaded.waitForCatalogMirror()
        assertSamePages(try await pages(loaded, prefix: prefix), expected, "loaded launch")

        let before = neverLoaded.songModelResidencyStatistics
        let actual = try await pages(neverLoaded, prefix: prefix)
        assertSamePages(actual, expected, "never loaded")
        let player = try makePlayer(neverLoaded, "\(prefix)-never")
        let referencePlayer = try makePlayer(loaded, "\(prefix)-loaded")
        let ids = try XCTUnwrap(actual[LibrarySongSortOrder.yearDescending.rawValue]?.ids)
        let wanted = try XCTUnwrap(expected[LibrarySongSortOrder.yearDescending.rawValue]?.ids)
        let actualQueues = await queues(player, pageIDs: ids, tapping: "\(prefix)-t037")
        let expectedQueues = await queues(referencePlayer, pageIDs: wanted, tapping: "\(prefix)-t037")
        XCTAssertEqual(actualQueues, expectedQueues, "play all and tap a song queue the same window")
        assertNoLoadAndNoArrayRead(neverLoaded, since: before, "songs page orders in a launch that never loaded")
    }
}
