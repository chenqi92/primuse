import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 6c 单元 4 U5:歌曲页的「全部播放」「随机播放」在歌曲模型放掉之后从曲库目录拼整库的 id,与模型在内存里时相同,
/// 不装模型。目录给不出时先把模型装回来再拼(以前读到的是空数组,一首都不放)。
/// U5b:「播放次数」排序与页内查找也由目录给,与模型在内存里时内存路径排出、筛出的一样;iOS 的「来源」排序
/// 与 iOS 的内存排序同样按源 id 排名。
@MainActor
final class SongsPageReleasedTests: LibraryReleasedTwinTestCase {
    func testWholeLibraryPlaybackIDsComeFromTheCatalogWhileReleased() async throws {
        let songs = Self.fixture(prefix: "songs-page")
        let (library, _) = try makeLaunchedTwin("songs-page", songs: songs)
        await assertShadowMatches(library, "fixture")
        let loaded = library.musicSongIDsExcludingDisliked
        XCTAssertFalse(loaded.isEmpty)

        let before = try await releaseForReal(library)
        let released = await LibraryStartupPlaybackCoordinator.wholeLibraryPlaybackIDs(library: library)
        XCTAssertEqual(released, loaded, "the same ids from the catalog")
        assertNoLoadAndNoArrayRead(library, since: before, "whole-library play while released")
    }

    /// 目录给得出除「已下载」以外的每一种排序(「已下载」要等离线状态补全,页面另判)。
    func testTheCatalogServesEveryOrderButDownloaded() {
        for order in LibrarySongSortOrder.allCases {
            XCTAssertEqual(SongListCatalogPolicy.supports(order), order.criterion != .downloaded, order.rawValue)
        }
    }

    /// 换排序时页面连着取两次:先是用户换的那次,紧跟着键变了再来一次。第二次不能把进度提示收掉,
    /// 换上列表之后再来的、或排的是别的顺序的才不算用户换的。
    func testTheSecondRequestOfOneSortKeepsTheSortProgress() {
        var progress = SongListSortProgressState()
        XCTAssertFalse(SongListCatalogPolicy.isUserSort(requested: false, order: .artist, sortingBy: progress.order))
        XCTAssertTrue(SongListCatalogPolicy.isUserSort(requested: true, order: .artist, sortingBy: progress.order))
        progress.begin(generation: 1, order: .artist)
        XCTAssertTrue(SongListCatalogPolicy.isUserSort(requested: false, order: .artist, sortingBy: progress.order))
        XCTAssertFalse(SongListCatalogPolicy.isUserSort(requested: false, order: .album, sortingBy: progress.order))

        progress.begin(generation: 2, order: .artist)
        XCTAssertFalse(progress.reveal(generation: 1), "the first request no longer reveals anything")
        XCTAssertTrue(progress.reveal(generation: 2), "the second one shows the progress")
        XCTAssertTrue(progress.markPublished(generation: 2))
        XCTAssertTrue(progress.finish(generation: 2))
        XCTAssertFalse(SongListCatalogPolicy.isUserSort(requested: false, order: .artist, sortingBy: progress.order))
    }

