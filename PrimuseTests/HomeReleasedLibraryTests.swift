import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 6c 单元 4 U1a:首页在歌曲模型放掉之后从曲库目录读的东西,与模型在内存里时相同,不装模型、不读整库数组。
@MainActor
final class HomeReleasedLibraryTests: LibraryReleasedTwinTestCase {
    /// 顶部封面、最近添加(歌与专辑)从目录算的与从整库数组算的相同;最近播放(S6)、「这一首是不是有声或环境音」、
    /// 常听的艺人,真放掉之后答出与装着时相同的。
    ///
    /// 「没读整库数组」:`recentlyPlayedSongs`、`nonMusicSongIDs` 的读不在诊断里(S8 第 1 项还没做),
    /// 所以这里另外断言放掉之后的答案与装着时的相同 —— 读到空数组就对不上。
    func testHomeHighlightsRecentAndTopArtistsAnswerFromTheCatalogWhileReleased() async throws {
        let songs = Self.fixture(prefix: "home-released")
        let (library, _) = try makeLaunchedTwin("home-released", songs: songs)
        await assertShadowMatches(library, "fixture")
        for song in [songs[4], songs[10], songs[1], songs[16], songs[0]] {
            library.recordPlayback(of: song.id)
        }
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let seeds = HomeHeroCarouselSeeds(prepared: nil, dayStamp: 20_261_127)
        let albumLimit = 12

        // 模型在内存里:数组那一路(同 `scheduleLibraryHighlightsRefresh` 的后备)。
        let music = library.musicSongs
        let recentLoaded = await HomeView.recentMusicSongs(limit: 30, library: library)
        XCTAssertEqual(recentLoaded?.map(\.id), library.recentlyPlayedSongs(limit: 30).map(\.id))
        XCTAssertFalse(recentLoaded?.isEmpty ?? true)
        let latestFromArrays = CarPlayListSelection.firstSorted(music.indices, limit: 60) {
            music[$0].dateAdded > music[$1].dateAdded
        }.map { music[$0] }
        let heroFromArrays = HomeView.makeHeroCoverSongs(
            musicCandidates: music, latestAdded: latestFromArrays, recentSongs: recentLoaded ?? [],
            playedAlbumKeys: [], seeds: seeds
        )
        let tilesFromArrays = HomeView.makeRecentlyAddedAlbumTiles(
            songs: library.visibleSongs, albums: library.visibleAlbums, limit: albumLimit, includingExternalSongs: false
        )
        func fromCatalog(recent: [Song]) async throws -> HomeView.CatalogLibraryHighlights {
            try await HomeView.catalogLibraryHighlights(
                reader: reader, cachedLatestAdded: nil, cachedAlbumTiles: nil, recentSongs: recent,
                playedAlbumKeys: [], seeds: seeds, albumLimit: albumLimit, includingExternalSongs: false
            )
        }
        let loaded = try await fromCatalog(recent: recentLoaded ?? [])
        XCTAssertEqual(loaded.latestAdded.map(\.id), latestFromArrays.map(\.id), "recently added songs")
        XCTAssertEqual(loaded.heroCurrent.map(\.id), heroFromArrays.current.map(\.id), "hero covers")
        XCTAssertEqual(loaded.heroNext.map(\.id), heroFromArrays.next.map(\.id), "tomorrow's hero covers")
        XCTAssertEqual(loaded.albumTiles, tilesFromArrays, "recently added albums")
        let chapter = songs[10]
        let nonMusicLoaded = await HomeView.isNonMusic(chapter.id, library: library)
        let musicLoaded = await HomeView.isNonMusic(songs[0].id, library: library)
        XCTAssertEqual(nonMusicLoaded, true)
        XCTAssertEqual(musicLoaded, false)
        let names = ["Ada", "Artist 2", "Narrator"]
        let topLoaded = try await HomeView.catalogTopArtists(reader: reader, historyNames: names, limit: 6).map(\.id)

        let before = try await releaseForReal(library)
        let recentReleased = await HomeView.recentMusicSongs(limit: 30, library: library)
        XCTAssertEqual(recentReleased?.map(\.id), recentLoaded?.map(\.id), "recent songs from the catalog")
        let released = try await fromCatalog(recent: recentReleased ?? [])
        XCTAssertEqual(released.latestAdded.map(\.id), loaded.latestAdded.map(\.id))
        XCTAssertEqual(released.heroCurrent.map(\.id), loaded.heroCurrent.map(\.id))
        XCTAssertEqual(released.heroNext.map(\.id), loaded.heroNext.map(\.id))
        XCTAssertEqual(released.albumTiles, loaded.albumTiles)
        let nonMusicReleased = await HomeView.isNonMusic(chapter.id, library: library)
        let musicReleased = await HomeView.isNonMusic(songs[0].id, library: library)
        XCTAssertEqual(nonMusicReleased, nonMusicLoaded)
        XCTAssertEqual(musicReleased, musicLoaded)
        let topReleased = try await HomeView.catalogTopArtists(reader: reader, historyNames: names, limit: 6).map(\.id)
        XCTAssertEqual(topReleased, topLoaded)
        XCTAssertTrue(HomeView.refreshesFromTheCatalog(library), "Home refreshes from the catalog while released")
        assertNoLoadAndNoArrayRead(library, since: before, "Home inputs while released")
    }

