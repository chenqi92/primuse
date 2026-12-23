import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 设置里的「补缺失」「重新刮削」和 Mac 歌曲页的整库刮削:走到整个曲库的每一首,不止前 `LibraryScale.maxMaterializedRows` 首;
/// 被打断、重新打开、读不出来、id 文件写不成时,断点要么能接着用,要么还是上一份完整的。
///
/// 刮削规则只留「年份」一项,只开 iTunes 一个源并用探针顶替:缺年份的歌才会去搜,探针记下搜了哪几首、按什么先后。
@MainActor
final class WholeLibraryScrapeTests: LibraryReleasedTwinTestCase {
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

    /// DSF 放在能按范围读的源上:刮削时不去取音频文件,只按库里的歌名搜。
    private func song(
        _ index: Int, missingYear: Bool, id: String? = nil, sourceID: String = LibraryReleasedTwinTestCase.sourceA
    ) -> Song {
        Song(
            id: id ?? "wl-\(index)", title: "Lantern \(index)", albumTitle: "Album \(index / 500)", artistName: "Solo Artist",
            albumArtistName: "Solo Artist", trackNumber: index % 500 + 1, discNumber: 1, duration: 200,
            fileFormat: .dsf, filePath: "/Music/wl/Lantern \(index).dsf", sourceID: sourceID, genre: "Rock",
            year: missingYear ? nil : 2001
        )
    }

    private struct Fixture {
        let library: MusicLibrary
        /// 整库可见音乐的 id,库内顺序。
        let ids: [String]
        let checkpointDirectory: URL
        var checkpointURL: URL { checkpointDirectory.appendingPathComponent("scrape-checkpoint.json") }
        /// `ids` 第几位起的歌名,与探针记下的对。
        func titles(from start: Int = 0) -> [String] {
            ids.dropFirst(start).map { $0.replacingOccurrences(of: "wl-", with: "Lantern ") }
        }
    }

    private func makeFixture(_ name: String, count: Int, missingYear: (Int) -> Bool = { _ in true }) async throws -> Fixture {
        let (library, storage) = try makeTwin(name, songs: (0..<count).map { song($0, missingYear: missingYear($0)) })
        await library.waitForCatalogMirror()
        let ids = try await catalogRows(of: library).map { $0.id }
        XCTAssertEqual(ids.count, count)
        let checkpointDirectory = storage.appendingPathComponent("checkpoint", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpointDirectory, withIntermediateDirectories: true)
        return Fixture(library: library, ids: ids, checkpointDirectory: checkpointDirectory)
    }

    /// 直接从目录读的整库可见音乐,库内顺序:不经过要测的那条路。
    private func catalogRows(of library: MusicLibrary) async throws -> [(rowid: Int32, id: String)] {
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        return try await Task.detached {
            var rows: [(rowid: Int32, id: String)] = []
            try catalog.forEachSongIdentity(.visibleMusic) { rowid, id, _ in
                rows.append((rowid, id))
                return true
            }
            return rows
        }.value
    }

    private func allIDs(_ list: ScrapeIDList?) async -> [String]? {
        guard let list else { return nil }
        return await list.ids(in: 0..<list.count)
    }

    /// id 文件里的整串,走真实的读法:从头核一遍,再按位置读。
    private func idsInFile(_ ref: ScrapeIDsFileRef, beside url: URL, deferredToEnd: [String] = []) async -> [String]? {
        await allIDs(ScrapeIDsFile.openOffTheMain(ref, beside: url, deferredToEnd: deferredToEnd).map(ScrapeIDList.file))
    }

    /// 以前的版本读写 id 文件的样子:整份编成一块 JSON。
    private struct WholeFilePayload: Codable { var ids: [String] }

    /// 每建一个就等于重新打开一次 App:断点从盘上读。
    private func launch(_ fixture: Fixture, _ probe: YearSearchProbe) -> MusicScraperService {
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        return MusicScraperService(
            sourceManager: SourceManager(sourcesProvider: { [source] }),
            metadataService: MetadataService(scraperManager: ScraperManager(scraperFactory: { _ in probe })),
            checkpointDirectory: fixture.checkpointDirectory, scrapeRetrySleep: { _ in }
        )
    }

    /// 写一份装得进一批的断点,做到第 `next` 首。
    private func writeSmallCheckpoint(_ fixture: Fixture, songIDs: [String], next: Int) throws -> Data {
        let checkpoint = MusicScraperService.ScrapeCheckpoint(
            songIDs: songIDs, forceRescrape: false, nextSongIndex: next, updatedCount: 0, skippedCount: next, failedCount: 0,
            runID: UUID(), tally: BatchScrapeTally(), tallyIsPartial: false, embedsLyrics: false
        )
        let data = try JSONEncoder().encode(checkpoint)
        try data.write(to: fixture.checkpointURL)
        return data
    }

    private func savedCheckpoint(_ fixture: Fixture) throws -> MusicScraperService.ScrapeCheckpoint {
        try JSONDecoder().decode(MusicScraperService.ScrapeCheckpoint.self, from: Data(contentsOf: fixture.checkpointURL))
    }