    /// 模型在内存里时按内存路径排出、筛出的 id(计数有并列、有 0、有不在音乐里的歌),放掉之后目录那一份逐个相同;
    /// 查找结果的可播放数也一样;不装模型、不读整库数组。
    func testPlayCountOrderAndFindAnswerFromTheCatalogWhileReleased() async throws {
        let prefix = "songs-forms"
        let songs = Self.fixture(prefix: prefix)
        let (library, _) = try makeLaunchedTwin(prefix, songs: songs)
        await assertShadowMatches(library, "fixture")
        let music = library.musicSongs
        XCTAssertFalse(music.isEmpty)
        let counts = [
            "\(prefix)-blue-2": 3, "\(prefix)-comp-1": 3, "\(prefix)-loose": 1, "\(prefix)-cue-2": 1,
            "\(prefix)-blue-1": 0, "\(prefix)-book-1": 5, "\(prefix)-blueb-1": 4,
        ]
        let playCounts = LibrarySongPlayCounts(revision: UUID(), counts: counts)
        func key(_ order: LibrarySongSortOrder, find: String? = nil, counted: Bool = false) -> SongListCatalogList.Key {
            SongListCatalogList.Key(
                order: order, scope: .visibleMusic, baseScope: .visibleMusic,
                playCounts: counted ? playCounts : nil, find: find.flatMap(LibraryFindPolicy.query)
            )
        }
        func inMemory(_ order: LibrarySongSortOrder, find: String? = nil, counted: Bool = false) -> [String] {
            let sortValues = SongListSortValues(playCountsBySongID: counted ? counts : [:])
            let ordered = SongListSnapshotBuilder.build(songs: music, order: order, sortValues: sortValues).orderedSongIDs
            guard let query = find.flatMap(LibraryFindPolicy.query) else { return ordered }
            let byID = Dictionary(uniqueKeysWithValues: music.map { ($0.id, $0) })
            return ordered.filter { byID[$0].map { LibraryFindPolicy.matches(query, song: $0) } ?? false }
        }
        let cases: [(name: String, key: SongListCatalogList.Key, expected: [String])] = [
            ("play count", key(.playCount, counted: true), inMemory(.playCount, counted: true)),
            ("play count descending", key(.playCountDescending, counted: true), inMemory(.playCountDescending, counted: true)),
            ("play count without counts", key(.playCountDescending, counted: false), inMemory(.playCountDescending)),
            ("find blue", key(.title, find: "blue"), inMemory(.title, find: "blue")),
            // 键完全相等的行两边都按 id 升序(T1);各排序带并列的情形在 `SongsPageTieOrderTests` 里。
            ("find two words", key(.dateAdded, find: "ＡＤＡ  room"), inMemory(.dateAdded, find: "ＡＤＡ  room")),
            ("find on play count", key(.playCountDescending, find: "comp", counted: true),
             inMemory(.playCountDescending, find: "comp", counted: true)),
            ("find nothing", key(.title, find: "no such song"), []),
        ]
        XCTAssertNotEqual(cases[0].expected, music.map(\.id), "the counts move songs")
        XCTAssertFalse(cases[3].expected.isEmpty)
        let playable = Dictionary(uniqueKeysWithValues: music.map { ($0.id, $0.isPlayable) })

        let before = try await releaseForReal(library)
        let host = try XCTUnwrap(library.catalogHost)
        for item in cases {
            let list = SongListCatalogList()
            let ready = await list.prepare(key: item.key, host: host)
            XCTAssertTrue(ready, item.name)
            XCTAssertEqual(list.count, item.expected.count, item.name)
            let ids = await list.orderedSongIDs()
            XCTAssertEqual(ids, item.expected, item.name)
            if item.key.find != nil {
                XCTAssertEqual(list.listPlayableCount, item.expected.filter { playable[$0] == true }.count, item.name)
                XCTAssertTrue(list.sections.isEmpty, "\(item.name): no letter index while finding")
            }
            list.reset()
        }
        assertNoLoadAndNoArrayRead(library, since: before, "play-count order and find while released")
    }

    /// 目录这一次没读出来:键先记成失败(页面显示加载中),隔一会儿自己放开,再取就换上;不会一直记着这次失败。
    func testAFailedCatalogReadIsReleasedAgainSoThePageReadsItOnceMore() async throws {
        let prefix = "songs-retry"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        let fails = OSAllocatedUnfairLock(initialState: true)
        var counts = LibrarySongPlayCounts(revision: UUID(), counts: [:])
        counts.read = { _ in
            if fails.withLock({ $0 }) { throw LibraryCatalogReaderError.unavailable }
            return [:]
        }
        let key = SongListCatalogList.Key(order: .playCount, scope: .visibleMusic, baseScope: .visibleMusic, playCounts: counts)
        let list = SongListCatalogList(retryDelay: { _ in .milliseconds(80) })

        let first = await list.prepare(key: key, host: host)
        XCTAssertFalse(first)
        XCTAssertEqual(list.failedKey, key)
        XCTAssertFalse(list.hasCurrent)

        let deadline = ContinuousClock.now + .seconds(5)
        while list.failedKey != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(list.failedKey, "the page may read this list again without a new sort or a catalog change")

        fails.withLock { $0 = false }
        let second = await list.prepare(key: key, host: host)
        XCTAssertTrue(second)
        XCTAssertNil(list.failedKey)
        XCTAssertGreaterThan(list.count, 0)
        list.reset()
    }