    func testRecentAlbumTilesContinuePastNewerBooksAndKeepStableTies() async throws {
        let fixture = Self.fixture(prefix: "home-pages")
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let songs = (0..<150).map { index -> Song in
            let book = index < 75
            var song = fixture[book ? 10 : 0]
            song.id = "home-pages-\(index)"
            song.albumTitle = "Album \(index)"
            song.filePath = book ? "/Books/\(index)/1.m4b" : "/Music/\(index)/1.flac"
            song.dateAdded = date
            song.serverDateAdded = date.addingTimeInterval(book ? 100 : 0)
            song.serverAlbumDateAdded = index == 90 ? date.addingTimeInterval(50) : nil
            song.isExternal = index == 90
            return song
        }
        let (library, _) = try makeLaunchedTwin("home-pages", songs: songs)
        await assertShadowMatches(library, "mixed titles")
        XCTAssertEqual(library.musicSongs.count, 75)
        XCTAssertEqual(library.visibleAlbums.count, 75)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        for includeExternal in [false, true] {
            let expected = HomeView.makeRecentlyAddedAlbumTiles(
                songs: library.visibleSongs, albums: library.visibleAlbums, limit: 12, includingExternalSongs: includeExternal
            )
            let result = try await HomeView.catalogLibraryHighlights(
                reader: reader, cachedLatestAdded: nil, cachedAlbumTiles: nil, recentSongs: [],
                playedAlbumKeys: [], seeds: HomeHeroCarouselSeeds(prepared: nil, dayStamp: 20_261_228),
                albumLimit: 12, includingExternalSongs: includeExternal
            )
            XCTAssertEqual(result.latestAdded.map(\.id), Array(library.musicSongs.prefix(60)).map(\.id))
            XCTAssertEqual(result.albumTiles.count, 12)
            XCTAssertEqual(result.albumTiles, expected)
        }
    }

    /// 每放完一首歌「近期放过的」就变一次,首页要重挑顶部封面:曲库没变时不再为它把整库走一遍,挑出来的与走一遍的相同;
    /// 曲库变了(哪怕只改一首)照旧走。
    func testPlayingASongRepicksTheHeroCoversWithoutWalkingTheLibrary() async throws {
        let songs = Self.fixture(prefix: "home-repick")
        let (library, _) = try makeLaunchedTwin("home-repick", songs: songs)
        await assertShadowMatches(library, "fixture")
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let path = try XCTUnwrap(library.lookupOutsideTheModel?.catalog.path)
        let seeds = HomeHeroCarouselSeeds(prepared: 7, dayStamp: 20_261_223)
        HomeView.highlightWalksForTesting.withLock { $0 = [] }
        defer { HomeView.highlightWalksForTesting.withLock { $0 = nil } }
        func walks() -> Int { (HomeView.highlightWalksForTesting.withLock { $0 } ?? []).filter { $0 == path }.count }
        func highlights(
            played: Set<String>, reusing base: HomeView.CatalogLibraryHighlights?
        ) async throws -> HomeView.CatalogLibraryHighlights {
            try await HomeView.catalogLibraryHighlights(
                reader: reader, cachedLatestAdded: base?.latestAdded, cachedAlbumTiles: base?.albumTiles, recentSongs: [],
                playedAlbumKeys: played, seeds: seeds, albumLimit: 12, includingExternalSongs: false
            )
        }
        let base = try await highlights(played: [], reusing: nil)
        XCTAssertEqual(walks(), 1)
        let albums = Set(library.musicSongs.compactMap(HomeView.heroAlbumKey)).sorted()
        XCTAssertGreaterThan(albums.count, 1, "fixture")
        for played in [Set(albums.prefix(1)), Set(albums.suffix(1)), Set(albums)] {
            let before = walks()
            let repicked = try await highlights(played: played, reusing: base)
            XCTAssertEqual(walks(), before, "the library did not change")
            let walked = try await highlights(played: played, reusing: nil)
            XCTAssertEqual(walks(), before + 1)
            XCTAssertEqual(repicked.heroCurrent, walked.heroCurrent)
            XCTAssertEqual(repicked.heroNext, walked.heroNext)
            XCTAssertEqual(repicked.latestAdded, walked.latestAdded)
            XCTAssertEqual(repicked.albumTiles, walked.albumTiles)
        }

        var changed = try XCTUnwrap(library.storedSong(id: songs[0].id))
        changed.trackNumber = 90
        library.replaceSongs([changed])
        await library.waitForCatalogMirror()
        let before = walks()
        _ = try await highlights(played: [], reusing: base)
        XCTAssertEqual(walks(), before + 1, "a changed library is read again")
    }

