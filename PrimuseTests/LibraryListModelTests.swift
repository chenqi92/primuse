import Foundation
import Observation
import os
import PrimuseKit
import XCTest
#if SWIFT_PACKAGE
@testable import CatalogAppCheck
#else
@testable import Primuse
#endif

/// `LibraryListModel`:按页物化、窗口外放掉、目录变化后防抖重查、行缓存按行号失效。
/// 直接用 `LibraryCatalogHost` + 真的旧库,不经 `MusicLibrary`。
@MainActor
final class LibraryListModelTests: XCTestCase {
    private final class AlwaysAllowedOwner: LibraryCatalogOwner {
        var readableChanges: [Bool] = []
        func catalogWorkAllowed() -> Bool { true }
        func catalogIncrementalApplyAllowed() -> Bool { true }
        func catalogReadabilityDidChange(_ readable: Bool) { readableChanges.append(readable) }
    }

    private var directory: URL!
    private var host: LibraryCatalogHost!
    private let owner = AlwaysAllowedOwner()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryListModel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        _ = try catalog.apply(upserts: LibraryCatalogMirrorTests.makeSongs(57))
        try catalog.setGroupingConfiguration(LibraryCatalogMirrorTests.defaultInputs.grouping)
        try catalog.markAuthoritative(minimumSongsContentRevision: try catalog.songsContentRevision())
        catalog.close()
        host = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { print("[mirror] \($0)") })
        host.link.owner = owner
        host.mirror.updateInputs(LibraryCatalogMirrorTests.defaultInputs)
        owner.readableChanges.append(host.revisions.isReadable)
        await host.mirror.waitUntilIdle()
        await settleRevisions()
    }

    override func tearDown() async throws {
        await host?.mirror.stop()
        host?.mirror.readableCatalog?.close()
        host = nil
        try? FileManager.default.removeItem(at: directory)
    }

    /// 镜像的事件经主线程合并发布:让出几轮,等修订号与列表模型的回调跑完。
    private func settleRevisions() async {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }

    private func write(_ upserts: [Song], deleting: Set<String> = []) throws {
        let sequence = host.pendingWrites.record(upserts: upserts, deletingIDs: deleting)
        host.enqueueAuthoritativeApply(upserts: upserts, deletingIDs: deleting, throughSequence: sequence)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func testCatalogBecomesReadableAndRevisionsAdvance() async throws {
        XCTAssertTrue(host.revisions.isReadable)
        XCTAssertNotNil(host.reader.isAvailable ? host.mirror.readableCatalog : nil)
        XCTAssertTrue(owner.readableChanges.contains(true))
        let before = host.revisions.membership
        try write(LibraryCatalogMirrorTests.makeSongs(2, prefix: "extra"))
        await host.mirror.waitUntilIdle()
        await settleRevisions()
        XCTAssertGreaterThan(host.revisions.membership, before)
        XCTAssertGreaterThan(host.revisions.token(forSourceID: "src-a"), 0)
    }

    func testPagesMaterializeOnDemandAndStayWithinTheWindow() async throws {
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)),
            reader: host.reader,
            revisions: host.revisions,
            pageSize: 5,
            prefetchDistance: 5,
            debounce: .milliseconds(10)
        )
        model.activate()
        await waitUntil { !model.isLoading }
        let expectedCount = try await host.reader.songCount(.visibleMusic)
        XCTAssertEqual(model.count, expectedCount)
        XCTAssertEqual(model.count, 57)

        // 占位:第一次问拿不到,页到了才有。
        let first = await model.waitForItem(at: 0)
        XCTAssertNotNil(first)
        let sorted = try await host.reader.songRowList(order: .title)
        let expected = try await host.reader.songs(rowids: Array(sorted.rowids.prefix(3)))
        XCTAssertEqual(first?.id, expected.first??.id)

        // 往下翻:窗口跟着走,物化的行数有上限。
        for index in stride(from: 0, to: model.count, by: 4) {
            _ = await model.waitForItem(at: index)
        }
        let last = await model.waitForItem(at: model.count - 1)
        XCTAssertNotNil(last)
        // 窗口上下各 5 行 → 至多 3 页;修剪预算 (3 + 2) 页,外加一页在途。
        XCTAssertLessThanOrEqual(model.materializedCount, 30)
        XCTAssertLessThanOrEqual(host.reader.rowCache.count, LibraryScale.rowCacheCapacity)
    }

    /// 歌曲页换升降序:按页取出来的降序正好是升序倒过来。57 首全是 FLAC、只有两种流派、三位歌手,
    /// 键相同的大段以前换方向时原样不动;字母条上每个字母指向倒过来以后那一段的开头。
    func testDescendingPagesAreTheAscendingPagesReversed() async throws {
        let pairs: [(LibrarySongSortOrder, LibrarySongSortOrder)] = [
            (.title, .titleDescending), (.format, .formatDescending), (.genre, .genreDescending),
            (.artist, .artistDescending), (.dateAddedOldest, .dateAdded), (.year, .yearDescending),
        ]
        for (ascending, descending) in pairs {
            var lists: [[String]] = []
            var sections: [[SongListSectionIndexEntry]] = []
            for order in [ascending, descending] {
                let model = LibraryListModel(
                    query: LibrarySongListQuery(.sorted(order, .visibleMusic)),
                    reader: host.reader,
                    revisions: host.revisions,
                    pageSize: 5,
                    prefetchDistance: 5,
                    debounce: .milliseconds(10)
                )
                model.activate()
                await waitUntil { !model.isLoading }
                var ids: [String] = []
                // 一页一页往下翻,每一行都从按页物化的那份里取。
                for index in 0..<model.count {
                    let song = await model.waitForItem(at: index)
                    ids.append(try XCTUnwrap(song?.id, "\(order.rawValue) row \(index)"))
                }
                lists.append(ids)
                sections.append(model.sections)
                model.deactivate()
            }
            XCTAssertEqual(lists[0].count, 57, ascending.rawValue)
            XCTAssertEqual(lists[1], Array(lists[0].reversed()), descending.rawValue)
            let available = sections[0].filter(\.isAvailable).sorted { $0.rowOffset < $1.rowOffset }
            var expectedStarts: [String: Int] = [:]
            for (position, entry) in available.enumerated() {
                let end = position + 1 < available.count ? available[position + 1].rowOffset : lists[0].count
                expectedStarts[entry.label] = lists[0].count - end
            }
            let starts = Dictionary(
                sections[1].filter(\.isAvailable).map { ($0.label, $0.rowOffset) }, uniquingKeysWith: { first, _ in first }
            )
            XCTAssertEqual(starts, expectedStarts, descending.rawValue)
        }
    }

    func testCatalogChangesRequeryAfterDebounceAndRefreshChangedRows() async throws {
        let model = LibraryListModel(
            query: LibrarySongListQuery(.scope(.visible)),
            reader: host.reader,
            revisions: host.revisions,
            pageSize: 10,
            prefetchDistance: 10,
            debounce: .milliseconds(10)
        )
        model.activate()
        await waitUntil { !model.isLoading }
        XCTAssertEqual(model.count, 57)
        let firstGeneration = model.listGeneration
        let firstRow = await model.waitForItem(at: 0)
        var song = try XCTUnwrap(firstRow)

        // 加两首:成员变了,防抖后重查,行数跟着变。
        try write(LibraryCatalogMirrorTests.makeSongs(2, prefix: "added"))
        await host.mirror.waitUntilIdle()
        await waitUntil { model.count == 59 }
        XCTAssertEqual(model.count, 59)
        XCTAssertGreaterThan(model.listGeneration, firstGeneration)

        // 改第一首的标题:行缓存与窗口里的旧值都作废,重新物化拿到新标题。
        song.title = "Renamed first row"
        try write([song])
        await host.mirror.waitUntilIdle()
        await settleRevisions()
        var refreshed: Song?
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            refreshed = await model.waitForItem(at: 0)
            if refreshed?.title == "Renamed first row" { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(refreshed?.title, "Renamed first row")

        // 删一首:行号消失。
        try write([], deleting: [song.id])
        await host.mirror.waitUntilIdle()
        await waitUntil { model.count == 58 }
        XCTAssertEqual(model.count, 58)
    }

    func testAlbumAndArtistListsMaterializeByKey() async throws {
        let albums = host.albumList()
        let artists = host.artistList()
        albums.activate()
        artists.activate()
        await waitUntil { !albums.isLoading && !artists.isLoading }
        let albumKeys = try await host.reader.albumKeyList()
        XCTAssertEqual(albums.count, albumKeys.count)
        let firstAlbum = await albums.waitForItem(at: 0)
        let expectedAlbum = try await host.reader.albums(keys: [albumKeys.keys[0]]).first
        XCTAssertEqual(firstAlbum?.id, expectedAlbum?.id)
        let firstArtist = await artists.waitForItem(at: 0)
        XCTAssertNotNil(firstArtist)
    }

    func testRapidJumpsPublishOnlyPagesNearTheLastVisibleRange() async throws {
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)),
            reader: host.reader, revisions: host.revisions, pageSize: 5, prefetchDistance: 5
        )
        await model.reload()
        // 不让出主线程，模拟拖动滚动条时前一批读请求还没回来的情况，包含回到同一页。
        for position in [50, 10, 30, 0, 40, 20, 50] {
            _ = model.item(at: position)
            model.prefetch(visibleRange: position..<(position + 2))
        }
        await waitUntil { model.cachedItem(at: 50) != nil && model.cachedItem(at: 56) != nil }
        await settleRevisions()
        XCTAssertNotNil(model.cachedItem(at: 50))
        XCTAssertNotNil(model.cachedItem(at: 56))
        XCTAssertNil(model.cachedItem(at: 20))
        XCTAssertLessThanOrEqual(model.materializedCount, 25)
        XCTAssertEqual(model.loadedGeneration, 1, "Only the final missed page should invalidate rows")
        let first = await model.waitForItem(at: 0)
        XCTAssertNotNil(first, "A discarded page must be requestable on the way back")
    }

    func testMountedPlaceholderRefreshesWhenVisibleRangeReplacesCancelledRead() async throws {
        try await checkMountedPlaceholderAfterCancellation(park: false)
    }

    func testMountedPlaceholderRefreshesWhenParkedListResumes() async throws {
        try await checkMountedPlaceholderAfterCancellation(park: true)
    }

    private func checkMountedPlaceholderAfterCancellation(park: Bool) async throws {
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)),
            reader: host.reader, revisions: host.revisions, pageSize: 5, prefetchDistance: 0
        )
        await model.reload()
        model.activate(initialReload: false)
        defer { model.deactivate() }
        await waitUntil { model.cachedItem(at: 0) != nil }
        XCTAssertNotNil(model.cachedItem(at: 0))

        let refreshed = OSAllocatedUnfairLock(initialState: false)
        let placeholder = withObservationTracking {
            model.item(at: 50)
        } onChange: {
            refreshed.withLock { $0 = true }
        }
        XCTAssertNil(placeholder)
        XCTAssertTrue(model.isLoadingItem(at: 50))
        if park {
            model.parkKeepingFirstPage(maxItems: 5)
            model.resumeFromPark()
        } else {
            model.prefetch(visibleRange: 0..<2)
        }
        XCTAssertFalse(model.isLoadingItem(at: 50))

        // 占位行只读过一次。过渡期间别的页先到，最后由目标视口重新请求这一页。
        model.prefetch(visibleRange: 20..<22)
        await waitUntil { model.cachedItem(at: 20) != nil }
        XCTAssertNotNil(model.cachedItem(at: 20))
        XCTAssertFalse(refreshed.withLock { $0 })
        let generation = model.loadedGeneration
        model.prefetch(visibleRange: 50..<52)
        await waitUntil { model.cachedItem(at: 50) != nil }
        XCTAssertNotNil(model.cachedItem(at: 50))
        XCTAssertTrue(refreshed.withLock { $0 })
        XCTAssertEqual(model.loadedGeneration, generation, "A prefetched page must not invalidate unrelated rows")
    }

    func testPlaceholderEndsWhenTheCatalogReturnsAMissingRow() async throws {
        let ids = try await host.reader.songRowList(order: .title).rowids
        let rows = LibraryRowList(rowids: [try XCTUnwrap(ids.first), Int32.max], revision: 0)
        let model = LibraryListModel(query: LibrarySongListQuery(.rows(rows)), reader: host.reader,
                                     revisions: host.revisions, pageSize: 1, prefetchDistance: 0)
        await model.reload()
        XCTAssertNil(model.item(at: 1))
        XCTAssertTrue(model.isLoadingItem(at: 1))
        let deleted = await model.waitForItem(at: 1)
        XCTAssertNil(deleted)
        XCTAssertNil(model.item(at: 1))
        XCTAssertFalse(model.isLoadingItem(at: 1))
        XCTAssertFalse(model.isLoadingItem(at: 2))
    }

    func testVisibleRangePrefetchPopulatesAheadWithoutBumpingLoadedGeneration() async throws {
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)),
            reader: host.reader,
            revisions: host.revisions,
            pageSize: 5,
            prefetchDistance: 10,
            debounce: .milliseconds(10)
        )
        model.activate()
        await waitUntil { !model.isLoading }
        _ = await model.waitForItem(at: 0)

        let baselineGeneration = model.loadedGeneration
        let baselineMaterialized = model.materializedGeneration
        model.prefetch(visibleRange: 10..<15)
        await waitUntil { model.cachedItem(at: 20) != nil }

        XCTAssertNotNil(model.cachedItem(at: 12))
        XCTAssertNotNil(model.cachedItem(at: 20))
        XCTAssertEqual(model.loadedGeneration, baselineGeneration, "Proactive prefetch must not invalidate already-rendered rows")
        XCTAssertGreaterThan(model.materializedGeneration, baselineMaterialized, "Materialized window probes must observe newly prefetched pages")

        // Jumping far ahead onto an unloaded page records a miss and notifies once that page lands.
        XCTAssertNil(model.item(at: 50))
        await waitUntil { model.cachedItem(at: 50) != nil }
        XCTAssertGreaterThan(model.loadedGeneration, baselineGeneration)
    }

    #if !SWIFT_PACKAGE
    func testHomeRecentlyAddedSongsListOrdersByDateAddedAndFiltersSearch() async throws {
        let baseDate = Date(timeIntervalSinceReferenceDate: 900_000_000)
        var olderRecent = LibraryCatalogMirrorTests.makeSongs(1, prefix: "recent-older")[0]
        olderRecent.title = "Fresh Horizon Alpha"
        olderRecent.dateAdded = baseDate.addingTimeInterval(100)
        var newestRecent = LibraryCatalogMirrorTests.makeSongs(1, prefix: "recent-newest")[0]
        newestRecent.title = "Fresh Horizon Beta"
        newestRecent.dateAdded = baseDate.addingTimeInterval(200)
        try write([olderRecent, newestRecent])
        await host.mirror.waitUntilIdle()
        await settleRevisions()

        let allModel = LibraryListModel(
            query: HomeRecentlyAddedSongsView.listQuery(),
            reader: host.reader,
            revisions: host.revisions,
            pageSize: 5,
            prefetchDistance: 5,
            debounce: .milliseconds(10)
        )
        defer { allModel.deactivate() }
        allModel.activate()
        await waitUntil { !allModel.isLoading }

        XCTAssertEqual(allModel.count, 59)
        let first = await allModel.waitForItem(at: 0)
        let second = await allModel.waitForItem(at: 1)
        XCTAssertEqual(first?.id, newestRecent.id)
        XCTAssertEqual(second?.id, olderRecent.id)
        let expectedTop = try await host.reader.recentlyAddedSongs(limit: 2, scope: HomeRecentlyAddedSongsView.catalogScope)
        XCTAssertEqual([first?.id, second?.id], expectedTop.map(\.id))

        let filteredModel = LibraryListModel(
            query: HomeRecentlyAddedSongsView.listQuery(searchText: "Fresh Horizon"),
            reader: host.reader,
            revisions: host.revisions,
            pageSize: 5,
            prefetchDistance: 5,
            debounce: .milliseconds(10)
        )
        defer { filteredModel.deactivate() }
        filteredModel.activate()
        await waitUntil { !filteredModel.isLoading }

        XCTAssertEqual(filteredModel.count, 2)
        let filteredFirst = await filteredModel.waitForItem(at: 0)
        let filteredSecond = await filteredModel.waitForItem(at: 1)
        XCTAssertEqual([filteredFirst?.id, filteredSecond?.id], [newestRecent.id, olderRecent.id])

        XCTAssertEqual(HomeRecentlyAddedSongsMetrics.defaultItemCount(for: .list, usesPadMetrics: false), 6)
        XCTAssertEqual(HomeRecentlyAddedSongsMetrics.defaultItemCount(for: .list, usesPadMetrics: true), 8)
        XCTAssertEqual(HomeRecentlyAddedSongsMetrics.defaultItemCount(for: .carousel, usesPadMetrics: false), 12)
        XCTAssertEqual(HomeRecentlyAddedSongsMetrics.defaultItemCount(for: .grid, usesPadMetrics: false), 9)
        XCTAssertEqual(HomeRecentlyAddedSongsMetrics.defaultItemCount(for: .grid, usesPadMetrics: true), 12)
    }
    #endif
}