    /// 换排序换到一半离开:那一份没人等了就不算「正在取」,回来时重新取好换上,不停在旧顺序或加载占位上。
    func testAListWhosePageLeftWhileItLoadedIsReadAgainOnReturn() async throws {
        let prefix = "songs-left"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        let gate = DispatchSemaphore(value: 0)
        var counts = LibrarySongPlayCounts(revision: UUID(), counts: [:])
        counts.read = { _ in
            gate.wait()
            defer { gate.signal() }
            return [:]
        }
        let key = SongListCatalogList.Key(order: .playCount, scope: .visibleMusic, baseScope: .visibleMusic, playCounts: counts)
        let list = SongListCatalogList()
        defer { list.reset() }

        let leaving = Task { @MainActor in await list.prepare(key: key, host: host) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !list.isCurrentOrPending(key), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(list.isCurrentOrPending(key))
        leaving.cancel()
        let left = await leaving.value
        XCTAssertFalse(left)
        XCTAssertFalse(list.isCurrentOrPending(key), "nobody waits for it, so the page has to ask again")

        gate.signal()
        let returned = await list.prepare(key: key, host: host)
        XCTAssertTrue(returned)
        XCTAssertEqual(list.currentKey, key)
        XCTAssertGreaterThan(list.count, 0)
    }

    /// iOS 的内存排序值是空的,「来源」排序比的是源 id;目录在 iOS 上也按源 id 排名(源名与 id 先后相反时也是),
    /// 分节字母一样;Mac 按源名(这里同一份目录按源名排出的源先后正好相反)。不装模型、不读整库数组。
    func testSourceOrderRanksSourcesLikeTheInMemorySortWhileReleased() async throws {
        XCTAssertEqual(SongListCatalogPolicy.sourceRanking, .id, "the iOS in-memory sort compares source ids")
        let prefix = "songs-source"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        // 源名的先后与 id 相反:按名排 B 在前,按 id 排 A 在前。
        library.updateCatalogSourceNames([Self.sourceA: "Zeta", Self.sourceB: "Alpha"])
        await library.waitForCatalogMirror()
        let loadedSongs = Dictionary(uniqueKeysWithValues: library.songs.map { ($0.id, $0) })

        let before = try await releaseForReal(library)
        let host = try XCTUnwrap(library.catalogHost)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let scope = LibrarySongScope(kinds: [.music], includesDisabledSources: true)
        let list = SongListCatalogList()
        let ready = await list.prepare(
            key: SongListCatalogList.Key(order: .source, scope: scope, baseScope: scope), host: host
        )
        XCTAssertTrue(ready)
        let ordered = await list.orderedSongIDs()
        let ids = try XCTUnwrap(ordered)
        let songs = ids.compactMap { loadedSongs[$0] }
        XCTAssertEqual(songs.count, ids.count)
        let inMemory = SongListSnapshotBuilder.build(songs: songs, order: .source, sortValues: .empty)
        // 同一个源里键完全相等的行两边都按 id 升序(T1):逐个相同;源的先后与分节也一样。
        XCTAssertEqual(ids, inMemory.orderedSongIDs)
        func sources(_ ids: [String]) -> [String] { ids.compactMap { loadedSongs[$0]?.sourceID } }
        XCTAssertEqual(sources(ids), sources(inMemory.orderedSongIDs))
        XCTAssertEqual(Set(sources(ids)), [Self.sourceA, Self.sourceB])
        XCTAssertEqual(sources(ids).first, Self.sourceA, "by id: dual-write-a before dual-write-b")
        XCTAssertEqual(list.sections, inMemory.sectionIndexEntries)

        let byName = try await reader.read { try $0.songRowList(order: .source, scope: scope, sourceRanking: .name) }
        let nameIDs = try await reader.songIDs(rowids: byName.rowids, scope: scope)
        XCTAssertEqual(sources(nameIDs).first, Self.sourceB, "the Mac ranking (by name) puts Alpha first")
        assertNoLoadAndNoArrayRead(library, since: before, "source order while released")
    }
}

/// Mac 歌曲页「刮削缺失的元数据」:交出去的是眼前那一列的行号,不拼整串 id;走的仍是页面上的排序、来源和查找结果。
///
/// 刮削规则与 `WholeLibraryScrapeTests` 相同:只留「年份」一项、只开 iTunes 并用探针顶替,不联网。
@MainActor
final class SongsPageScrapeTests: LibraryReleasedTwinTestCase {
    private var previousSettings: Any?