    /// 重新打开 App、曲库没变时,「开始听」用上次点亮的结果,不再把整库走一遍;曲库变了照常重新点亮。
    func testRelaunchReusesTheLightingOfAnUnchangedLibrary() async throws {
        let suite = "RelaunchLighting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: ListeningIntentService.aiCurationKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let (library, _) = try makeLaunchedTwin("relit", songs: Self.fixture(prefix: "relit"))
        await assertShadowMatches(library, "fixture")

        let noon = try XCTUnwrap(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        func launch(at now: Date) async throws -> ListeningIntentAvailability {
            let service = ListeningIntentService(defaults: defaults)
            service.refresh(library: library, now: now)
            for _ in 0..<500 where service.availability == nil { try await Task.sleep(for: .milliseconds(10)) }
            // 停掉这个服务之后的重算,免得它在下一次「启动」时还在写。
            defer { service.setRefreshSuspended(true, for: .applicationBackground) }
            return try XCTUnwrap(service.availability)
        }
        let first = try await launch(at: noon)
        let second = try await launch(at: noon.addingTimeInterval(60))
        XCTAssertEqual(second, first, "the first lighting, not a new walk")

        // 刚打开就切了标签页:那一趟取消、停稳后重来,同样用上次的。
        let interrupted = ListeningIntentService(defaults: defaults)
        interrupted.refresh(library: library, now: noon.addingTimeInterval(90))
        interrupted.setRefreshSuspended(true, for: .tabSwitch)
        interrupted.setRefreshSuspended(false, for: .tabSwitch)
        for _ in 0..<500 where interrupted.availability == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(interrupted.availability, first, "a switched tab does not cost a walk")
        interrupted.setRefreshSuspended(true, for: .applicationBackground)

        var song = try XCTUnwrap(library.storedSong(id: "relit-blue-3"))
        song.genre = "Jazz"
        library.replaceSongs([song])
        await library.waitForCatalogMirror()
        let third = try await launch(at: noon.addingTimeInterval(120))
        XCTAssertGreaterThan(third.computedAt.timeIntervalSince(first.computedAt), 60, "the library changed")
        XCTAssertNotEqual(third.songCounts, first.songCounts)
    }

    /// 机器热着时自动的重算往后排;用户自己动了「用 AI 整理」的开关不排队,马上重新点亮。
    func testAUserChangeIsRelitWhileTheDeviceIsHot() async throws {
        let suite = "HotLighting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (library, _) = try makeLaunchedTwin("hot-lit", songs: Self.fixture(prefix: "hot-lit"))
        await assertShadowMatches(library, "fixture")
        let service = ListeningIntentService(defaults: defaults)
        service.refresh(library: library)
        for _ in 0..<500 where service.availability == nil { try await Task.sleep(for: .milliseconds(10)) }
        let first = try XCTUnwrap(service.availability)

        LibraryPasses.gate.update { $0.isHot = true }
        defer {
            service.setRefreshSuspended(true, for: .applicationBackground)
            LibraryPasses.gate.update { $0.isHot = false }
        }
        service.setAICurationEnabled(false)
        for _ in 0..<500 where service.availability == first { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotEqual(service.availability, first)
    }

    /// 曲库说可读、这一次却没读出来:「最近添加的专辑」和意图的「查看歌曲」答 nil(页面接着转圈、隔一会儿再读),不答「没有」;
    /// 首页的意图自己隔一会儿再点亮,不等曲库下一次变化 —— 以前一直停在占位上。
    func testUnreadableHomePagesAreNotEmptyAndRecoverByThemselves() async throws {
        let (library, _) = try makeLaunchedTwin("home-unreadable", songs: Self.fixture(prefix: "home-unreadable"))
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        let suite = "HomeUnreadable.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: ListeningIntentService.aiCurationKey)
        let service = ListeningIntentService(defaults: defaults)
        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }
        host.mirror.setReadable(false)
        defer { host.mirror.setReadable(true) }
        try await settle { !host.revisions.isReadable }
        host.revisions.setReadable(true)

        let albums = await RecentlyAddedAlbumsView.read(library, includesExternal: true)
        XCTAssertNil(albums)
        let songs = await service.matchingSongIDs(for: .builtIn(.anything), library: library)
        XCTAssertNil(songs)
        service.refresh(library: library)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(service.availability)

        host.mirror.setReadable(true)
        try await settle { service.availability != nil }
        XCTAssertNotNil(service.availability, "lit without another library change")
        let readAlbums = await RecentlyAddedAlbumsView.read(library, includesExternal: true)
        XCTAssertFalse(try XCTUnwrap(readAlbums).isEmpty)
        let readSongs = await service.matchingSongIDs(for: .builtIn(.anything), library: library)
        XCTAssertGreaterThan(try XCTUnwrap(readSongs).total, 0)
    }

    /// 自由版首页的「全部」页算到一半就离开:不把算了一半(或一张都没有)的当成整组记住;回来重新算,给出整组。
    func testALeftFreeformPageDoesNotKeepAHalfResolvedGroup() async throws {
        let (library, _) = try makeLaunchedTwin("home-freeform", songs: Self.fixture(prefix: "home-freeform"))
        await assertShadowMatches(library, "fixture")
        let group = SmartPlaylistRuleGroup(rules: [], combinator: .and)
        let entries = (1...3).map { index in
            HomeFreeformCuratedEntry(id: "entry-\(index)", kind: .customRule, targetID: "custom-\(index)", title: "Shelf \(index)", ruleGroup: group)
        }
        let left = Task { @MainActor in
            await HomeFreeformSliceDetailView.curatedItems(entries, sortOrder: .title, library: library)
        }
        left.cancel()
        let nothing = await left.value
        XCTAssertNil(nothing, "leaving is not an empty group")
        let back = await HomeFreeformSliceDetailView.curatedItems(entries, sortOrder: .title, library: library)
        XCTAssertEqual(back?.count, entries.count)
    }

    /// 启动时首页先摆出上次的样子,那会儿目录还读不了:自由版的一块读出来的空不当成「没有」(那样这一块就一直不见了),
    /// 能读了再来给出内容;不读目录的内容照旧给。
    func testAFreeformBlockIsNotEmptyBeforeTheCatalogCanBeRead() async throws {
        let songs = Self.fixture(prefix: "home-block")
        let (library, _) = try makeLaunchedTwin("home-block", songs: songs)
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        let store = RadioStationsStore(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent("home-block-\(UUID().uuidString).json"))
        let group = SmartPlaylistRuleGroup(rules: [], combinator: .and)
        let added = HomeFreeformBlock(title: "Fresh", source: .dynamicFeed(.recentlyAddedSongs))
        let curated = HomeFreeformBlock(title: "Shelf", source: .curatedGroup(entries: [
            HomeFreeformCuratedEntry(id: "entry-1", kind: .customRule, targetID: "custom-1", title: "Shelf 1", ruleGroup: group),
        ]))
        func answer(_ block: HomeFreeformBlock, _ snapshot: HomeFreeformSnapshotContext = .init()) async -> HomeFreeformResolvedBlock? {
            await HomeFreeformBlockSectionView.answer(block, library: library, snapshot: snapshot, books: nil, radioStore: store)
        }
        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition())
        }
        host.mirror.setReadable(false)
        defer { host.mirror.setReadable(true) }
        try await settle { library.isWaitingForTheCatalog }

