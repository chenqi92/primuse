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

    /// 像界面那样挂着几行:读到的东西说变了就记下,下一帧从上到下再读一遍。
    @MainActor
    private final class MountedRows {
        private let model: LibraryListModel<SlowPageQuery>
        private var changed: Set<Int> = []
        private(set) var songs: [Int: Song] = [:]
        private(set) var reads = 0
        private let alongside: () -> Void

        /// `alongside`:画每一行时顺带看的别的东西。
        init(_ model: LibraryListModel<SlowPageQuery>, alongside: @escaping () -> Void = {}) {
            self.model = model
            self.alongside = alongside
        }

        func mount(_ indices: Range<Int>) { for index in indices { read(index) } }

        func frame() {
            let due = changed.sorted()
            changed = []
            for index in due { read(index) }
        }

        private func read(_ index: Int) {
            reads += 1
            songs[index] = withObservationTracking {
                alongside()
                return model.item(at: index)
            } onChange: { [weak self] in
                MainActor.assumeIsolated { _ = self?.changed.insert(index) }
            }
        }
    }

    /// 有一首所在的那一页要等放行才读得完,别的照常。
    private struct SlowPageQuery: LibraryListQuery {
        let heldRow = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        var songs = LibrarySongListQuery(.sorted(.title, .visibleMusic))

        func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows { try songs.fetchRows(catalog) }

        func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Song] {
            while let held = heldRow.withLock({ $0 }), ids.contains(held) { Thread.sleep(forTimeInterval: 0.005) }
            return try songs.materialize(ids, catalog: catalog, rowCache: rowCache)
        }

        func isAffected(by change: LibraryCatalogChange) -> Bool { songs.isAffected(by: change) }
    }

    private func mountedList(
        _ query: SlowPageQuery = SlowPageQuery(), debounce: Duration = .milliseconds(10)
    ) async -> LibraryListModel<SlowPageQuery> {
        let model = LibraryListModel(
            query: query, reader: host.reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 5, debounce: debounce
        )
        await model.reload()
        model.activate(initialReload: false)
        return model
    }

    /// 走几帧,每帧之间让读完的页回来。
    private func frames(_ count: Int, _ rows: MountedRows) async {
        for _ in 0..<count {
            try? await Task.sleep(for: .milliseconds(16))
            rows.frame()
        }
    }

    /// 拖着滚动条连跳几处:滚走了但还没拆掉的行,不能和屏幕上的行互相挤掉对方刚读好的几页,没完没了地重读。
    func testRowsLeftBehindByAJumpDoNotKeepTheListReading() async throws {
        let model = await mountedList()
        defer { model.deactivate() }
        let rows = MountedRows(model)
        for position in [0, 25, 12, 50] {
            rows.mount(position..<(position + 3))
            model.prefetch(visibleRange: position..<(position + 3))
            await frames(8, rows)
        }
        await waitUntil { rows.frame(); return (50..<53).allSatisfy { rows.songs[$0] != nil } }
        await frames(10, rows)
        let reads = rows.reads, pages = model.materializedGeneration
        await frames(30, rows)
        XCTAssertEqual(rows.reads, reads, "rows are still being asked again and again")
        XCTAssertEqual(model.materializedGeneration, pages, "pages are still being read again and again")
        XCTAssertTrue((50..<53).allSatisfy { rows.songs[$0] != nil }, "the rows on screen show their songs")
    }

    /// 滚走了的行又被重画一次:屏幕上那几行等着的一页照样读完,不留一片占位。
    func testAnOldRowDoesNotCancelThePageAPlaceholderIsWaitingFor() async throws {
        let query = SlowPageQuery()
        let model = await mountedList(query)
        defer { model.deactivate(); query.heldRow.withLock { $0 = nil } }
        let rows = MountedRows(model)
        let held = try XCTUnwrap(model.rowid(at: 52))
        query.heldRow.withLock { $0 = held }
        rows.mount(52..<53)
        XCTAssertNil(rows.songs[52])
        for index in [0, 12, 25, 37, 0, 25] { _ = await model.waitForItem(at: index) }
        XCTAssertTrue(model.isLoadingItem(at: 52), "the page is still on its way")
        query.heldRow.withLock { $0 = nil }
        await waitUntil { rows.frame(); return rows.songs[52] != nil }
        XCTAssertNotNil(rows.songs[52], "nobody would ask for that page again")
    }

    /// 像 Mac 的专辑墙那样从头滚到尾:滚过的行都还挂着,也没有谁来报屏幕上是哪几行。
    private func scrollThrough(_ model: LibraryListModel<SlowPageQuery>, _ rows: MountedRows) async {
        for position in stride(from: 0, to: model.count, by: 3) {
            let screen = position..<min(model.count, position + 3)
            rows.mount(screen)
            await waitUntil { rows.frame(); return screen.allSatisfy { rows.songs[$0] != nil } }
        }
    }

    /// 读完一页只叫醒等着它的占位行。以前把已经有内容的行也叫醒:它们把窗口拉到自己那里、又去读旁边的页,读完再叫醒下一页的行,
    /// 来回滚几次以后停不下来,屏幕上的几行一直是占位(#638)。
    func testRowsThatAlreadyShowTheirSongsDoNotKeepTheListReading() async throws {
        let model = await mountedList()
        defer { model.deactivate() }
        let rows = MountedRows(model)
        await scrollThrough(model, rows)
        // 滚回来又滚过去:屏幕上的几行重新建出来。
        for position in [24, 48, 3, 54, 12] {
            let screen = position..<(position + 3)
            rows.mount(screen)
            await waitUntil { rows.frame(); return screen.allSatisfy { rows.songs[$0] != nil } }
            await frames(10, rows)
            let reads = rows.reads, pages = model.materializedGeneration
            await frames(20, rows)
            XCTAssertEqual(rows.reads, reads, "rows are still being asked again and again at \(position)")
            XCTAssertEqual(model.materializedGeneration, pages, "pages are still being read again and again at \(position)")
            XCTAssertTrue(screen.allSatisfy { rows.songs[$0] != nil }, "the rows on screen show their songs at \(position)")
        }
    }

    /// 曲库变了,挂着的行都重新来要一遍:几页先后读完,头一个来取的行把窗口拉过去,别的几页不能在它们的行来取之前先放掉、再读一遍。
    func testEveryMountedRowGetsItsSongBackAfterTheLibraryChanges() async throws {
        let model = await mountedList()
        defer { model.deactivate() }
        let rows = MountedRows(model)
        await scrollThrough(model, rows)
        var changed = try XCTUnwrap(rows.songs[30])
        changed.genre = "Renamed"
        let pages = model.materializedGeneration
        try write([changed])
        await waitUntil { rows.frame(); return rows.songs[30]?.genre == "Renamed" && (0..<57).allSatisfy { rows.songs[$0] != nil } }
        XCTAssertEqual(rows.songs[30]?.genre, "Renamed")
        XCTAssertTrue((0..<57).allSatisfy { rows.songs[$0] != nil })
        await frames(20, rows)
        // 12 页,连同改过的那一首先单独重取的一轮,至多各读两三次。
        XCTAssertLessThanOrEqual(model.materializedGeneration - pages, 36)
        let settled = model.materializedGeneration
        await frames(20, rows)
        XCTAssertEqual(model.materializedGeneration, settled)
    }

    /// 扫描入库时曲库一直在变,整列要攒一会儿才重查:占位行等着的那一页不等它,马上接着取。
    func testAPlaceholderIsFilledBeforeTheListIsReadAgain() async throws {
        let query = SlowPageQuery()
        let model = await mountedList(query, debounce: .seconds(60))
        defer { model.deactivate(); query.heldRow.withLock { $0 = nil } }
        let rows = MountedRows(model)
        let held = try XCTUnwrap(model.rowid(at: 52))
        query.heldRow.withLock { $0 = held }
        rows.mount(50..<53)
        XCTAssertNil(rows.songs[52])
        var other = LibraryCatalogMirrorTests.makeSongs(57)[0]
        other.genre = "Renamed"
        try write([other])
        await host.mirror.waitUntilIdle()
        await settleRevisions()
        XCTAssertNil(rows.songs[52])
        query.heldRow.withLock { $0 = nil }
        await waitUntil { rows.frame(); return rows.songs[52] != nil }
        XCTAssertNotNil(rows.songs[52])
    }

    /// 艺人页没点选时右边显示第一行那位,每一行也看它算自己选中没有:问第一行不能把窗口拉回开头,不然滚到几百行以后
    /// 屏幕上刚读好的几页又被放掉、重读,停不下来,一直空白(#638)。
    func testAskingForTheFirstRowLeavesTheRowsOnScreenAlone() async throws {
        let model = await mountedList()
        defer { model.deactivate() }
        await waitUntil { model.leadingItem != nil }
        let first = try XCTUnwrap(model.leadingItem)
        let rows = MountedRows(model) { XCTAssertEqual(model.leadingItem?.id, first.id) }
        for position in [15, 30, 50, 20] {
            let screen = position..<(position + 3)
            rows.mount(screen)
            await waitUntil { rows.frame(); return screen.allSatisfy { rows.songs[$0] != nil } }
            await frames(10, rows)
            let reads = rows.reads, pages = model.materializedGeneration
            await frames(20, rows)
            XCTAssertEqual(rows.reads, reads, "rows are still being asked again and again at \(position)")
            XCTAssertEqual(model.materializedGeneration, pages, "pages are still being read again and again at \(position)")
            XCTAssertTrue(screen.allSatisfy { model.cachedItem(at: $0) != nil }, "the rows on screen keep their songs at \(position)")
        }
        // 窗口 3 页、修剪预算再加 2 页与第一页,外加一页在途。
        XCTAssertLessThanOrEqual(model.materializedCount, 35)
    }

    /// 窗口在几百行以后时曲库变了:第一行跟着换成新的,中间不退回「没有」;曲库空了才没有。
    func testTheFirstRowFollowsTheLibraryWhileTheListIsScrolledDown() async throws {
        let model = await mountedList()
        defer { model.deactivate() }
        await waitUntil { model.leadingItem != nil }
        var first = try XCTUnwrap(model.leadingItem)
        _ = await model.waitForItem(at: 50)
        first.genre = "Renamed"
        try write([first])
        await waitUntil { XCTAssertNotNil(model.leadingItem); return model.leadingItem?.genre == "Renamed" }
        XCTAssertEqual(model.leadingItem?.genre, "Renamed")
        try write([], deleting: [first.id])
        await waitUntil { XCTAssertNotNil(model.leadingItem); return model.leadingItem?.id != first.id }
        XCTAssertEqual(model.count, 56)
        XCTAssertEqual(model.leadingItem?.id, model.cachedItem(at: 0)?.id)
        XCTAssertNotEqual(model.leadingItem?.id, first.id)
        let screen = await model.waitForItem(at: 50)
        XCTAssertNotNil(screen)
        try write([], deleting: Set(LibraryCatalogMirrorTests.makeSongs(57).map(\.id)))
        await waitUntil { model.count == 0 }
        XCTAssertNil(model.leadingItem)
    }

    /// 改了标题:屏幕上的行、窗口外还挂着的行都换成新的。
    func testMountedRowsShowAChangedSongEvenOutsideTheWindow() async throws {
        let model = await mountedList()
        defer { model.deactivate() }
        let rows = MountedRows(model)
        rows.mount(2..<3)
        await waitUntil { rows.frame(); return rows.songs[2] != nil }
        rows.mount(30..<31)
        model.prefetch(visibleRange: 30..<32)
        await waitUntil { rows.frame(); return rows.songs[30] != nil }
        var changed = [try XCTUnwrap(rows.songs[2]), try XCTUnwrap(rows.songs[30])]
        for index in changed.indices { changed[index].genre = "Renamed" }
        try write(changed)
        await host.mirror.waitUntilIdle()
        await settleRevisions()
        await waitUntil { rows.frame(); return rows.songs[2]?.genre == "Renamed" && rows.songs[30]?.genre == "Renamed" }
        XCTAssertEqual(rows.songs[2]?.genre, "Renamed")
        XCTAssertEqual(rows.songs[30]?.genre, "Renamed")
    }

    /// 曲库变化给的是歌曲行号,专辑列表列的是专辑的键:不能拿行号去放掉碰巧同号的专辑;多了一首歌的那张,歌曲数要跟着变。
    func testAlbumsStayUpAndCountTheSongThatArrived() async throws {
        let model = LibraryListModel(
            query: LibraryAlbumListQuery(), reader: host.reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 5, debounce: .milliseconds(10)
        )
        model.activate()
        defer { model.deactivate() }
        await waitUntil { !model.isLoading }
        let first = await model.waitForItem(at: 0)
        let album = try XCTUnwrap(first)
        await waitUntil { (0..<5).allSatisfy { model.cachedItem(at: $0) != nil } }

        host.revisions.apply(LibraryCatalogChange(
            insertedRowids: [], updatedRowids: ContiguousArray(1...57), deletedRowids: [], touchedSourceIDs: ["src-a"],
            invalidatesEverything: false, catalogRevision: host.revisions.catalogRevision
        ))
        XCTAssertEqual((0..<5).filter { model.cachedItem(at: $0) == nil }, [])

        let member = try XCTUnwrap(LibraryCatalogMirrorTests.makeSongs(57).first { $0.albumTitle == album.title })
        let late = Song(
            id: "late", title: "Late arrival", albumTitle: member.albumTitle, artistName: member.artistName,
            albumArtistName: member.albumArtistName, trackNumber: 9, discNumber: 1, duration: 99, fileFormat: .flac,
            filePath: (member.filePath as NSString).deletingLastPathComponent + "/late.flac", sourceID: member.sourceID,
            genre: member.genre, year: member.year
        )
        try write([late])
        var shown: [Int?] = []
        await waitUntil {
            shown.append(model.item(at: 0)?.songCount)
            return shown.last == album.songCount + 1
        }
        XCTAssertEqual(shown.last, album.songCount + 1)
        XCTAssertFalse(shown.contains(nil))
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

    // MARK: 读不出来、被打断

    /// 曲库不动(没有下一次目录变化)时,一次没读出来的行号也要自己再读到,不能停在占位或「没有」上。
    func testRowsThatCouldNotBeReadAreReadAgainWithoutACatalogChange() async throws {
        let (reader, readable) = try switchableReader(readable: false)
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)), reader: reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 5, debounce: .milliseconds(10), retryDelay: { _ in .milliseconds(30) }
        )
        model.activate()
        defer { model.deactivate() }
        await waitUntil { model.lastError != nil }
        XCTAssertNotNil(model.lastError)
        XCTAssertEqual(model.count, 0)

        readable.withLock { $0 = true }
        await waitUntil { model.count == 57 }
        XCTAssertEqual(model.count, 57)
        XCTAssertNil(model.lastError)
    }

    /// 页面走了就不再重读。
    func testALeftPageStopsReadingAgain() async throws {
        let (reader, readable) = try switchableReader(readable: false)
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)), reader: reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 5, debounce: .milliseconds(10), retryDelay: { _ in .milliseconds(30) }
        )
        model.activate()
        await waitUntil { model.lastError != nil }
        model.deactivate()
        readable.withLock { $0 = true }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.count, 0)

        // 回来时按「上次没读出来」重读。
        model.resumeFromPark()
        defer { model.deactivate() }
        await waitUntil { model.count == 57 }
        XCTAssertEqual(model.count, 57)
    }

    /// 离开再回来:行和停着的位置都还在,不从加载占位重来;离开期间改过的行换成新的,加进来的也补上。
    func testAPageLeftAndReopenedKeepsItsRowsAndCatchesUp() async throws {
        let model = LibraryListModel(
            query: LibrarySongListQuery(.scope(.visible)), reader: host.reader, revisions: host.revisions,
            pageSize: 10, prefetchDistance: 10, debounce: .milliseconds(10)
        )
        model.activate()
        await waitUntil { !model.isLoading }
        let shown = await model.waitForItem(at: 30)
        var song = try XCTUnwrap(shown)
        model.deactivate()

        model.resumeFromPark()
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.count, 57)
        XCTAssertEqual(model.cachedItem(at: 30)?.id, song.id, "the rows are still there on the first frame")
        model.deactivate()

        song.title = "Renamed while away"
        try write([song] + LibraryCatalogMirrorTests.makeSongs(2, prefix: "away"))
        await host.mirror.waitUntilIdle()
        await settleRevisions()
        XCTAssertNotEqual(model.cachedItem(at: 30)?.title, song.title, "nobody listens while the page is away")

        model.resumeFromPark()
        defer { model.deactivate() }
        XCTAssertFalse(model.isLoading, "old rows stay until the new ones are read")
        XCTAssertEqual(model.count, 57)
        await waitUntil { model.count == 59 && model.materializedItems.contains { $0.title == song.title } }
        XCTAssertEqual(model.count, 59)
        XCTAssertTrue(model.materializedItems.contains { $0.id == song.id && $0.title == song.title })
        XCTAssertFalse(model.materializedItems.contains { $0.id == song.id && $0.title != song.title })
    }

    /// 先 `reload()` 再开始跟踪的列表(文件夹、最近加入):那一次没读出来也要自己补上,不能一直是「0 首」。
    func testAListLoadedBeforeItIsTrackedAlsoReadsAgain() async throws {
        let (reader, readable) = try switchableReader(readable: false)
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)), reader: reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 5, debounce: .milliseconds(10), retryDelay: { _ in .milliseconds(30) }
        )
        await model.reload()
        XCTAssertNotNil(model.lastError)
        model.activate(initialReload: false)
        defer { model.deactivate() }

        readable.withLock { $0 = true }
        await waitUntil { model.count == 57 }
        XCTAssertEqual(model.count, 57)
        XCTAssertNil(model.lastError)
    }

    /// 走开的列表(页面留着、休眠槽)不再重读没读出来的那几页;回来时重新取,占位行照样补上。
    func testALeftListStopsReadingItsMissingPagesAndReadsThemOnReturn() async throws {
        let (reader, readable) = try switchableReader(readable: true)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)), reader: reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 0, debounce: .milliseconds(10),
            retryDelay: { _ in
                reads.withLock { $0 += 1 }
                return .milliseconds(20)
            }
        )
        model.activate()
        await waitUntil { model.cachedItem(at: 0) != nil }
        readable.withLock { $0 = false }
        XCTAssertNil(model.item(at: 30))
        await waitUntil { reads.withLock { $0 } >= 2 }
        XCTAssertGreaterThanOrEqual(reads.withLock { $0 }, 2, "the open page keeps asking")

        model.deactivate()
        try await Task.sleep(for: .milliseconds(100))
        let whenLeft = reads.withLock { $0 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reads.withLock { $0 }, whenLeft, "nobody reads for a page that is gone")

        readable.withLock { $0 = true }
        model.resumeFromPark()
        defer { model.deactivate() }
        await waitUntil { model.cachedItem(at: 30) != nil }
        XCTAssertNotNil(model.cachedItem(at: 30))
    }

    /// 离开期间改过的行,回来时第一次没读出来:过一会儿照样换成新的,不一直显示旧标题。
    func testKeptRowsAreRefreshedEvenWhenTheFirstReadFails() async throws {
        let (reader, readable) = try switchableReader(readable: true)
        let model = LibraryListModel(
            query: LibrarySongListQuery(.scope(.visible)), reader: reader, revisions: host.revisions,
            pageSize: 10, prefetchDistance: 10, debounce: .milliseconds(10), retryDelay: { _ in .milliseconds(30) }
        )
        model.activate()
        await waitUntil { !model.isLoading }
        let shown = await model.waitForItem(at: 5)
        var song = try XCTUnwrap(shown)
        model.deactivate()

        song.title = "Renamed while away"
        try write([song])
        await host.mirror.waitUntilIdle()
        await settleRevisions()

        readable.withLock { $0 = false }
        model.resumeFromPark()
        defer { model.deactivate() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotEqual(model.cachedItem(at: 5)?.title, song.title)
        readable.withLock { $0 = true }
        await waitUntil { model.materializedItems.contains { $0.title == song.title } }
        XCTAssertTrue(model.materializedItems.contains { $0.id == song.id && $0.title == song.title })
    }

    /// 占位行只来要一次:那一页没读出来时由模型自己重读,读到后通知占位行。
    func testAPageThatCouldNotBeReadFillsItsPlaceholdersLater() async throws {
        let (reader, readable) = try switchableReader(readable: true)
        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)), reader: reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 0, debounce: .milliseconds(10), retryDelay: { _ in .milliseconds(30) }
        )
        model.activate()
        defer { model.deactivate() }
        await waitUntil { model.cachedItem(at: 0) != nil }

        readable.withLock { $0 = false }
        let refreshed = OSAllocatedUnfairLock(initialState: false)
        let placeholder = withObservationTracking {
            model.item(at: 30)
        } onChange: {
            refreshed.withLock { $0 = true }
        }
        XCTAssertNil(placeholder)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(model.cachedItem(at: 30))
        XCTAssertTrue(model.isLoadingItem(at: 30), "a page that could not be read is still being loaded")

        readable.withLock { $0 = true }
        await waitUntil { model.cachedItem(at: 30) != nil }
        XCTAssertNotNil(model.cachedItem(at: 30))
        XCTAssertTrue(refreshed.withLock { $0 }, "the row that is still showing a placeholder is told")
    }

    /// 扫描期间目录一直在变:第一次读到的行号先用上,不因为中途又变了就作废、继续停在加载占位上。
    func testTheFirstRowsAreShownEvenWhenTheCatalogChangedMeanwhile() async throws {
        let gate = DispatchSemaphore(value: 0)
        let model = LibraryListModel(
            query: GatedSongQuery(gate: gate), reader: host.reader, revisions: host.revisions,
            pageSize: 5, prefetchDistance: 5, debounce: .seconds(60)
        )
        model.activate()
        defer { model.deactivate() }
        try write(LibraryCatalogMirrorTests.makeSongs(2, prefix: "meanwhile"))
        await host.mirror.waitUntilIdle()
        await settleRevisions()
        XCTAssertTrue(model.isLoading)

        gate.signal()
        await waitUntil { !model.isLoading }
        XCTAssertFalse(model.isLoading, "the first answer is shown; the reload that is queued corrects it")
        XCTAssertGreaterThanOrEqual(model.count, 57)
    }

    private struct GatedSongQuery: LibraryListQuery {
        let gate: DispatchSemaphore
        private var songs: LibrarySongListQuery { LibrarySongListQuery(.sorted(.title, .visibleMusic)) }

        func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
            gate.wait()
            defer { gate.signal() }
            return try songs.fetchRows(catalog)
        }

        func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Song] {
            try songs.materialize(ids, catalog: catalog, rowCache: rowCache)
        }

        func isAffected(by change: LibraryCatalogChange) -> Bool { true }
    }

    private func switchableReader(readable: Bool) throws -> (LibraryCatalogReader, OSAllocatedUnfairLock<Bool>) {
        let catalog = try XCTUnwrap(host.mirror.readableCatalog)
        let isReadable = OSAllocatedUnfairLock(initialState: readable)
        // 行缓存用曲库自己的那一份:写库时由它按行号失效。
        let reader = LibraryCatalogReader(catalog: { isReadable.withLock { $0 } ? catalog : nil }, rowCache: host.reader.rowCache)
        return (reader, isReadable)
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
    func testRecentLimitAppliesBeforeSearchAndToTheQueueRows() async throws {
        var added = LibraryCatalogMirrorTests.makeSongs(105, prefix: "capped-recent")
        for index in added.indices {
            added[index].dateAdded = Date(timeIntervalSinceReferenceDate: 900_000_000 + Double(index))
            added[index].title = [0, 55, 104].contains(index) ? "Sky Mirror" : "Cloud \(index)"
        }
        try write(added)
        await host.mirror.waitUntilIdle()
        await settleRevisions()
        for (limit, count) in [(50, 50), (100, 100), (500, 162), (0, 162)] {
            let model = LibraryListModel(query: HomeRecentlyAddedSongsView.listQuery(limit: limit),
                                         reader: host.reader, revisions: host.revisions)
            await model.reload()
            XCTAssertEqual(model.count, count)
            let positions = ContiguousArray((0..<model.count).compactMap { model.rowid(at: $0) })
            let ids = try await host.reader.songIDs(rowids: positions, scope: .visibleMusic)
            XCTAssertEqual(Array(ids.prefix(min(count, 105))), Array(added.reversed().prefix(count).map(\.id)))
            model.deactivate()
        }
        let search = LibraryListModel(
            query: HomeRecentlyAddedSongsView.listQuery(searchText: "Sky Mirror", limit: 50),
            reader: host.reader, revisions: host.revisions)
        await search.reload()
        XCTAssertEqual(search.count, 2)
        let tail = await search.waitForItem(at: 1)
        XCTAssertEqual(tail?.id, added[55].id)
        search.deactivate()
    }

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

        XCTAssertEqual(HomeSectionLayoutPolicy.defaultItemCount(for: .recentlyAddedSongs, style: .list, usesPadMetrics: false), 6)
        XCTAssertEqual(HomeSectionLayoutPolicy.defaultItemCount(for: .recentlyAddedSongs, style: .list, usesPadMetrics: true), 8)
        XCTAssertEqual(HomeSectionLayoutPolicy.defaultItemCount(for: .recentlyAddedSongs, style: .carousel, usesPadMetrics: false), 12)
        XCTAssertEqual(HomeSectionLayoutPolicy.defaultItemCount(for: .recentlyAddedSongs, style: .grid, usesPadMetrics: false), 9)
        XCTAssertEqual(HomeSectionLayoutPolicy.defaultItemCount(for: .recentlyAddedSongs, style: .grid, usesPadMetrics: true), 12)
    }
    #endif
}