    private func idsFiles(_ fixture: Fixture) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: fixture.checkpointDirectory.path)) ?? [])
            .filter { $0.hasPrefix("scrape-ids-") }
    }

    // MARK: 走到整个曲库

    /// 5,001 首里只有最后一首缺年份:有界的读法看不见它,整库「补缺失」要走到它,前面 5,000 首一首都不用搜。
    func testFillMissingReachesTheOnlyIncompleteSongAfterTheFirst5000() async throws {
        let cap = LibraryScale.maxMaterializedRows
        let fixture = try await makeFixture("wl-last", count: cap + 1) { $0 == cap }
        XCTAssertEqual(fixture.ids.last, "wl-\(cap)", "the only incomplete song is the last one of the library")
        XCTAssertFalse(fixture.library.catalogScopedSongs(.visibleMusic).contains { $0.id == "wl-\(cap)" })

        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        guard case .started = service.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()

        let queries = await probe.queries
        XCTAssertEqual(queries, ["Lantern \(cap)"], "only the incomplete song is looked up, and it is looked up")
        XCTAssertEqual(service.lastCompletion?.songCount, cap + 1)
        XCTAssertEqual(service.lastCompletion?.processedSongCount, cap + 1)
        XCTAssertFalse(service.hasPendingScrape)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkpointURL.path))
        XCTAssertTrue(idsFiles(fixture).isEmpty)
    }

    /// 「重新刮削」不管缺不缺都重来:跨批也是每首恰好一次,按库内顺序。
    func testRescrapeVisitsEverySongOnceInLibraryOrder() async throws {
        let fixture = try await makeFixture("wl-rescrape", count: 7) { _ in false }
        VisibleSongIDPager.batchSize = 3
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        guard case .started(let runID, _) = service.rescrapeLibrary(in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles())
        XCTAssertEqual(service.lastCompletion?.runID, runID, "the run the caller was told about is the one that finishes")
        XCTAssertEqual(service.lastCompletion?.processedSongCount, 7)
    }

    /// 整库的范围和曲库里列出的音乐是同一批:没有有声书、播客、环境声和停用的源,先后也相同。
    func testTheWholeLibraryScopeMatchesTheVisibleMusicList() async throws {
        let (library, storage) = try makeTwin("wl-scope", songs: Self.fixture(prefix: "wls"))
        await library.waitForCatalogMirror()
        let checkpointURL = storage.appendingPathComponent("scrape-checkpoint.json")
        let expected = library.catalogScopedSongs(.visibleMusic).map(\.id)
        XCTAssertGreaterThan(expected.count, 3)
        for excluded in ["wls-book-1", "wls-pod-1", "wls-rain", "wls-blueb-1"] {
            XCTAssertFalse(expected.contains(excluded), "\(excluded) is not visible music")
        }
        guard case .songs(let songs)? = await library.scrapeSelection(.visibleMusic, beside: checkpointURL)
        else { return XCTFail("one batch: expected songs") }
        XCTAssertEqual(songs.map(\.id), expected)

        VisibleSongIDPager.batchSize = 3
        guard case .songIDs(let selected)? = await library.scrapeSelection(.visibleMusic, beside: checkpointURL)
        else { return XCTFail("expected ids") }
        XCTAssertNotNil(selected.pages, "more than one batch: the ids are in a file")
        XCTAssertEqual(selected.inMemory, [], "…and none of them are held")
        let read = await allIDs(selected)
        XCTAssertEqual(read, expected)
    }

    /// 超过 5,000 首:id 边读目录边写进文件,按位置读回来(跨过每一千个一个的记号)与库内顺序一致,一批一批走完每首恰好一次;
    /// 没有断点用上的文件自己删掉。
    func testALibraryAboveTheCapStreamsItsIDsThroughAFile() async throws {
        let cap = LibraryScale.maxMaterializedRows
        let fixture = try await makeFixture("wl-stream", count: cap + 1) { _ in false }
        try await checkStreamedSelection(fixture)
        await ScrapeIDsFile.waitUntilIdle()
        XCTAssertEqual(idsFiles(fixture), [], "a selection no checkpoint took over leaves nothing behind")
    }

    private func checkStreamedSelection(_ fixture: Fixture) async throws {
        let cap = LibraryScale.maxMaterializedRows
        let selected = await fixture.library.visibleMusicScrapeIDs(beside: fixture.checkpointURL)
        let list = try XCTUnwrap(selected)
        let ref = try XCTUnwrap(list.pages?.ref)
        XCTAssertEqual(ref.count, cap + 1)
        XCTAssertEqual(list.inMemory, [])
        for range in [0..<cap, cap..<(cap + 1), 0..<1, 998..<1_003, 1_000..<1_001, 1_999..<2_001, 4_999..<5_001] {
            let part = await list.ids(in: range)
            XCTAssertEqual(part, Array(fixture.ids[range]), "\(range)")
        }
        let reopened = await idsInFile(ref, beside: fixture.checkpointURL)
        XCTAssertEqual(reopened, fixture.ids)

        var feed = ScrapeSongFeed(pendingSongs: [], idList: list, library: fixture.library, resumeIndex: 0)
        var visited: [String] = [], positions: [Int?] = [], batchSizes: [Int] = []
        while let song = await feed.next() {
            if let batch = feed.takeNewBatch() { batchSizes.append(batch.count) }
            visited.append(song.id)
            positions.append(feed.lastPosition)
        }
        XCTAssertFalse(feed.failed)
        XCTAssertEqual(visited, fixture.ids, "every song once, in library order")
        XCTAssertEqual(positions, fixture.ids.indices.map(Optional.some), "each song knows its place in the whole list")
        XCTAssertEqual(batchSizes, [cap, 1])
    }

    /// 本机移除过歌:名单要逐批核一遍,剩下的先后不变;核之前的那份文件不留着。
    func testSongsRemovedFromThisDeviceStayOutOfTheStreamedIDs() async throws {
        let fixture = try await makeFixture("wl-removed", count: 8)
        let removed = try XCTUnwrap(fixture.library.catalogScopedSongs(.visibleMusic).first { $0.id == fixture.ids[4] })
        try fixture.library.removeSongsFromThisDevice([removed])
        await fixture.library.waitForCatalogMirror()
        VisibleSongIDPager.batchSize = 3
        let list = await fixture.library.visibleMusicScrapeIDs(beside: fixture.checkpointURL)
        let ids = await allIDs(list)
        XCTAssertEqual(ids, fixture.ids.filter { $0 != removed.id })
        await ScrapeIDsFile.waitUntilIdle()
        XCTAssertEqual(idsFiles(fixture), [list?.pages?.ref.name].compactMap { $0 })
    }

    /// Mac 歌曲页交来的是页面上那一列:照它的先后,重复的只走一次,已经不在库里的跳过。
    func testAPageSelectionKeepsItsOrderAndDropsRepeatsAndMissingSongs() async throws {
        let fixture = try await makeFixture("wl-page", count: 7)
        VisibleSongIDPager.batchSize = 3
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        let page = Array(fixture.ids.reversed())
        guard case .started = service.scrapeMissingMetadata(songIDs: page + ["wl-gone"] + page.prefix(2), in: fixture.library)
        else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles().reversed())
        XCTAssertEqual(service.lastCompletion?.processedSongCount, 7)
        XCTAssertEqual(service.scrapeMissingMetadata(songIDs: [], in: fixture.library), .empty)
    }

    /// 一批读出来之后源被停用:这一批里还没轮到的那几首不再刮。
    func testTheFeedSkipsSongsWhoseSourceIsTurnedOffMidRun() async throws {
        let (library, _) = try makeTwin(
            "wl-disable", songs: [song(0, missingYear: true), song(2, missingYear: true)],
            extra: [song(1, missingYear: true, sourceID: "wl-other")]
        )
        await library.waitForCatalogMirror()
        var feed = ScrapeSongFeed(pendingSongs: [], pagedIDs: ["wl-0", "wl-1", "wl-2"], library: library, resumeIndex: 0)
        let first = await feed.next()
        XCTAssertEqual(first?.id, "wl-0")
        library.updateDisabledSourceIDs([Self.sourceB, "wl-other"])
        let second = await feed.next()
        XCTAssertEqual(second?.id, "wl-2")
        let end = await feed.next()
        XCTAssertNil(end)
        XCTAssertFalse(feed.failed)
    }

    // MARK: 重新打开之后接着刮

    /// 整库刮到一半停下,App 重新打开:从做完的位置接着,前面的不重来,后面的一首不少。
    func testALargeRunContinuesFromItsPositionAfterARelaunch() async throws {
        let fixture = try await makeFixture("wl-relaunch", count: 7)
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { $0 >= 3 }
        let firstProbe = YearSearchProbe()
        let first = launch(fixture, firstProbe)
        guard case .started = first.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await first.waitUntilScrapeIdle()
        let visited = await firstProbe.queries
        XCTAssertEqual(visited, Array(fixture.titles().prefix(3)))
        XCTAssertNil(first.lastCompletion)
        let saved = try savedCheckpoint(fixture)
        XCTAssertEqual(saved.nextSongIndex, 3)
        XCTAssertEqual(saved.songIDs, [], "the ids live in their own file")
        XCTAssertEqual(first.scrapeCheckpoint?.songIDs, [], "…and are not held in memory either")
        XCTAssertEqual(idsFiles(fixture), [saved.largeIDs?.name].compactMap { $0 })

        VisibleSongIDPager.failsReadAt = nil
        let secondProbe = YearSearchProbe()
        let second = launch(fixture, secondProbe)
        defer { second.cancel() }
        XCTAssertTrue(second.hasPendingScrape)
        second.resumePendingScrape(in: fixture.library)
        await second.waitUntilScrapeIdle()
        let rest = await secondProbe.queries
        XCTAssertEqual(rest, fixture.titles(from: 3))
        XCTAssertEqual(second.lastCompletion?.processedSongCount, 7)
        XCTAssertFalse(second.hasPendingScrape)
        XCTAssertTrue(idsFiles(fixture).isEmpty)
    }

    /// 真的超过 5,000 首时也一样:停在第二批之前,重新打开后只做第二批,前 5,000 首不重来。
    func testARunAboveTheCapContinuesAfterARelaunch() async throws {
        let cap = LibraryScale.maxMaterializedRows
        let fixture = try await makeFixture("wl-cap-relaunch", count: cap + 3) { $0 == 1 || $0 >= cap }
        XCTAssertEqual(Array(fixture.ids.suffix(3)), (cap..<(cap + 3)).map { "wl-\($0)" })
        VisibleSongIDPager.failsReadAt = { $0 >= cap }
        let firstProbe = YearSearchProbe()
        let first = launch(fixture, firstProbe)
        guard case .started = first.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await first.waitUntilScrapeIdle()
        let visited = await firstProbe.queries
        XCTAssertEqual(visited, ["Lantern 1"])
        XCTAssertEqual(first.processedCount, cap)
        let saved = try savedCheckpoint(fixture)
        XCTAssertEqual(saved.nextSongIndex, cap)
        XCTAssertEqual(saved.songCount, cap + 3)

        VisibleSongIDPager.failsReadAt = nil
        let secondProbe = YearSearchProbe()
        let second = launch(fixture, secondProbe)
        defer { second.cancel() }
        second.resumePendingScrape(in: fixture.library)
        await second.waitUntilScrapeIdle()
        let rest = await secondProbe.queries
        XCTAssertEqual(rest, fixture.titles(from: cap))
        XCTAssertEqual(second.lastCompletion?.processedSongCount, cap + 3)
        XCTAssertTrue(idsFiles(fixture).isEmpty)
    }

    /// 断点里记的是歌,不是行号:目录重建之后每首歌换了行号,续跑仍是原来剩下的那几首,按原来的先后。
    func testResumingFollowsTheSongsWhenTheirRowNumbersChange() async throws {
        let fixture = try await makeFixture("wl-rows", count: 7)
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { $0 >= 3 }
        let first = launch(fixture, YearSearchProbe())
        guard case .started = first.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await first.waitUntilScrapeIdle()
        VisibleSongIDPager.failsReadAt = nil

        let (rebuilt, _) = try makeTwin(
            "wl-rows-rebuilt",
            songs: (100..<105).map { song($0, missingYear: true) } + (0..<7).reversed().map { song($0, missingYear: true) }
        )
        await rebuilt.waitForCatalogMirror()
        let oldRows = try await catalogRows(of: fixture.library), newRows = try await catalogRows(of: rebuilt)
        let moved = fixture.ids.last
        XCTAssertNotEqual(oldRows.first { $0.id == moved }?.rowid, newRows.first { $0.id == moved }?.rowid, "fixture: the rows moved")

        let probe = YearSearchProbe()
        let second = launch(fixture, probe)
        defer { second.cancel() }
        second.resumePendingScrape(in: rebuilt)
        await second.waitUntilScrapeIdle()
        let rest = await probe.queries
        XCTAssertEqual(rest, fixture.titles(from: 3))
        XCTAssertEqual(second.lastCompletion?.processedSongCount, 7)
    }

    /// 源不可用时挪到最后的那首只记在断点里,不重写 id 文件;重新打开后照样最后才轮到它。
    func testASongDeferredByAnOutageStaysLastAfterARelaunch() async throws {
        let fixture = try await makeFixture("wl-outage", count: 7)
        VisibleSongIDPager.batchSize = 3
        let writesBefore = ScrapeIDsFile.writeCount
        let first = launch(fixture, YearSearchProbe(isOffline: true))
        guard case .started = first.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await first.waitUntilScrapeIdle()
        let saved = try savedCheckpoint(fixture)
        XCTAssertEqual(saved.deferredToEnd, [fixture.ids[0]])
        XCTAssertEqual(saved.nextSongIndex, 0)
        XCTAssertEqual(ScrapeIDsFile.writeCount - writesBefore, 1)

        let probe = YearSearchProbe()
        let second = launch(fixture, probe)
        defer { second.cancel() }
        second.resumePendingScrape(in: fixture.library)
        await second.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles(from: 1) + [fixture.titles()[0]])
        XCTAssertEqual(second.lastCompletion?.processedSongCount, 7)
    }

    func testDeferredSongsAreReplayedOntoTheIdsFile() async throws {
        let checkpointURL = directory.appendingPathComponent("scrape-checkpoint.json")
        let ref = ScrapeIDsFile.newRef(count: 4)
        let missing = await idsInFile(ref, beside: checkpointURL)
        XCTAssertNil(missing, "no file yet")
        XCTAssertTrue(ScrapeIDsFile.write(["a", "b", "c", "d"], ref: ref, beside: checkpointURL))
        let plain = await idsInFile(ref, beside: checkpointURL)
        XCTAssertEqual(plain, ["a", "b", "c", "d"])
        let deferred = await idsInFile(ref, beside: checkpointURL, deferredToEnd: ["b", "a"])
        XCTAssertEqual(deferred, ["c", "d", "b", "a"])
        let stranger = await idsInFile(ref, beside: checkpointURL, deferredToEnd: ["x"])
        XCTAssertNil(stranger, "a song the file never had")
    }

    /// 挪过几首之后按位置一段一段读,和把整串重排一遍再切是一回事:挪的在记号上、在头尾、挨着,段跨过挪走的那截都一样。
    func testReadingByPositionMatchesReorderingTheWholeList() async throws {
        let checkpointURL = directory.appendingPathComponent("scrape-checkpoint.json")
        let ids = (0..<2_500).map { "song-\($0)" }
        let ref = ScrapeIDsFile.newRef(count: ids.count)
        XCTAssertTrue(ScrapeIDsFile.write(ids, ref: ref, beside: checkpointURL))
        for deferred in [[], ["song-0"], ["song-2499"], ["song-1000", "song-0", "song-1", "song-2499", "song-999", "song-1001"]] {
            let opened = await ScrapeIDsFile.openOffTheMain(ref, beside: checkpointURL, deferredToEnd: deferred)
            let pages = try XCTUnwrap(opened)
            let expected = ids.filter { !deferred.contains($0) } + deferred
            for size in [1_000, 777] {
                for start in stride(from: 0, to: ids.count, by: size) {
                    let range = start..<min(ids.count, start + size)
                    let part = await pages.ids(in: range)
                    XCTAssertEqual(part, Array(expected[range]), "\(deferred) \(range)")
                }
            }
        }
    }

    /// 内容还是原来的 JSON:以前的版本写的(斜杠带转义)这一版读得出,这一版写的以前的版本也读得出。
    func testTheIdsFileStaysReadableAcrossVersions() async throws {
        let checkpointURL = directory.appendingPathComponent("scrape-checkpoint.json")
        let ids = ["0f3a", "server/lantern/7", #"quote " and \ slash"#, "灯塔 🌊", "line\nbreak\tand \u{1}", ""]
        let older = ScrapeIDsFile.newRef(count: ids.count)
        try JSONEncoder().encode(WholeFilePayload(ids: ids)).write(to: directory.appendingPathComponent(older.name))
        let read = await idsInFile(older, beside: checkpointURL)
        XCTAssertEqual(read, ids)

        let newer = ScrapeIDsFile.newRef(count: ids.count)
        XCTAssertTrue(ScrapeIDsFile.write(ids, ref: newer, beside: checkpointURL))
        let data = try Data(contentsOf: directory.appendingPathComponent(newer.name))
        XCTAssertEqual(try JSONDecoder().decode(WholeFilePayload.self, from: data).ids, ids)
        let reread = await idsInFile(newer, beside: checkpointURL)
        XCTAssertEqual(reread, ids)
    }

    /// 断在半截、后面多出东西、个数不对、根本不是 id 文件:都不打开,不当成「就这些」。
    func testADamagedIdsFileIsNotOpened() async throws {
        let checkpointURL = directory.appendingPathComponent("scrape-checkpoint.json")
        let good = Data(#"{"ids":["a","b","c"]}"#.utf8)
        let cases: [(String, Data, Int)] = [
            ("cut inside an id", good.dropLast(4), 3), ("cut after an id", good.dropLast(2), 3),
            ("missing the last brace", good.dropLast(1), 3), ("trailing bytes", good + Data("x".utf8), 3),
            ("fewer than named", good, 4), ("more than named", good, 2), ("empty", Data(), 0),
            ("another document", Data(#"{"names":["a","b","c"]}"#.utf8), 3),
        ]
        for (label, data, count) in cases {
            let ref = ScrapeIDsFile.newRef(count: count)
            try data.write(to: directory.appendingPathComponent(ref.name))
            let pages = await ScrapeIDsFile.openOffTheMain(ref, beside: checkpointURL)
            XCTAssertNil(pages, label)
        }
    }

    /// 续跑时 id 文件是坏的:不接着刮、也不从头来,断点一个字节都不动;文件好了从原位置接着。
    func testADamagedIdsFileKeepsTheProgressOfAWholeLibraryRun() async throws {
        let fixture = try await makeFixture("wl-damaged", count: 7)
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { $0 >= 3 }
        let first = launch(fixture, YearSearchProbe())
        guard case .started = first.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await first.waitUntilScrapeIdle()
        VisibleSongIDPager.failsReadAt = nil
        let before = try Data(contentsOf: fixture.checkpointURL)
        let name = try XCTUnwrap(savedCheckpoint(fixture).largeIDs?.name)
        let fileURL = fixture.checkpointDirectory.appendingPathComponent(name)
        let whole = try Data(contentsOf: fileURL)
        try whole.dropLast(4).write(to: fileURL)

        let probe = YearSearchProbe()
        let second = launch(fixture, probe)
        defer { second.cancel() }
        second.resumePendingScrape(in: fixture.library)
        await second.waitUntilScrapeIdle()
        XCTAssertFalse(second.isScraping)
        XCTAssertTrue(second.hasPendingScrape)
        XCTAssertNil(second.lastCompletion)
        XCTAssertEqual(try Data(contentsOf: fixture.checkpointURL), before)
        let none = await probe.queries
        XCTAssertEqual(none, [])

        try whole.write(to: fileURL)
        second.resumePendingScrape(in: fixture.library)
        await second.waitUntilScrapeIdle()
        let rest = await probe.queries
        XCTAssertEqual(rest, fixture.titles(from: 3))
        XCTAssertEqual(second.lastCompletion?.processedSongCount, 7)
    }

    // MARK: 读不出来、写不成

    /// 曲库此刻读不出来不是「一首都不在了」:装得进一批的断点也原样留着,下次打开照样自动续,读得出来之后从原位置刮完。
    func testAnUnreadableLibraryKeepsASmallCheckpoint() async throws {
        let fixture = try await makeFixture("wl-small", count: 4)
        let before = try writeSmallCheckpoint(fixture, songIDs: fixture.ids, next: 2)
        VisibleSongIDPager.failsReadAt = { _ in true }
        for attempt in 1...2 {
            let probe = YearSearchProbe()
            let service = launch(fixture, probe)
            XCTAssertEqual(
                service.resumeInterruptedScrapeInForeground(in: fixture.library, isApplicationActive: true, isSafeModeActive: false),
                .resume, "launch \(attempt): a failed read is not a crash loop"
            )
            await service.waitUntilScrapeIdle()
            XCTAssertFalse(service.isScraping)
            XCTAssertTrue(service.hasPendingScrape)
            XCTAssertNil(service.lastCompletion)
            let saved = try savedCheckpoint(fixture)
            XCTAssertEqual(saved.songIDs, fixture.ids)
            XCTAssertEqual(saved.nextSongIndex, 2)
            let queries = await probe.queries
            XCTAssertEqual(queries, [])
        }
        try before.write(to: fixture.checkpointURL)
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        service.resumePendingScrape(in: fixture.library)
        await service.waitUntilScrapeIdle()
        XCTAssertEqual(try Data(contentsOf: fixture.checkpointURL), before, "the failed read does not touch the file")

        VisibleSongIDPager.failsReadAt = nil
        service.resumePendingScrape(in: fixture.library)
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles(from: 2))
        XCTAssertEqual(service.lastCompletion?.processedSongCount, 4)
        XCTAssertFalse(service.hasPendingScrape)
    }

    /// 读全了、断点里的歌确实一首都不在了,才清断点。
    func testACheckpointWithNoSongsLeftIsClearedOnlyAfterAFullRead() async throws {
        let fixture = try await makeFixture("wl-none", count: 4)
        _ = try writeSmallCheckpoint(fixture, songIDs: ["wl-gone-1", "wl-gone-2"], next: 0)
        let service = launch(fixture, YearSearchProbe())
        defer { service.cancel() }
        service.resumePendingScrape(in: fixture.library)
        await service.waitUntilScrapeIdle()
        XCTAssertFalse(service.hasPendingScrape)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkpointURL.path))
        XCTAssertNil(service.lastCompletion)
    }

    /// 新的一轮连范围都没读出来:没开始,上一轮留下的断点不受影响。
    func testANewRunThatCannotReadItsSongsLeavesTheOldCheckpointAlone() async throws {
        let fixture = try await makeFixture("wl-new-unreadable", count: 4)
        let before = try writeSmallCheckpoint(fixture, songIDs: fixture.ids, next: 1)
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        VisibleSongIDPager.failsReadAt = { _ in true }
        _ = service.scrapeMissingMetadata(in: fixture.library)
        await service.waitUntilScrapeIdle()
        XCTAssertFalse(service.isScraping)
        XCTAssertNil(service.activeRunID)
        XCTAssertNil(service.lastCompletion, "nothing was scraped, nothing is reported as done")
        XCTAssertTrue(service.hasPendingScrape)
        XCTAssertEqual(try Data(contentsOf: fixture.checkpointURL), before)
        let queries = await probe.queries
        XCTAssertEqual(queries, [])
    }

    /// 整库的 id 文件写不成(盘满):这一轮不开始,不拿整串 id 占着内存硬刮;上一轮的断点不动,能写了再点一次照常走完。
    func testAWholeLibraryRunDoesNotStartWhenItsIDsCannotBeWritten() async throws {
        let fixture = try await makeFixture("wl-no-room", count: 7)
        let before = try writeSmallCheckpoint(fixture, songIDs: Array(fixture.ids.prefix(2)), next: 1)
        VisibleSongIDPager.batchSize = 3
        ScrapeIDsFile.failsWrite = { true }
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        _ = service.scrapeMissingMetadata(in: fixture.library)
        await service.waitUntilScrapeIdle()
        XCTAssertFalse(service.isScraping)
        XCTAssertNil(service.lastCompletion)
        XCTAssertTrue(service.hasPendingScrape, "the earlier run can still be resumed")
        XCTAssertEqual(try Data(contentsOf: fixture.checkpointURL), before)
        XCTAssertTrue(idsFiles(fixture).isEmpty)
        let none = await probe.queries
        XCTAssertEqual(none, [])

        ScrapeIDsFile.failsWrite = nil
        guard case .started = service.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles())
        XCTAssertTrue(idsFiles(fixture).isEmpty)
    }

    /// 等用户回答嵌歌词的确认时,整库的 id 文件还没有断点指向它:别的一轮清旧文件不能带走它;点了取消才删,点了继续由断点接手。
    func testTheIDsOfARunWaitingForConfirmationSurviveCleanupAndGoWithACancel() async throws {
        let defaults = UserDefaults.standard
        let keys = [EmbeddedLyricsCopyPolicy.modeDefaultsKey, MusicScraperService.sidecarLyricsWriteEnabledKey,
                    MusicScraperService.batchLyricsEmbeddingAcknowledgedKey]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        var settings = ScraperSettings.load()
        settings.fieldRules = ScrapeFieldRules()
        settings.save()
        EmbeddedLyricsCopyPolicy.setMode(.alongside)
        defaults.set(true, forKey: MusicScraperService.sidecarLyricsWriteEnabledKey)
        defaults.removeObject(forKey: MusicScraperService.batchLyricsEmbeddingAcknowledgedKey)

        let fixture = try await makeFixture("wl-confirm", count: 7)
        VisibleSongIDPager.batchSize = 3
        let service = launch(fixture, YearSearchProbe())
        defer { service.cancel() }
        XCTAssertEqual(service.scrapeMissingMetadata(in: fixture.library), .awaitingConfirmation)
        await service.waitUntilScrapeIdle()
        XCTAssertEqual(service.pendingLyricsEmbeddingConfirmation?.songCount, 7)
        XCTAssertFalse(service.hasPendingScrape, "no checkpoint before the user agrees")
        let prepared = idsFiles(fixture)
        XCTAssertEqual(prepared.count, 1)
        ScrapeIDsFile.enqueueRemoval(beside: fixture.checkpointURL, keeping: nil)
        await ScrapeIDsFile.waitUntilIdle()
        XCTAssertEqual(idsFiles(fixture), prepared, "another run's cleanup leaves it alone")
        service.resolveLyricsEmbeddingConfirmation(.cancel)
        await ScrapeIDsFile.waitUntilIdle()
        XCTAssertEqual(idsFiles(fixture), [])

        XCTAssertEqual(service.scrapeMissingMetadata(in: fixture.library), .awaitingConfirmation)
        await service.waitUntilScrapeIdle()
        let agreed = idsFiles(fixture)
        service.resolveLyricsEmbeddingConfirmation(.skipEmbedding)
        XCTAssertTrue(service.isScraping)
        let saved = try savedCheckpoint(fixture)
        XCTAssertEqual([saved.largeIDs?.name].compactMap { $0 }, agreed, "the checkpoint names the prepared file")
        service.cancel()
        await ScrapeIDsFile.waitUntilIdle()
        XCTAssertEqual(idsFiles(fixture), [])
    }

    /// 页面上那一列的 id 文件写不成:盘上仍是上一份完整的断点,从不出现指向缺失文件的断点;能写之后同一轮接着刮并补上断点。
    func testAnIdsFileThatCannotBeWrittenNeverLeavesACheckpointPointingAtIt() async throws {
        let fixture = try await makeFixture("wl-write-fails", count: 7)
        let before = try writeSmallCheckpoint(fixture, songIDs: Array(fixture.ids.prefix(2)), next: 1)
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { $0 >= 3 }
        ScrapeIDsFile.failsWrite = { true }
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        guard case .started = service.scrapeMissingMetadata(songIDs: fixture.ids, in: fixture.library)
        else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        XCTAssertEqual(service.processedCount, 3, "the run goes on without a durable checkpoint")
        XCTAssertEqual(try Data(contentsOf: fixture.checkpointURL), before)
        XCTAssertTrue(idsFiles(fixture).isEmpty)

        ScrapeIDsFile.failsWrite = nil
        service.idsPublicationRetryAt = 0
        VisibleSongIDPager.failsReadAt = { $0 >= 6 }
        service.resumePendingScrape(in: fixture.library)
        await service.waitUntilScrapeIdle()
        let saved = try savedCheckpoint(fixture)
        let ref = try XCTUnwrap(saved.largeIDs)
        XCTAssertEqual(saved.nextSongIndex, 6)
        XCTAssertEqual(service.scrapeCheckpoint?.songIDs, [], "once the file is written the run reads from it")
        let written = await idsInFile(ref, beside: fixture.checkpointURL)
        XCTAssertEqual(written, fixture.ids, "the named file is there and complete")

        VisibleSongIDPager.failsReadAt = nil
        service.resumePendingScrape(in: fixture.library)
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles(), "every song once across the three legs")
        XCTAssertEqual(service.lastCompletion?.processedSongCount, 7)
        XCTAssertTrue(idsFiles(fixture).isEmpty)
    }

    /// 封面阶段的范围读不出来时答 nil,不是「没有专辑」;读得出来时跨批也给全。
    func testTheArtworkScopeTellsUnreadableFromEmpty() async throws {
        let fixture = try await makeFixture("wl-artwork", count: 7)
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { $0 >= 3 }
        let unreadable = await MusicScraperService.artworkScope(
            of: [], orSongIDs: .memory(fixture.ids), in: fixture.library, keepsAlbum: { _ in true }, keepsArtist: { _ in true }
        )
        XCTAssertNil(unreadable)
        VisibleSongIDPager.failsReadAt = nil
        let read = await MusicScraperService.artworkScope(
            of: [], orSongIDs: .memory(fixture.ids), in: fixture.library, keepsAlbum: { _ in true }, keepsArtist: { _ in true }
        )
        let scope = try XCTUnwrap(read)
        XCTAssertEqual(scope.albums.map(\.title), ["Album 0"])
        XCTAssertEqual(scope.artists.map(\.name), ["Solo Artist"])
        let unchecked = await MusicScraperService.artworkScope(
            of: [], orSongIDs: .memory(fixture.ids), in: fixture.library,
            keepsAlbum: { _ in throw LibraryCatalogReaderError.unavailable }, keepsArtist: { _ in true }
        )
        XCTAssertNil(unchecked, "an album that cannot be checked is not an album without a cover")
    }

    /// 「补缺失」挑专辑:名下有歌带着封面的算已经有,一首都没有的要补;目录答不了时抛错,不当成「没有封面」。
    func testTheAlbumArtworkCheckTellsUnreadableFromMissing() async throws {
        let suffix = UUID().uuidString
        var songs = (0..<4).map { song($0, missingYear: false) }
        for index in songs.indices { songs[index].albumTitle = (index < 2 ? "Covered " : "Bare ") + suffix }
        songs[1].coverArtFileName = "/Music/wl/cover.jpg"
        let (library, _) = try makeTwin("wl-album-art", songs: songs)
        await library.waitForCatalogMirror()
        let albums = library.catalogAlbums()
        let covered = try XCTUnwrap(albums.first { $0.title == "Covered " + suffix })
        let bare = try XCTUnwrap(albums.first { $0.title == "Bare " + suffix })
        let coveredHasArtwork = try await MusicScraperService.albumHasArtwork(covered.id, in: library)
        XCTAssertTrue(coveredHasArtwork)
        let bareHasArtwork = try await MusicScraperService.albumHasArtwork(bare.id, in: library)
        XCTAssertFalse(bareHasArtwork)

        library.catalogHost?.mirror.setReadable(false)
        do {
            let answer = try await MusicScraperService.albumHasArtwork(bare.id, in: library)
            XCTFail("an unreadable catalog must not answer, got \(answer)")
        } catch {
            XCTAssertEqual(error as? LibraryCatalogReaderError, .unavailable)
        }
    }

    // MARK: 还在读歌的时候停下

    /// 还没轮到就停下的几轮一次都不读曲库(测试里那时目录可能已经删了,读了就报 I/O 错误);没停的那一轮照常读。
    func testRunsStoppedBeforeTheirFirstTurnNeverReadTheCatalog() async throws {
        let fixture = try await makeFixture("wl-stop-first", count: 4)
        let songs = fixture.library.catalogScopedSongs(.visibleMusic)
        XCTAssertEqual(songs.map(\.id), fixture.ids)
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        let reads = Tally()
        VisibleSongIDPager.failsReadAt = { _ in
            reads.count += 1
            return false
        }
        for _ in 0..<2 {
            guard case .started = service.scrapeMissingMetadata(songs: songs, in: fixture.library) else { return XCTFail("not started") }
            service.cancel()
            guard case .started = service.scrapeMissingMetadata(songIDs: fixture.ids, in: fixture.library)
            else { return XCTFail("not started") }
            service.cancel()
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(reads.count, 0, "a stopped run has no use for the catalog")

        guard case .started = service.scrapeMissingMetadata(songs: songs, in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        XCTAssertEqual(reads.count, 1, "the run that was not stopped does read")
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles())
    }

    /// 正读着的时候点停止:读回来的作废,不会自己开始。
    func testStoppingInTheMiddleOfAReadDiscardsWhatItReturns() async throws {
        let fixture = try await makeFixture("wl-cancel-mid", count: 4)
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        let reads = Tally()
        VisibleSongIDPager.failsReadAt = { _ in
            reads.count += 1
            service.cancel()
            return false
        }
        guard case .started = service.scrapeMissingMetadata(songIDs: fixture.ids, in: fixture.library)
        else { return XCTFail("not started") }
        for _ in 0..<500 where reads.count == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(reads.count, 1, "the read had begun when the run was stopped")
        XCTAssertFalse(service.isScraping, "the late read does not start anything")
        XCTAssertFalse(service.hasPendingScrape)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkpointURL.path))
        let queries = await probe.queries
        XCTAssertEqual(queries, [])
    }

    /// 歌还没读出来就点停止:迟到的结果作废,不会自己开始;马上再点一次只有新的那一轮。
    func testStoppingWhileTheSongsAreBeingReadDiscardsTheStaleResult() async throws {
        let fixture = try await makeFixture("wl-cancel", count: 7)
        VisibleSongIDPager.batchSize = 3
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        _ = service.scrapeMissingMetadata(in: fixture.library)
        XCTAssertTrue(service.isScraping)
        XCTAssertEqual(service.scrapeMissingMetadata(in: fixture.library), .busy)
        service.cancel()
        XCTAssertFalse(service.isScraping)
        XCTAssertFalse(service.hasPendingScrape)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(service.isScraping, "the late read does not start anything")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkpointURL.path))

        _ = service.scrapeMissingMetadata(in: fixture.library)
        service.cancel()
        guard case .started(let runID, _) = service.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles(), "one run, every song once")
        XCTAssertEqual(service.lastCompletion?.runID, runID)
    }

    /// 歌还没读出来就离开前台:请求留着,回来重新读,仍是同一轮。
    func testLeavingTheForegroundWhileTheSongsAreBeingReadResumesTheSameRun() async throws {
        let fixture = try await makeFixture("wl-scene", count: 7)
        VisibleSongIDPager.batchSize = 3
        let probe = YearSearchProbe()
        let service = launch(fixture, probe)
        defer { service.cancel() }
        guard case .started(let runID, _) = service.scrapeMissingMetadata(in: fixture.library) else { return XCTFail("not started") }
        service.pauseForSceneTransition()
        XCTAssertFalse(service.isScraping)
        XCTAssertTrue(service.hasPendingScrape)
        service.resumeAfterSceneTransition(in: fixture.library)
        XCTAssertTrue(service.isScraping)
        await service.waitUntilScrapeIdle()
        let queries = await probe.queries
        XCTAssertEqual(queries, fixture.titles())
        XCTAssertEqual(service.lastCompletion?.runID, runID)
        XCTAssertFalse(service.hasPendingScrape)
    }

    // MARK: 大曲库

    /// 整库的 id 从目录流进文件,再一批一批读成歌:核对每首恰好一次、先后不变、没有一批超过上限,重新打开后能从中间接着读。
    /// 平常 5,001 首;量大曲库时:
    ///   TEST_RUNNER_PRIMUSE_HARNESS_SONGS=200000 xcodebuild test … -only-testing:PrimuseTests/WholeLibraryScrapeTests/testWholeLibraryIDsAtScale
    /// 用时、占用、主线程间隔只打印(`SCRAPE_IDS` 那一行)、不设线:Debug 与模拟器上的数不能当成用户的。
    func testWholeLibraryIDsAtScale() async throws {
        let cap = LibraryScale.maxMaterializedRows
        let requested = Int(ProcessInfo.processInfo.environment["PRIMUSE_HARNESS_SONGS"] ?? "") ?? 0
        let count = min(1_000_000, max(cap + 1, requested))
        let library = makeLibrary()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for start in stride(from: 0, to: count, by: 2_000) {
            // id 与 App 里的一样长(32 个十六进制字符):短的存在字符串自己里面,量不出占用。
            let rows = (start..<min(count, start + 2_000)).map { song($0, missingYear: false, id: String(format: "%032x", $0)) }
            let prepared = await library.prepareIncomingSongsOffMain(rows)
            library.addSongs(prepared, affectedSourceIDs: [Self.sourceA], mergeServerCatalogRows: false, indexMaintenance: .deferredIncremental)
            _ = await host.catchUpWithQueuedWrites()
        }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let catalog = try XCTUnwrap(host.mirror.caughtUpCatalog)
        let expected = try await Task.detached {
            var hasher = Hasher()
            try catalog.forEachSongIdentity(.visibleMusic) { _, id, _ in
                hasher.combine(id)
                return true
            }
            return hasher.finalize()
        }.value

        let checkpointURL = directory.appendingPathComponent("scrape-checkpoint.json")
        let load = LoadWatch()
        let started = ContinuousClock.now
        let selected = await library.visibleMusicScrapeIDs(beside: checkpointURL)
        let selectedAt = ContinuousClock.now
        let selecting = load.lap()
        let list = try XCTUnwrap(selected)
        let ref = try XCTUnwrap(list.pages?.ref)
        XCTAssertEqual(list.count, count)
        XCTAssertEqual(list.inMemory, [])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(ref.name).path)

        var feed = ScrapeSongFeed(pendingSongs: [], idList: list, library: library, resumeIndex: 0)
        var hasher = Hasher()
        var visited = 0, batchSizes: [Int] = []
        while let song = await feed.next() {
            if let batch = feed.takeNewBatch() { batchSizes.append(batch.count) }
            hasher.combine(song.id)
            visited += 1
            // 真的刮削每首都要等网络;这里隔一会儿让一次,量到的才是读一批本身。
            if visited.isMultiple(of: 40) { await Task.yield() }
        }
        let fedAt = ContinuousClock.now
        let feeding = load.lap()
        XCTAssertFalse(feed.failed)
        XCTAssertEqual(visited, count)
        XCTAssertEqual(hasher.finalize(), expected, "every song once, in library order")
        XCTAssertEqual(batchSizes.count, (count + cap - 1) / cap)
        XCTAssertLessThanOrEqual(batchSizes.max() ?? 0, cap)

        let openingAt = ContinuousClock.now
        let reopened = await ScrapeIDsFile.openOffTheMain(ref, beside: checkpointURL)
        let openedAt = ContinuousClock.now
        let opening = load.lap()
        load.stop()
        let middle = count / 2
        let resumed = await reopened?.ids(in: middle..<min(count, middle + 10))
        let direct = await list.ids(in: middle..<min(count, middle + 10))
        XCTAssertNotNil(resumed)
        XCTAssertEqual(resumed, direct)

        func ms(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Int { Int((end - start) / .milliseconds(1)) }
        let line = "SCRAPE_IDS songs=\(count) fileBytes=\((attributes[.size] as? Int) ?? 0) batches=\(batchSizes.count) "
            + "select=\(ms(started, selectedAt))ms[\(selecting)] feed=\(ms(selectedAt, fedAt))ms[\(feeding)] "
            + "reopen=\(ms(openingAt, openedAt))ms[\(opening)]"
        plog(line)
        print(line)
    }
}