        let early = await answer(added)
        XCTAssertNil(early, "nothing read yet is not \"no songs\"")
        let earlyGroup = await answer(curated)
        XCTAssertNil(earlyGroup, "a shelf is not \"0 songs\" either")
        var saved = HomeFreeformSnapshotContext()
        saved.recentlyAddedSongs = Array(songs.prefix(2))
        let shown = await answer(added, saved)
        XCTAssertEqual(shown?.items.count, 2, "what the saved home already has is shown at once")

        host.mirror.setReadable(true)
        try await settle { !library.isWaitingForTheCatalog }
        let ready = await answer(added)
        XCTAssertFalse(try XCTUnwrap(ready).items.isEmpty)
        let readyGroup = await answer(curated)
        XCTAssertEqual(readyGroup?.items.count, 1)
    }

    /// 换了一次刷新(调用方的 Task 被取消)时,整库那一趟停下、抛 `CancellationError`,不交回半截的结果。
    /// 两条池读连接先被占着,取消落在这一趟排队等连接的时候;放开后它一开头就看到取消。
    /// 改之前:遍历看不到取消,照样走完整库、交回结果。
    ///
    /// 占着的必须是这一趟会读的那一份目录:启动后分组配置可能还在应用(冻结读、重建、解冻,见 `applyConfiguration`),
    /// 那时冻结视图是另一个连接池,占着它挡不住读实时目录的这一趟。所以每一轮先等读没冻结,跑完核对这期间没冻结过、
    /// 给出的仍是同一份目录才算数,不然再来一轮。
    func testCancelledHighlightsStopAndGiveNoResult() async throws {
        let songs = Self.fixture(prefix: "home-cancel")
        let (library, _) = try makeLaunchedTwin("home-cancel", songs: songs)
        await library.waitForCatalogMirror()
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let mirror = try XCTUnwrap(library.catalogHost?.mirror)
        let seeds = HomeHeroCarouselSeeds(prepared: nil, dayStamp: 20_261_202)
        @Sendable func highlights() async throws -> HomeView.CatalogLibraryHighlights {
            try await HomeView.catalogLibraryHighlights(
                reader: reader, cachedLatestAdded: nil, cachedAlbumTiles: nil, recentSongs: [],
                playedAlbumKeys: [], seeds: seeds, albumLimit: 12, includingExternalSongs: false
            )
        }
        let answered = try await highlights()
        XCTAssertFalse(answered.latestAdded.isEmpty, "not cancelled, it answers")

        for attempt in 1...5 {
            await library.waitForCatalogMirror()
            guard !mirror.readsAreFrozen, let catalog = mirror.readableCatalog else {
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            let freezes = mirror.statistics.frozenReads
            let outcome = try await Self.highlightsCancelledWhileQueued(holding: catalog, highlights)
            guard mirror.statistics.frozenReads == freezes, mirror.readableCatalog === catalog else {
                // 这一轮里目录冻结或换过:这一趟读的未必是被占着的那一份,结果不算数。
                continue
            }
            XCTAssertEqual(outcome, "cancelled", "attempt \(attempt)")
            // 停下的那一趟留着:回来时曲库没变就接着走,不另起一趟,给的与没被打断过的相同。
            let content = try catalog.discoveryTableKey(includingIdentity: false)
            HomeView.highlightWalksForTesting.withLock { $0 = [] }
            defer { HomeView.highlightWalksForTesting.withLock { $0 = nil } }
            let resumed = try await highlights()
            let restarted = (HomeView.highlightWalksForTesting.withLock { $0 } ?? []).filter { $0 == catalog.path }.count
            let whole = try await highlights()
            let contentNow = try catalog.discoveryTableKey(includingIdentity: false)
            guard mirror.readableCatalog === catalog, contentNow.matches(content) else { continue }
            XCTAssertEqual(restarted, 0, "the stopped walk goes on")
            XCTAssertEqual(resumed.latestAdded.map(\.id), whole.latestAdded.map(\.id))
            XCTAssertEqual(resumed.heroCurrent.map(\.id), whole.heroCurrent.map(\.id))
            XCTAssertEqual(resumed.heroNext.map(\.id), whole.heroNext.map(\.id))
            XCTAssertEqual(resumed.albumTiles, whole.albumTiles)
            return
        }
        XCTFail("the catalog kept freezing its reads; no attempt held the catalog the walk read")
    }

    /// 占住 `catalog` 的全部池读连接,起一趟 `highlights`,300 ms 后取消再放开连接;返回这一趟的结局。
    private static func highlightsCancelledWhileQueued(
        holding catalog: LibraryCatalog,
        _ highlights: @escaping @Sendable () async throws -> HomeView.CatalogLibraryHighlights
    ) async throws -> String {
        let readers = LibraryScale.maximumReaderCount
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<readers {
            DispatchQueue.global().async {
                try? catalog.forEachSongIdentity(.everything) { _, _, _ in
                    entered.signal()
                    release.wait()
                    return false
                }
            }
        }
        for _ in 0..<readers {
            XCTAssertEqual(entered.wait(timeout: .now() + 10), .success, "both pooled readers are held")
        }
        // 看门狗:出了问题也在八秒后放开占着的连接。
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for _ in 0..<readers { release.signal() }
        }
        let task = Task.detached { () -> String in
            do {
                _ = try await highlights()
                return "answered"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "failed: \(error)"
            }
        }
        // 取消与放开在后台线程上做:占着的连接也挡住主线程上的同步读(启动后的重算),主线程一卡,在主线程上等着做的
        // 取消就落到看门狗放开连接之后,那时这一趟早已走完。
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            task.cancel()
            for _ in 0..<readers { release.signal() }
        }
        return await task.value
    }
}