    override func setUp() async throws {
        try await super.setUp()
        previousSettings = UserDefaults.standard.object(forKey: ScraperSettings.defaultsKey)
        var settings = ScraperSettings.load()
        for index in settings.sources.indices { settings.sources[index].isEnabled = settings.sources[index].type == .itunes }
        settings.onlyFillMissingFields = true
        var rules = ScrapeFieldRules()
        for field in ScrapeField.allCases where field != .year { rules[field] = ScrapeFieldPreference(mode: .skip) }
        settings.fieldRules = rules
        settings.save()
    }

    override func tearDown() async throws {
        VisibleSongIDPager.batchSize = LibraryScale.maxMaterializedRows
        VisibleSongIDPager.failsReadAt = nil
        ScrapeIDsFile.failsWrite = nil
        if let previousSettings { UserDefaults.standard.set(previousSettings, forKey: ScraperSettings.defaultsKey) }
        else { UserDefaults.standard.removeObject(forKey: ScraperSettings.defaultsKey) }
        previousSettings = nil
        try await super.tearDown()
    }

    // MARK: 夹具

    private static let otherSource = "page-other"

    private struct Fixture {
        let library: MusicLibrary
        let host: LibraryCatalogHost
        let checkpointDirectory: URL
        var checkpointURL: URL { checkpointDirectory.appendingPathComponent("scrape-checkpoint.json") }
    }

    @MainActor
    private final class Calls { var count = 0 }

    /// DSF 放在能按范围读的源上:刮削时不去取音频文件,只按库里的歌名搜。
    private func song(
        _ index: Int, id: String? = nil, title: String? = nil, missingYear: Bool = true,
        sourceID: String = LibraryReleasedTwinTestCase.sourceA
    ) -> Song {
        let title = title ?? "Lantern \(index)"
        return Song(
            id: id ?? "page-\(index)", title: title, albumTitle: "Album \(index / 500)", artistName: "Solo Artist",
            albumArtistName: "Solo Artist", trackNumber: index % 500 + 1, discNumber: 1, duration: 200,
            fileFormat: .dsf, filePath: "/Music/page/\(title).dsf", sourceID: sourceID, genre: "Rock",
            year: missingYear ? nil : 2001
        )
    }

    private func makeFixture(_ name: String, songs: [Song], extra: [Song] = []) async throws -> Fixture {
        let (library, storage) = try makeTwin(name, songs: songs, extra: extra)
        await library.waitForCatalogMirror()
        let checkpointDirectory = storage.appendingPathComponent("checkpoint", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpointDirectory, withIntermediateDirectories: true)
        return Fixture(library: library, host: try XCTUnwrap(library.catalogHost), checkpointDirectory: checkpointDirectory)
    }

    /// 页面上显示出来的那一列,走页面自己的取法。
    private func displayedList(
        _ host: LibraryCatalogHost, order: LibrarySongSortOrder, scope: LibrarySongScope = .visibleMusic,
        playCounts: LibrarySongPlayCounts? = nil, find: String? = nil
    ) async -> SongListCatalogList {
        let list = SongListCatalogList()
        let ready = await list.prepare(key: SongListCatalogList.Key(
            order: order, scope: scope, baseScope: .visibleMusic, playCounts: playCounts,
            find: find.flatMap(LibraryFindPolicy.query)
        ), host: host)
        XCTAssertTrue(ready, order.rawValue)
        return list
    }

    /// 每建一个就等于重新打开一次 App:断点从盘上读。
    private func launch(_ fixture: Fixture, _ probe: YearSearchProbe) -> MusicScraperService {
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        return MusicScraperService(
            sourceManager: SourceManager(sourcesProvider: { [source] }),
            metadataService: MetadataService(scraperManager: ScraperManager(scraperFactory: { _ in probe })),
            checkpointDirectory: fixture.checkpointDirectory, scrapeRetrySleep: { _ in }
        )
    }