/// 一段一段地量:主线程上两次应声之间最长隔了多久,进程占用的起点、峰值和终点。
@MainActor
private final class LoadWatch {
    private final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: UInt64 = 0
        private var stopped = false
        var isStopped: Bool { lock.withLock { stopped } }
        func note(_ now: UInt64) { lock.withLock { bytes = max(bytes, now) } }
        func take(restartingAt now: UInt64) -> UInt64 {
            lock.withLock {
                defer { bytes = now }
                return max(bytes, now)
            }
        }
        func stop() { lock.withLock { stopped = true } }
    }

    private let peak = Peak()
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var lastAnswer = ContinuousClock.now
    private var longestGap = Duration.zero
    private var startBytes = LoadWatch.footprint()

    init() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.answer() } }
        timer.activate()
        let peak = self.peak
        Thread.detachNewThread {
            while !peak.isStopped {
                peak.note(LoadWatch.footprint())
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    private func answer() {
        let now = ContinuousClock.now
        longestGap = max(longestGap, now - lastAnswer)
        lastAnswer = now
    }

    /// 上一次到现在这一段的结果,并从现在起另算一段。
    func lap() -> String {
        answer()
        let now = Self.footprint()
        let top = peak.take(restartingAt: now)
        defer { (startBytes, longestGap) = (now, .zero) }
        func mb(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
        return "maxMainGap=\(Int(longestGap / .milliseconds(1)))ms footprintMB=\(mb(startBytes))/\(mb(top))/\(mb(now))"
    }

    func stop() {
        timer.cancel()
        peak.stop()
    }

    nonisolated private static func footprint() -> UInt64 { LibraryTestMemoryMeasurement.physFootprintBytes() ?? 0 }
}

/// 记下搜过哪些歌名,一律答「没有结果」;`isOffline` 时每次都超时。
private actor YearSearchProbe: MusicScraper {
    let type = MusicScraperType.itunes
    private let isOffline: Bool
    private(set) var queries: [String] = []
    init(isOffline: Bool = false) { self.isOffline = isOffline }
    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        queries.append(query)
        if isOffline { throw URLError(.timedOut) }
        return .empty(.itunes)
    }
    func getDetail(externalId: String) async throws -> ScraperDetail? { nil }
    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] { [] }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }
}