    private func idsFiles(_ fixture: Fixture) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: fixture.checkpointDirectory.path)) ?? [])
            .filter { $0.hasPrefix("scrape-ids-") }
    }

    private func titles(_ indices: some Sequence<Int>) -> [String] { indices.map { "Lantern \($0)" } }

    // MARK: 走的是页面上那一列

    /// 倒序、只看一个来源、正在查找:只刮显示出来的那几首,按显示的先后,跨批也一样。有声书、别的来源、没匹配上的都不碰。
    func testThePageIsScrapedInItsOwnOrderWithItsFiltersApplied() async throws {
        let book = Song(
            id: "page-book", title: "Lantern Story", albumTitle: "Long Story", artistName: "Narrator", trackNumber: 1, discNumber: 1,
            duration: 200, fileFormat: .m4a, filePath: "/Books/Long Story/1.m4b", sourceID: Self.sourceA, genre: "Audiobook"
        )
        let fixture = try await makeFixture(
            "page-order", songs: (0..<7).map { song($0) } + [song(7, title: "Quiet Street"), book],
            extra: [song(9, sourceID: Self.otherSource)]
        )
        VisibleSongIDPager.batchSize = 3
        let list = await displayedList(
            fixture.host, order: .titleDescending,
            scope: LibrarySongScope(kinds: [.music], sourceID: Self.sourceA), find: "lantern"
        )
        defer { list.reset() }
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        guard case .started(let runID, let songCount) = list.scrapeMissingMetadata(with: service, in: fixture.library)
        else { return XCTFail("not started") }
        XCTAssertEqual(songCount, 7)
        XCTAssertTrue(service.isScraping, "busy from the click on, while the rows are still being read")
        XCTAssertEqual(list.scrapeMissingMetadata(with: service, in: fixture.library), .busy)
        await service.waitUntilScrapeIdle()

        let queries = await probe.queries
        XCTAssertEqual(queries, titles((0..<7).reversed()))
        XCTAssertEqual(service.lastCompletion?.runID, runID)
        XCTAssertEqual(service.lastCompletion?.processedSongCount, 7)
        XCTAssertFalse(service.hasPendingScrape)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkpointURL.path))
        XCTAssertEqual(idsFiles(fixture), [])
    }

    /// 真的超过 5,000 首:只有显示在最后的那一首缺年份,要走到它。
    func testTheLastSongOfAPageAboveTheCapIsReached() async throws {
        let cap = LibraryScale.maxMaterializedRows
        let first = 10_000
        let fixture = try await makeFixture("page-cap", songs: (0...cap).map { song(first + $0, missingYear: $0 == 0) })
        let list = await displayedList(fixture.host, order: .titleDescending)
        defer { list.reset() }
        XCTAssertEqual(list.count, cap + 1)
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        guard case .started = list.scrapeMissingMetadata(with: service, in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, titles([first]))
        XCTAssertEqual(service.lastCompletion?.processedSongCount, cap + 1)
        XCTAssertEqual(idsFiles(fixture), [])
    }

    /// 各种排序、来源、查找、播放次数:选出来的与页面列出的 id 逐个相同。比一批多一首就走文件、内存里一个 id 都不留;正好一批的直接是歌。
    func testTheSelectionMatchesTheListedIDsAndHoldsNoneOfThem() async throws {
        let prefix = "page-forms"
        let fixture = try await makeFixture("page-forms", songs: Self.fixture(prefix: prefix))
        let counts = LibrarySongPlayCounts(revision: UUID(), counts: ["\(prefix)-comp-1": 3, "\(prefix)-blue-2": 3, "\(prefix)-loose": 1])
        let onlyA = LibrarySongScope(kinds: [.music], sourceID: Self.sourceA)
        let lists = [
            ("title descending", await displayedList(fixture.host, order: .titleDescending)),
            ("one source by date", await displayedList(fixture.host, order: .dateAdded, scope: onlyA)),
            ("play count", await displayedList(fixture.host, order: .playCountDescending, playCounts: counts)),
            ("find", await displayedList(fixture.host, order: .artistDescending, find: "blue")),
        ]
        defer { for (_, list) in lists { list.reset() } }
        for (name, list) in lists {
            let listed = await list.orderedSongIDs()
            let expected = try XCTUnwrap(listed, name)
            XCTAssertGreaterThan(expected.count, 3, name)
            let rows = try XCTUnwrap(list.rowsForScraping(), name)
            XCTAssertEqual(rows.count, expected.count, name)

            for batchSize in [3, expected.count - 1] {
                VisibleSongIDPager.batchSize = batchSize
                guard case .songIDs(let selected)? = await fixture.library.scrapeSelection(
                    .displayedRows(rows), beside: fixture.checkpointURL
                ) else { return XCTFail("\(name): more than one batch, expected ids") }
                XCTAssertNotNil(selected.pages, "\(name): the ids are in a file")
                XCTAssertEqual(selected.inMemory, [], "\(name): …and none of them are held")
                let ids = await selected.ids(in: 0..<selected.count)
                XCTAssertEqual(ids, expected, "\(name) by \(batchSize)")
            }
            VisibleSongIDPager.batchSize = expected.count
            guard case .songs(let songs)? = await fixture.library.scrapeSelection(
                .displayedRows(rows), beside: fixture.checkpointURL
            ) else { return XCTFail("\(name): exactly one batch, expected songs") }
            XCTAssertEqual(songs.map(\.id), expected, name)
        }
        await ScrapeIDsFile.waitUntilIdle()
        XCTAssertEqual(idsFiles(fixture), [], "selections no checkpoint took over leave nothing behind")
    }

    /// 页面上一首都没有:什么都不开始。还没有列表:答读取失败,不当成「没有歌」。
    func testAnEmptyPageStartsNothingAndAMissingListIsAReadFailure() async throws {
        let fixture = try await makeFixture("page-empty", songs: [song(0)])
        let service = launch(fixture, YearSearchProbe())
        defer { service.cancel() }
        let list = await displayedList(fixture.host, order: .title, find: "no such song")
        defer { list.reset() }
        XCTAssertEqual(list.scrapeMissingMetadata(with: service, in: fixture.library), .empty)
        XCTAssertEqual(SongListCatalogList().scrapeMissingMetadata(with: service, in: fixture.library), .readFailed)
        XCTAssertFalse(service.isScraping)
    }

    // MARK: 取的途中列表变了

    /// 取到一半列表重查过、最前面多了一首:交出去的是新的那一整列,不是前半旧、后半新(那样会重一首、少一首)。
    func testAListReplacedWhileItsRowsAreTakenIsTakenWholeAgain() async throws {
        let fixture = try await makeFixture("page-replaced", songs: (1..<8).map { song($0) })
        VisibleSongIDPager.batchSize = 3
        let library = fixture.library
        let model = fixture.host.songList(.sorted(.title, .visibleMusic))
        await model.reload()
        XCTAssertEqual(model.count, 7)
        let pauses = Calls()
        let newcomer = song(0)
        let taken = await SongListCatalogList.displayedRowids(of: model) {
            pauses.count += 1
            guard pauses.count == 1 else { return }
            library.addSongs([newcomer], affectedSourceIDs: [newcomer.sourceID], pruneMissingSongs: false)
            await library.waitForCatalogMirror()
            await model.reload()
        }
        let rowids = try XCTUnwrap(taken)
        XCTAssertEqual(Array(rowids), (0..<model.count).compactMap { model.rowid(at: $0) })
        let ids = try await fixture.host.reader.songIDs(rowids: rowids, scope: .visibleMusic)
        XCTAssertEqual(ids, (0..<8).map { "page-\($0)" })
        XCTAssertEqual(pauses.count, 3, "one pause on the old list, two on the new one")

        let stopped = Task { await SongListCatalogList.displayedRowids(of: model) }
        stopped.cancel()
        let nothing = await stopped.value
        XCTAssertNil(nothing, "a cancelled walk hands over no partial list")
    }

    /// 行号取好、还没换成 id 的时候,有一首从本机移除、一个来源被停用:这几首不刮,其余先后不变。
    func testSongsThatLeaveThePageBeforeTheirIDsAreReadAreSkipped() async throws {
        let fixture = try await makeFixture(
            "page-gone", songs: (0..<7).map { song($0) }, extra: [7, 8].map { song($0, sourceID: Self.otherSource) }
        )
        VisibleSongIDPager.batchSize = 3
        let library = fixture.library
        let list = await displayedList(fixture.host, order: .title)
        defer { list.reset() }
        let rows = try XCTUnwrap(list.rowsForScraping())
        XCTAssertEqual(rows.count, 9)
        let removed = try XCTUnwrap(library.catalogScopedSongs(.visibleMusic).first { $0.id == "page-4" })
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        guard case .started = service.scrapeMissingMetadata(displayedRows: ScrapeDisplayedRows(scope: rows.scope, count: rows.count) {
            let taken = await rows.rowids()
            XCTAssertEqual(taken?.count, 9)
            do {
                try library.removeSongsFromThisDevice([removed])
            } catch {
                XCTFail("could not remove the song: \(error)")
                return nil
            }
            library.updateDisabledSourceIDs([Self.sourceB, Self.otherSource])
            await library.waitForCatalogMirror()
            return taken
        }, in: library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, titles([0, 1, 2, 3, 5, 6]))
        XCTAssertNotNil(service.lastCompletion)
    }

    // MARK: 停下、接着刮、读不出来

    /// 刮到第二批停下,App 重新打开、页面也不在了:照页面当时的先后从做完的位置接着,前面的不重来。
    func testAPageRunContinuesInPageOrderAfterARelaunch() async throws {
        let fixture = try await makeFixture("page-relaunch", songs: (0..<7).map { song($0) })
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { $0 >= 3 }
        let writesBefore = ScrapeIDsFile.writeCount
        let list = await displayedList(fixture.host, order: .titleDescending)
        let firstProbe = YearSearchProbe()
        let first = launch(fixture, firstProbe)
        guard case .started = list.scrapeMissingMetadata(with: first, in: fixture.library) else { return XCTFail("not started") }
        await first.waitUntilScrapeIdle()
        let visited = await firstProbe.queries
        XCTAssertEqual(visited, titles([6, 5, 4]))
        XCTAssertNil(first.lastCompletion)
        let saved = try JSONDecoder().decode(
            MusicScraperService.ScrapeCheckpoint.self, from: Data(contentsOf: fixture.checkpointURL)
        )
        XCTAssertEqual(saved.nextSongIndex, 3)
        XCTAssertEqual(saved.songCount, 7)
        XCTAssertEqual(saved.songIDs, [], "the ids live in their own file")
        XCTAssertEqual(first.scrapeCheckpoint?.songIDs, [], "…and are not held in memory either")
        XCTAssertEqual(idsFiles(fixture), [saved.largeIDs?.name].compactMap { $0 })
        XCTAssertEqual(ScrapeIDsFile.writeCount - writesBefore, 1, "written once, by the selection itself")
        list.reset()

        VisibleSongIDPager.failsReadAt = nil
        let secondProbe = YearSearchProbe()
        let second = launch(fixture, secondProbe)
        defer { second.cancel() }
        second.resumePendingScrape(in: fixture.library)
        await second.waitUntilScrapeIdle()
        let rest = await secondProbe.queries
        XCTAssertEqual(rest, titles([3, 2, 1, 0]))
        XCTAssertEqual(second.lastCompletion?.processedSongCount, 7)
        XCTAssertEqual(idsFiles(fixture), [])
    }

    /// 行号刚取好就点停止:不读 id、不留文件、不会自己开始;再点一次照常走完。
    func testStoppingWhileTheRowsAreTakenStartsNothing() async throws {
        let fixture = try await makeFixture("page-cancel", songs: (0..<7).map { song($0) })
        VisibleSongIDPager.batchSize = 3
        let list = await displayedList(fixture.host, order: .titleDescending)
        defer { list.reset() }
        let rows = try XCTUnwrap(list.rowsForScraping())
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        let writesBefore = ScrapeIDsFile.writeCount
        let taken = Calls()
        guard case .started = service.scrapeMissingMetadata(displayedRows: ScrapeDisplayedRows(scope: rows.scope, count: rows.count) {
            let rowids = await rows.rowids()
            service.cancel()
            taken.count += 1
            return rowids
        }, in: fixture.library) else { return XCTFail("not started") }
        for _ in 0..<500 where taken.count == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(500))
        await ScrapeIDsFile.waitUntilIdle()
        XCTAssertEqual(taken.count, 1)
        XCTAssertFalse(service.isScraping, "the late result does not start anything")
        XCTAssertFalse(service.hasPendingScrape)
        XCTAssertEqual(ScrapeIDsFile.writeCount, writesBefore)
        XCTAssertEqual(idsFiles(fixture), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkpointURL.path))
        let none = await probe.queries
        XCTAssertEqual(none, [])

        guard case .started = list.scrapeMissingMetadata(with: service, in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, titles((0..<7).reversed()))
    }

    /// 行号给不出来、id 文件写不成:这一轮不开始,上一轮的断点一个字节都不动;好了之后再点一次照常走完。
    func testAPageRunThatCannotBePreparedLeavesTheOldCheckpointAlone() async throws {
        let fixture = try await makeFixture("page-unprepared", songs: (0..<7).map { song($0) })
        let checkpoint = MusicScraperService.ScrapeCheckpoint(
            songIDs: ["page-0", "page-1"], forceRescrape: false, nextSongIndex: 1, updatedCount: 0, skippedCount: 1, failedCount: 0,
            runID: UUID(), tally: BatchScrapeTally(), tallyIsPartial: false, embedsLyrics: false
        )
        let before = try JSONEncoder().encode(checkpoint)
        try before.write(to: fixture.checkpointURL)
        VisibleSongIDPager.batchSize = 3
        let list = await displayedList(fixture.host, order: .titleDescending)
        defer { list.reset() }
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        func assertNothingStarted(_ step: String) async throws {
            await service.waitUntilScrapeIdle()
            XCTAssertFalse(service.isScraping, step)
            XCTAssertNil(service.lastCompletion, step)
            XCTAssertTrue(service.hasPendingScrape, "\(step): the earlier run can still be resumed")
            XCTAssertEqual(try Data(contentsOf: fixture.checkpointURL), before, step)
            XCTAssertEqual(idsFiles(fixture), [], step)
            let queries = await probe.queries
            XCTAssertEqual(queries, [], step)
        }

        service.scrapeMissingMetadata(displayedRows: ScrapeDisplayedRows(scope: .visibleMusic, count: 7) { nil }, in: fixture.library)
        try await assertNothingStarted("no rows")
        ScrapeIDsFile.failsWrite = { true }
        list.scrapeMissingMetadata(with: service, in: fixture.library)
        try await assertNothingStarted("no room for the ids")

        ScrapeIDsFile.failsWrite = nil
        guard case .started = list.scrapeMissingMetadata(with: service, in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, titles((0..<7).reversed()))
        XCTAssertEqual(idsFiles(fixture), [])
    }

    // MARK: 大曲库

    /// 一整页按标题倒序交给刮削:与页面列出的 id 逐个相同。平常 5,001 首;量大曲库时:
    ///   TEST_RUNNER_PRIMUSE_HARNESS_SONGS=200000 xcodebuild test … -only-testing:PrimuseTests/SongsPageScrapeTests/testThePageSelectionAtScale
    /// `select` 是现在的做法,`wholeArray` 是以前拼整串 id 的做法(后量,占着缓存已热的便宜)。只打印(`SCRAPE_PAGE` 那一行)、不设线:
    /// Debug 与模拟器上的数不能当成用户的。
    func testThePageSelectionAtScale() async throws {
        let cap = LibraryScale.maxMaterializedRows
        let requested = Int(ProcessInfo.processInfo.environment["PRIMUSE_HARNESS_SONGS"] ?? "") ?? 0
        let count = min(1_000_000, max(cap + 1, requested))
        let library = makeLibrary()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for start in stride(from: 0, to: count, by: 2_000) {
            let rows = (start..<min(count, start + 2_000)).map { song($0, id: String(format: "%032x", $0), missingYear: false) }
            let prepared = await library.prepareIncomingSongsOffMain(rows)
            library.addSongs(prepared, affectedSourceIDs: [Self.sourceA], mergeServerCatalogRows: false, indexMaintenance: .deferredIncremental)
            _ = await host.catchUpWithQueuedWrites()
        }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let list = await displayedList(host, order: .titleDescending)
        defer { list.reset() }
        let rows = try XCTUnwrap(list.rowsForScraping())
        XCTAssertEqual(rows.count, count)

        let load = LoadWatch()
        defer { load.stop() }
        let started = ContinuousClock.now
        let selection = await library.scrapeSelection(
            .displayedRows(rows), beside: directory.appendingPathComponent("scrape-checkpoint.json")
        )
        let selectedAt = ContinuousClock.now
        let selecting = load.lap()
        let listed = await list.orderedSongIDs()
        let listedAt = ContinuousClock.now
        let listing = load.lap()

        guard case .songIDs(let ids)? = selection else { return XCTFail("expected ids") }
        let expected = try XCTUnwrap(listed)
        XCTAssertEqual(ids.count, count)
        XCTAssertEqual(ids.inMemory, [])
        XCTAssertEqual(expected.count, count)
        for start in stride(from: 0, to: count, by: cap) {
            let range = start..<min(count, start + cap)
            let part = await ids.ids(in: range)
            XCTAssertTrue(part == Array(expected[range]), "\(range)")
        }
        func ms(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Int { Int((end - start) / .milliseconds(1)) }
        let line = "SCRAPE_PAGE songs=\(count) select=\(ms(started, selectedAt))ms[\(selecting)] "
            + "wholeArray=\(ms(selectedAt, listedAt))ms[\(listing)]"
        plog(line)
        print(line)
    }
}
