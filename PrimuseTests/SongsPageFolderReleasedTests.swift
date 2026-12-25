import Foundation
import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
import Vision
#endif
import XCTest
@testable import Primuse

/// 6c 单元 4 U9b:歌曲页「目录」版式在歌曲模型放掉之后由曲库目录排每个文件夹的歌 —— 曲目顺序与跟着列表排序的每一种排序,
/// 文件夹自己的歌与整棵子树,与模型在内存里时页面给的(`LibraryFolderBrowserCache` 按内存快照排的)逐首相同;
/// 文件夹页的行按页从目录物化,与内存里的歌相同;「重新读取文件标签」挑出的歌相同;「查看全部」那一页的行按页物化,
/// 不可见的歌照样不画。都不装模型、不读整库数组。目录排不出的(要整首歌而文件夹太大)答「要模型」,不答空文件夹。
@MainActor
final class SongsPageFolderReleasedTests: LibraryReadyCatalogFixture {
    /// 源 A 按目录分(扫描根三处),同首页、目录页的建法;歌曲页整库看的是音乐。
    private static let folderSource = LibraryFolderSourceDescriptor(
        sourceID: sourceA, displayName: "A", scanRoots: ["/Music", "/Books", "/Ambient"],
        pathSemantics: .hierarchical, pathEncoding: .native
    )

    /// 夹具之外:一个文件夹里标题、艺人、年份、码率、加入时间都有相等与缺失的歌,外加一首 CUE 分轨(读不了标签)。
    private static func extra(prefix: String) -> [Song] {
        var songs: [Song] = []
        let titles = ["雨", "apple", "Zebra", "第2集", "Apple", "风", "mango", "10 Bells"]
        for (offset, track) in [5, 2, 8, 1, 7, 3, 6, 4].enumerated() {
            var song = Song(
                id: "\(prefix)-mix-\(offset)", title: titles[offset], albumTitle: offset % 2 == 0 ? "Mix" : "mix",
                artistName: (["Ada", "ben", "Cleo", nil] as [String?])[offset % 4], trackNumber: track, discNumber: 1,
                duration: ([200, 180, 200, 0] as [Double])[offset % 4], fileFormat: offset % 3 == 0 ? .mp3 : .flac,
                filePath: "/Music/Mix/\(String(format: "%02d", 9 - offset)) \(titles[offset]).flac", sourceID: sourceA,
                bitRate: offset % 3 == 0 ? nil : 320, bitDepth: offset % 2 == 0 ? 24 : nil, genre: "Pop",
                year: offset % 4 == 0 ? nil : 2001 + offset % 2, serverPlayCount: offset % 3 == 1 ? 3 : nil
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_500_000 + Double(offset % 3))
            song.lastModified = offset % 2 == 0 ? Date(timeIntervalSince1970: 1_600_000_000 + Double(offset % 3)) : nil
            songs.append(song)
        }
        var cue = Song(
            id: "\(prefix)-mix-cue", title: "Cue Track", albumTitle: "Mix", artistName: "Ada", trackNumber: 9,
            fileFormat: .flac, filePath: "/Music/Mix/live.flac", sourceID: sourceA, cueSheetPath: "/Music/Mix/live.cue",
            cueStartTime: 0, cueEndTime: 60
        )
        cue.dateAdded = Date(timeIntervalSince1970: 1_700_500_010)
        songs.append(cue)
        var nested = Song(
            id: "\(prefix)-mix-nested", title: "Deep", albumTitle: "Mix", artistName: "Ada", trackNumber: 1,
            fileFormat: .flac, filePath: "/Music/Mix/Bonus/deep.flac", sourceID: sourceA
        )
        nested.dateAdded = Date(timeIntervalSince1970: 1_700_500_020)
        songs.append(nested)
        return songs
    }

    private func memoryIndex(_ library: MusicLibrary) -> LibraryFolderIndex {
        LibraryFolderIndexBuilder.build(sources: [Self.folderSource], songs: library.musicSongs)
    }

    /// 模型不在内存里时歌曲页那条路:按目录建,只要音乐。
    private func catalogIndex(_ library: MusicLibrary) async throws -> LibraryFolderIndex {
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let descriptor = Self.folderSource
        return try await reader.folderIndex { catalog, isCancelled in
            try LibraryFolderIndexBuilder.build(
                sources: [descriptor],
                catalog: LibraryFolderCatalogInput(catalog: catalog, kinds: [.music], ordersSpokenWordLikeShelf: false),
                unlistedSource: { _ in nil },
                isCancelled: isCancelled
            )
        }
    }

    /// 文件夹(混排的那个)、扫描根、源的根。
    private func probeNodes(_ index: LibraryFolderIndex, prefix: String) throws -> [LibraryFolderNodeID] {
        let leaf = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-mix-0"))
        let root = try XCTUnwrap(index.sourceNode(for: Self.sourceA)?.id)
        let scanRoot = try XCTUnwrap(index.children(of: root).first { $0.kind == .scanRoot }?.id)
        return [leaf, scanRoot, root]
    }

    private static let orders: [LibrarySongSortOrder?] = [nil] + LibrarySongSortOrder.allCases.map(Optional.some)

    private static func label(_ node: LibraryFolderNodeID, _ scope: LibraryFolderBrowserCache.QueryScope,
                              _ order: LibrarySongSortOrder?) -> String {
        "\(node.kind)|\(node.normalizedRelativePath)|\(scope)|\(order?.rawValue ?? "track")"
    }

    /// 模型在内存里时页面给的:同一个文件夹缓存,内存快照由整页的歌按这种排序排好(iOS 的排序值是空的)。
    private func loadedPicture(
        _ library: MusicLibrary, index: LibraryFolderIndex, nodes: [LibraryFolderNodeID]
    ) -> [String: [String]] {
        var picture: [String: [String]] = [:]
        for order in Self.orders {
            let cache = LibraryFolderBrowserCache()
            cache.publish(index)
            cache.followsListSort = order != nil
            let listCache = SongListCache()
            if let order {
                let snapshot = SongListSnapshotBuilder.build(songs: library.musicSongs, order: order)
                listCache.publish(snapshot, pruneRowModels: false, resolve: { _ in nil })
            }
            for node in nodes {
                for scope in [LibraryFolderBrowserCache.QueryScope.visible, .action] {
                    picture[Self.label(node, scope, order)] = cache.orderedSongIDs(in: node, scope: scope, listCache: listCache)
                }
            }
        }
        return picture
    }

    /// 模型不在内存里时:同一个文件夹缓存交了目录的读法,等每个位置照这种排法排好。
    private func catalogPicture(
        _ library: MusicLibrary, index: LibraryFolderIndex, nodes: [LibraryFolderNodeID]
    ) async throws -> [String: [String]] {
        let host = try XCTUnwrap(library.catalogHost)
        var picture: [String: [String]] = [:]
        for order in Self.orders {
            let cache = LibraryFolderBrowserCache()
            cache.publish(index)
            cache.followsListSort = order != nil
            cache.setCatalog(LibraryFolderBrowserCache.CatalogContext(host: host, listOrder: order ?? .title, sortValues: .empty, sortRevision: nil))
            let listCache = SongListCache()
            for node in nodes {
                for scope in [LibraryFolderBrowserCache.QueryScope.visible, .action] {
                    _ = cache.orderedSongIDs(in: node, scope: scope, listCache: listCache)
                    try await waitUntil("\(Self.label(node, scope, order)) answered") {
                        cache.hasCatalogAnswer(in: node, scope: scope)
                    }
                    picture[Self.label(node, scope, order)] = cache.orderedSongIDs(in: node, scope: scope, listCache: listCache)
                }
                XCTAssertFalse(cache.isCatalogPending(node))
            }
        }
        return picture
    }

    #if os(iOS)
    func testPlaceholderReservesTheActualTimelineAndArtworkRowHeights() throws {
        let song = try XCTUnwrap(Self.extra(prefix: "height").first)
        for width: CGFloat in [280, 390, 640] {
            for typeSize in [DynamicTypeSize.large, .accessibility1] {
                func height(_ view: some View) -> CGFloat {
                    let host = UIHostingController(rootView: view
                        .environment(\.songTimelineWidth, width)
                        .environment(\.dynamicTypeSize, typeSize)
                        .environment(AppServices.shared.sourceManager)
                        .environment(AppServices.shared.musicLibrary))
                    return host.sizeThatFits(in: CGSize(width: width, height: 1000)).height
                }
                let placeholder = SongListCatalogPlaceholderRow()
                let timeline = SongTimelineRowContent(song: song, title: song.title, artist: nil, ordinal: 1)
                let artwork = SongArtworkRowContent(song: song, title: song.title, artist: nil, ordinal: 1)
                XCTAssertEqual(height(placeholder.environment(\.songListAppearance, .timeline)), height(timeline), accuracy: 0.5)
                XCTAssertEqual(height(placeholder.environment(\.songListAppearance, .artwork)), height(artwork), accuracy: 0.5)
            }
        }
    }
    #endif

    func testFolderSongsInEveryOrderAndTheirRowsMatchTheLoadedPageWhileReleased() async throws {
        let prefix = "u9b-folders"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.extra(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let memory = memoryIndex(library)
        let nodes = try probeNodes(memory, prefix: prefix)
        let loaded = loadedPicture(library, index: memory, nodes: nodes)
        let leafVisible = { (order: LibrarySongSortOrder?) in loaded[Self.label(nodes[0], .visible, order)] ?? [] }
        XCTAssertEqual(leafVisible(nil).count, 9, "the mixed folder's own songs")
        XCTAssertNotEqual(leafVisible(nil), leafVisible(.title), "the orders differ on the fixture")
        XCTAssertNotEqual(leafVisible(.artist), leafVisible(.artistDescending))
        let loadedSongs = Dictionary(library.visibleSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // 比的是歌从哪里来:模型在内存里逐首按 id 问资料库,放掉之后按段从目录取。规则同
        // `canRereadTags(songID:expectedSourceID:)`:先看源,再看这首能不能读。
        let isReadable: @MainActor (Song) -> Bool = { $0.cueSheetPath == nil }
        let asksLoaded: (String) -> Bool = { id in
            library.song(id: id).map { $0.sourceID == Self.sourceA && isReadable($0) } ?? false
        }
        let leafAll = loaded[Self.label(nodes[0], .action, nil)] ?? []
        let loadedReadable = leafAll.filter(asksLoaded)
        XCTAssertFalse(loadedReadable.contains("\(prefix)-mix-cue"), "a CUE track is not re-read")
        XCTAssertFalse(loadedReadable.isEmpty)

        let before = try await releaseForReal(library)
        let index = try await catalogIndex(library)
        let released = try await catalogPicture(library, index: index, nodes: nodes)
        for key in loaded.keys.sorted() {
            XCTAssertEqual(released[key], loaded[key], key)
        }
        XCTAssertEqual(released.count, loaded.count)

        // 文件夹页的行:按页从目录物化,与内存里的歌逐首相同(曲目顺序与一种跟着排序的)。
        let host = try XCTUnwrap(library.catalogHost)
        for order in [nil, LibrarySongSortOrder.artistDescending] as [LibrarySongSortOrder?] {
            let cache = LibraryFolderBrowserCache()
            cache.publish(index)
            cache.followsListSort = order != nil
            cache.setCatalog(LibraryFolderBrowserCache.CatalogContext(host: host, listOrder: order ?? .title, sortValues: .empty, sortRevision: nil))
            XCTAssertTrue(cache.servesFromCatalog)
            for node in nodes {
                // 多选时文件夹行只看成员:与模型在内存里时那一份的成员相同,不为它在后台排。
                XCTAssertEqual(Set(cache.memberSongIDs(in: node, listCache: SongListCache())),
                               Set(loaded[Self.label(node, .action, order)] ?? []), "members of \(node)")
                _ = cache.orderedSongIDs(in: node, scope: .visible, listCache: SongListCache())
                try await waitUntil("rows of \(node)") { cache.hasCatalogAnswer(in: node, scope: .visible) }
                let ids = cache.orderedSongIDs(in: node, scope: .visible, listCache: SongListCache())
                cache.prefetch(in: node, visibleRange: 0..<ids.count)
                for (position, id) in ids.enumerated() {
                    try await waitUntil("row \(position) of \(node)") {
                        cache.catalogRowModel(in: node, at: position, id: id) != nil
                    }
                    XCTAssertEqual(cache.catalogRowModel(in: node, at: position, id: id)?.song, loadedSongs[id], "row \(position)")
                }
            }
            cache.setCatalog(nil)
            XCTAssertFalse(cache.servesFromCatalog, "the page takes the memory path back")
        }

        // 重新读取文件标签:挑出的歌与模型在内存里时逐首问的相同;点文件夹自己(连同子文件夹)挑到的是同一批,
        // 读不了的 CUE 分轨另外数着。
        let journal = TagRereadJournal(directory: directory.appendingPathComponent("tag-rereads", isDirectory: true))
        let named = await library.tagRereadSelection(in: .songs(leafAll), sourceID: Self.sourceA, journal: journal)
        XCTAssertEqual(named?.ids.inMemory, loadedReadable)
        let folder = await library.tagRereadSelection(in: .folder(nodes[0], index), sourceID: Self.sourceA, journal: journal)
        XCTAssertEqual(Set(folder?.ids.inMemory ?? []), Set(loadedReadable))
        XCTAssertEqual(folder?.tally.readable, loadedReadable.count)
        XCTAssertEqual(folder?.tally.withoutOwnTags, leafAll.count - loadedReadable.count)
        assertNoLoadAndNoArrayRead(library, since: before, "songs page folders while released")

        // 要整首歌才能排(按艺人)而文件夹比上限大:由目录排行号,先后不变;以前停在「要模型」上,页面一直转圈。
        let limit = LibraryFolderBrowserCache.catalogSongLimit
        LibraryFolderBrowserCache.catalogSongLimit = 2
        defer { LibraryFolderBrowserCache.catalogSongLimit = limit }
        let held = LibraryFolderBrowserCache()
        held.publish(index)
        held.followsListSort = true
        held.setCatalog(LibraryFolderBrowserCache.CatalogContext(host: host, listOrder: .artist, sortValues: .empty, sortRevision: nil))
        XCTAssertEqual(held.orderedSongIDs(in: nodes[0], scope: .visible, listCache: SongListCache()), [])
        XCTAssertTrue(held.isCatalogPending(nodes[0]), "still pending: not an empty folder")
        try await waitUntil("artist order past the limit") { held.hasCatalogAnswer(in: nodes[0], scope: .visible) }
        XCTAssertFalse(held.isCatalogPending(nodes[0]), "the spinner ends")
        XCTAssertEqual(held.orderedSongIDs(in: nodes[0], scope: .visible, listCache: SongListCache()), leafVisible(.artist))
        held.setCatalog(LibraryFolderBrowserCache.CatalogContext(host: host, listOrder: .title, sortValues: .empty, sortRevision: nil))
        _ = held.orderedSongIDs(in: nodes[0], scope: .visible, listCache: SongListCache())
        try await waitUntil("title order answered") { held.hasCatalogAnswer(in: nodes[0], scope: .visible) }
        XCTAssertEqual(held.orderedSongIDs(in: nodes[0], scope: .visible, listCache: SongListCache()), leafVisible(.title))
        assertNoLoadAndNoArrayRead(library, since: before, "the cache itself never loads the model")
    }

    /// 扫描期间目录一直在变:第一次打开的文件夹照样排得出来,不是每变一次就取消重来、一直转圈;停下来以后按最新的补一次。
    func testAFolderIsSortedWhileTheCatalogKeepsChanging() async throws {
        let prefix = "u9b-scan"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.extra(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        _ = try await releaseForReal(library)
        let index = try await catalogIndex(library)
        let revisions = try XCTUnwrap(library.catalogHost).revisions
        let node = try probeNodes(index, prefix: prefix)[0]
        let cache = LibraryFolderBrowserCache()
        cache.publish(index)
        cache.followsListSort = true
        cache.setCatalog(LibraryFolderBrowserCache.CatalogContext(
            host: try XCTUnwrap(library.catalogHost), listOrder: .title, sortValues: .empty, sortRevision: nil
        ))
        let listCache = SongListCache()
        let deadline = ContinuousClock.now + .seconds(10)
        while cache.isCatalogPending(node), ContinuousClock.now < deadline {
            // 又落了一批,页面跟着重画。
            revisions.apply(.everything(revision: revisions.catalogRevision))
            _ = cache.orderedSongIDs(in: node, scope: .visible, listCache: listCache)
            for _ in 0..<3 { await Task.yield() }
        }
        XCTAssertFalse(cache.isCatalogPending(node), "the first order is shown while the scan goes on")
        XCTAssertFalse(cache.orderedSongIDs(in: node, scope: .visible, listCache: listCache).isEmpty)

        try await waitUntil("the newest content") {
            _ = cache.orderedSongIDs(in: node, scope: .visible, listCache: listCache)
            return cache.hasCatalogAnswer(in: node, scope: .visible)
        }
        cache.setCatalog(nil)
    }

    /// 一次要排好几秒的文件夹,曲库再变时隔得久;排得快的照旧攒 300 毫秒。
    func testACostlyFolderIsSortedLessOften() {
        let finished = ContinuousClock.now
        func wait(_ cost: Duration, after elapsed: Duration) -> Duration {
            CatalogResortPace(cost: cost, finishedAt: finished).wait(now: finished.advanced(by: elapsed))
        }
        XCTAssertEqual(wait(.milliseconds(3), after: .zero), .milliseconds(300))
        XCTAssertEqual(wait(.seconds(2), after: .seconds(5)), .seconds(35))
        XCTAssertEqual(wait(.seconds(2), after: .seconds(90)), .milliseconds(300))
        XCTAssertEqual(wait(.seconds(30), after: .zero), .seconds(60), "never longer than a minute")
    }

    /// 一层层推进去的文件夹页比留答案的上限多、跟着列表按标题排:每次变化后每一页都重画、读自己的歌与成员。
    /// 开着的页面不互相挤掉、反复重排(原来永远排不齐);换成倒序后眼前这层正好倒过来;成员不排整棵子树,
    /// 「播放全部」点下去才按倒序排整棵子树,与照原来排好等它的那一份相同。
    func testADeepFolderStackSettlesAndFollowsADirectionChange() async throws {
        let prefix = "u9b-deep"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.extra(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let before = try await releaseForReal(library)
        let index = try await catalogIndex(library)
        let host = try XCTUnwrap(library.catalogHost)
        let leaf = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-mix-0"))
        var pages: [LibraryFolderNodeID] = []
        var queue = [try XCTUnwrap(index.sourceNode(for: Self.sourceA)?.id)]
        while let next = queue.first, pages.count < 7 || !pages.contains(leaf) {
            queue.removeFirst()
            pages.append(next)
            queue += index.children(of: next).filter { $0.kind == .scanRoot || $0.kind == .folder }.map(\.id)
        }
        let slotLimit = LibraryFolderBrowserCache.catalogSlotLimit
        LibraryFolderBrowserCache.catalogSlotLimit = 3
        defer { LibraryFolderBrowserCache.catalogSlotLimit = slotLimit }
        XCTAssertTrue(pages.contains(leaf))
        XCTAssertGreaterThan(pages.count, LibraryFolderBrowserCache.catalogSlotLimit, "more open pages than kept answers")

        let cache = LibraryFolderBrowserCache()
        cache.publish(index)
        cache.followsListSort = true
        let listCache = SongListCache()
        func show(_ order: LibrarySongSortOrder) async throws -> [String] {
            cache.setCatalog(LibraryFolderBrowserCache.CatalogContext(host: host, listOrder: order, sortValues: .empty, sortRevision: nil))
            for _ in 0..<200 {
                let revision = cache.catalogRevision
                for page in pages {
                    _ = cache.orderedSongIDs(in: page, scope: .visible, listCache: listCache)
                    _ = cache.memberSongIDs(in: page, listCache: listCache)
                }
                if pages.allSatisfy({ cache.hasCatalogAnswer(in: $0, scope: .visible) }) { break }
                try await waitUntil("\(order.rawValue): next answer") { cache.catalogRevision != revision }
            }
            XCTAssertTrue(pages.allSatisfy { cache.hasCatalogAnswer(in: $0, scope: .visible) }, "\(order.rawValue): every open page answered")
            let settled = cache.catalogRevision
            try await Task.sleep(for: .milliseconds(300))
            for page in pages { _ = cache.orderedSongIDs(in: page, scope: .visible, listCache: listCache) }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(cache.catalogRevision, settled, "\(order.rawValue): no re-sorting once every open page has its answer")
            XCTAssertFalse(pages.contains { cache.hasCatalogAnswer(in: $0, scope: .action) }, "members never sort a subtree")
            return cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        }
        let ascending = try await show(.title)
        let descending = try await show(.titleDescending)
        XCTAssertEqual(ascending.count, 9)
        XCTAssertEqual(descending, Array(ascending.reversed()))

        let playAll = await cache.orderedActionSongIDs(in: leaf, listCache: listCache)
        let reference = LibraryFolderBrowserCache()
        reference.publish(index)
        reference.followsListSort = true
        reference.setCatalog(LibraryFolderBrowserCache.CatalogContext(host: host, listOrder: .titleDescending, sortValues: .empty, sortRevision: nil))
        _ = reference.orderedSongIDs(in: leaf, scope: .action, listCache: listCache)
        try await waitUntil("reference subtree answered") { reference.hasCatalogAnswer(in: leaf, scope: .action) }
        XCTAssertEqual(playAll, reference.orderedSongIDs(in: leaf, scope: .action, listCache: listCache))
        XCTAssertEqual(Set(playAll), Set(cache.memberSongIDs(in: leaf, listCache: listCache)))
        XCTAssertTrue(playAll.contains("\(prefix)-mix-nested"), "the whole subtree")
        assertNoLoadAndNoArrayRead(library, since: before, "a deep folder stack while released")
    }

    func testDeepFolderSortOrderChangesDirectlyOnCacheWhenRootPageIsOffScreen() async throws {
        let prefix = "u9b-offscreen-sort"
        let previousFollows = UserDefaults.standard.object(forKey: LibraryFolderSongOrderPreference.followsListSortKey)
        let previousOrder = UserDefaults.standard.object(forKey: LibrarySongSortOrderPreference.storageKey)
        defer {
            UserDefaults.standard.set(previousFollows, forKey: LibraryFolderSongOrderPreference.followsListSortKey)
            UserDefaults.standard.set(previousOrder, forKey: LibrarySongSortOrderPreference.storageKey)
        }

        var extraSongs = Self.extra(prefix: prefix)
        extraSongs.append(Song(
            id: "\(prefix)-mix-alpha-sub", title: "AlphaSubSong", albumTitle: "Mix", artistName: "Ada", trackNumber: 1,
            fileFormat: .flac, filePath: "/Music/Mix/AlphaSub/alpha.flac", sourceID: Self.sourceA
        ))
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: extraSongs)
        await assertShadowMatches(library, "fixture")
        let before = try await releaseForReal(library)
        let index = try await catalogIndex(library)
        let host = try XCTUnwrap(library.catalogHost)
        let leaf = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-mix-0"))

        let cache = LibraryFolderBrowserCache(sortOrder: .title, followsListSort: false)
        defer { cache.setCatalog(nil) }
        cache.publish(index)
        cache.setCatalog(LibraryFolderBrowserCache.CatalogContext(
            host: host, listOrder: .title, sortValues: .empty, sortRevision: nil
        ))
        var observedSelections: [(SongListView.SongSortOrder, Bool)] = []
        cache.onSortSelectionChanged = { order, follows in
            observedSelections.append((order, follows))
        }
        let listCache = SongListCache()

        // 曲目顺序 -> 跟随列表标题升序 -> 降序 -> 再切回升序: 全程不经过根页面 .onChange 手工重设 CatalogContext。
        _ = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        try await waitUntil("track order answered") { cache.hasCatalogAnswer(in: leaf, scope: .visible) }
        let trackIDs = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)

        cache.setFollowsListSort(true)
        _ = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        try await waitUntil("title ascending answered") { cache.hasCatalogAnswer(in: leaf, scope: .visible) }
        let ascIDs = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        let ascChildren = Array(cache.childIDs(of: leaf))
        XCTAssertNotEqual(ascIDs, trackIDs)

        cache.setSortOrder(.titleDescending)
        XCTAssertEqual(LibrarySongSortOrderPreference.load(), .titleDescending)
        XCTAssertEqual(cache.catalog?.listOrder, .titleDescending)
        let descChildren = Array(cache.childIDs(of: leaf))
        XCTAssertEqual(ascChildren.count, 2)
        XCTAssertEqual(descChildren, Array(ascChildren.reversed()))
        _ = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        try await waitUntil("title descending answered") { cache.hasCatalogAnswer(in: leaf, scope: .visible) }
        let descIDs = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        XCTAssertEqual(descIDs, Array(ascIDs.reversed()))

        // 快速连切 .title -> .titleDescending -> .title: 在途旧任务被取消, 最终稳定停在升序。
        cache.setSortOrder(.title)
        _ = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        cache.setSortOrder(.titleDescending)
        _ = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        cache.setSortOrder(.title)
        _ = cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache)
        try await waitUntil("rapid toggle settles on ascending") { cache.hasCatalogAnswer(in: leaf, scope: .visible) }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(cache.orderedSongIDs(in: leaf, scope: .visible, listCache: listCache), ascIDs)
        XCTAssertEqual(LibrarySongSortOrderPreference.load(), .title)
        XCTAssertFalse(observedSelections.isEmpty)
        assertNoLoadAndNoArrayRead(library, since: before, "direct folder cache sort toggle while released")
    }

    func testFolderSongsAnswerFromTheCatalogAfterALaunchThatNeverLoadedTheModel() async throws {
        let name = "u9b-launch"
        let (source, library) = try await launchWithoutTheSongModel(name)
        let memory = memoryIndex(source)
        let leaf = try XCTUnwrap(memory.nodeID(containingSongID: "\(name)-blue-1"))
        let root = try XCTUnwrap(memory.sourceNode(for: Self.sourceA)?.id)
        let loaded = loadedPicture(source, index: memory, nodes: [leaf, root])
        let before = TwinBaseline()
        let released = try await catalogPicture(library, index: try await catalogIndex(library), nodes: [leaf, root])
        for key in loaded.keys.sorted() {
            XCTAssertEqual(released[key], loaded[key], key)
        }
        assertNoLoadAndNoArrayRead(library, since: before, "songs page folders after an unloaded launch")
    }

    /// 「查看全部」那一页:id 照旧(歌单成员里有停用源的歌、目录里没有的 id),行按页从目录物化,可见的与内存里的歌相同,
    /// 不可见的照样不画;模型在内存里时不建,照原来按 id 取。
    func testSeeAllRowsArePagedFromTheCatalogLikeTheLoadedPage() async throws {
        let prefix = "u9b-see-all"
        let songs = Self.fixture(prefix: prefix)
        let (library, _) = try makeLaunchedTwin(prefix, songs: songs)
        await assertShadowMatches(library, "fixture")
        let ids = ["\(prefix)-comp-2", "\(prefix)-blueb-1", "\(prefix)-blue-3", "ghost-song", "\(prefix)-cue-2", "\(prefix)-rain"]
        let loaded = ids.map { library.unobservedVisibleSong(id: $0) }
        XCTAssertNil(loaded[1], "a song of the disabled source is not shown")
        XCTAssertNil(loaded[3])
        let rows = SearchCollectionRows()
        await rows.refresh(ids: ids, library: library)
        XCTAssertNotNil(rows.rows, "single-track: rows are paged from the catalog")

        let before = try await releaseForReal(library)
        await rows.refresh(ids: ids, library: library)
        rows.prefetch(visibleRange: 0..<ids.count)
        let paged = try XCTUnwrap(rows.rows, "rows are paged from the catalog")
        for (position, id) in ids.enumerated() {
            let item = await paged.waitForItem(at: position)
            XCTAssertEqual(item?.id == id ? item : nil, loaded[position], "row \(position)")
            XCTAssertEqual(rows.song(at: position, id: id, library: library), loaded[position], "row \(position)")
        }
        rows.stop()
        XCTAssertNil(rows.rows)
        assertNoLoadAndNoArrayRead(library, since: before, "see-all rows while released")
    }

    #if os(iOS)
    /// 搜索结果里点开的文件夹那一页(400 首):要定位的歌在第 60、150、300 行时,列表滚到那一行。
    /// 滚动目标在行里面时,懒加载列表找不到还没建出来的行,列表停在顶上。
    /// 定位走 `initialLocation`,与「定位正在播放」同一条 `SongListLocation.locate` 与 `songLocationReader`。
    func testSearchFolderPageLocatesSongsFarDownALongFolder() async throws {
        let prefix = "u9b-see-all-locate"
        let marked = [60: "Marigold Harbor", 150: "Velvet Comet", 300: "Quiet Orchard"]
        let songs = Self.longFolder(prefix: prefix, count: 400, titles: marked)
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: songs)
        await assertShadowMatches(library, "long folder")
        let result = try searchFolderResult(library, ids: songs.map(\.id))
        let sources = searchFolderSources(prefix)

        for (row, title) in marked.sorted(by: { $0.key < $1.key }) {
            let window = try host(searchFolderPage(result, library: library, sources: sources, locating: songs[row].id))
            defer { unhost(window) }
            let shown = try await waitForText(title, in: window)
            XCTAssertTrue(shown, "row \(row): the located song is scrolled on screen")
            let scroll = try XCTUnwrap(scrollViews(in: window).max { $0.contentSize.height < $1.contentSize.height })
            XCTAssertGreaterThan(scroll.contentOffset.y + scroll.adjustedContentInset.top, 1_000,
                                 "row \(row): the list scrolled away from the top")
        }
    }

    /// 同一页上删掉一首:那一页重新读完之后这一行不留空位,与没有这首歌的同一页一样高;只有还在读的那一页才占位。
    func testSearchFolderPageDropsTheRowOfADeletedSong() async throws {
        let prefix = "u9b-see-all-delete"
        let songs = Self.longFolder(prefix: prefix, count: 6)
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: songs)
        await assertShadowMatches(library, "short folder")
        let deleted = songs[2]
        let sources = searchFolderSources(prefix)

        let withoutDeleted = try searchFolderResult(library, ids: songs.map(\.id).filter { $0 != deleted.id })
        let reference = try host(searchFolderPage(withoutDeleted, library: library, sources: sources))
        let expected = try await settledContentHeight(in: reference)
        unhost(reference)

        let result = try searchFolderResult(library, ids: songs.map(\.id))
        let window = try host(searchFolderPage(result, library: library, sources: sources))
        defer { unhost(window) }
        let before = try await settledContentHeight(in: window)
        XCTAssertGreaterThan(before, expected + 20, "the song's row takes room before it is deleted")

        _ = library.deleteSongs([deleted])
        try await waitUntil("the deleted song's row leaves no gap") { abs(self.contentHeight(in: window) - expected) < 1 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(contentHeight(in: window), expected, accuracy: 1, "no empty row stays where the deleted song was")
    }

    private static func longFolder(prefix: String, count: Int, titles: [Int: String] = [:]) -> [Song] {
        (0..<count).map { row in
            var song = Song(
                id: "\(prefix)-row-\(row)", title: titles[row] ?? String(format: "Lantern %03d", row),
                albumTitle: "Long Folder", artistName: "Ada", trackNumber: row + 1, discNumber: 1, duration: 180,
                fileFormat: .flac, filePath: String(format: "/Music/Long Folder/%03d.flac", row), sourceID: sourceA
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_700_000 + Double(row))
            return song
        }
    }

    private func searchFolderResult(_ library: MusicLibrary, ids: [String]) throws -> SearchCollectionResult {
        let first = try XCTUnwrap(ids.first)
        let songs = ids.compactMap { library.song(id: $0) }
        let index = LibraryFolderIndexBuilder.build(sources: [Self.folderSource], songs: songs)
        let node = try XCTUnwrap(index.nodeID(containingSongID: first))
        return SearchCollectionResult(target: .folder(node), title: "Long Folder", detail: "",
                                      folder: SearchFolderSelection(index: index, nodeID: node))
    }

    private func searchFolderSources(_ name: String) -> SourcesStore {
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("\(name)-sources"))
        store.add(MusicSource(id: Self.sourceA, name: "Music", type: .webdav))
        return store
    }

    private func searchFolderPage(
        _ result: SearchCollectionResult, library: MusicLibrary, sources: SourcesStore, locating songID: String? = nil
    ) -> some View {
        let services = AppServices.shared
        return NavigationStack {
            SearchCollectionDetailView(result: result, initialLocation: songID.map { SongLibraryLocationRequest(songID: $0) })
        }
        .environment(library).environment(sources).environment(services.playerService)
        .environment(services.sourceManager).environment(services.scanService)
        .environment(services.metadataBackfill).environment(services.scraperService)
        .environment(services.scraperSettingsStore).environment(services.themeService)
        .environment(services.batchRemoval).environment(services.musicIntelligence)
        .environment(services.playbackSettingsStore).environment(services.coverTintProvider)
        .environment(\.appNavigationMode, .standard)
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        var found = view.subviews.flatMap { scrollViews(in: $0) }
        if let scroll = view as? UIScrollView { found.append(scroll) }
        return found
    }

    private func contentHeight(in window: UIWindow) -> CGFloat {
        window.layoutIfNeeded()
        return scrollViews(in: window).map(\.contentSize.height).max() ?? 0
    }

    /// 行从内存那条路换成按页物化、页读完之后,内容高度连续半秒不变。
    private func settledContentHeight(in window: UIWindow) async throws -> CGFloat {
        var height: CGFloat = -1
        var steady = 0
        let deadline = ContinuousClock.now + .seconds(10)
        while steady < 5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            let next = contentHeight(in: window)
            steady = next > 0 && abs(next - height) < 0.5 ? steady + 1 : 0
            height = next
        }
        XCTAssertEqual(steady, 5, "the page settles")
        return height
    }

    /// 窗口此刻画出来的字里有没有 `text`(比较时去掉空白)。
    private func waitForText(_ text: String, in window: UIWindow, timeout: Duration = .seconds(10)) async throws -> Bool {
        let wanted = text.filter { !$0.isWhitespace }
        let deadline = ContinuousClock.now + timeout
        repeat {
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
            let recognized = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            if recognized.joined().filter({ !$0.isWhitespace }).contains(wanted) { return true }
            try await Task.sleep(for: .milliseconds(150))
        } while ContinuousClock.now < deadline
        return false
    }
    #endif
}
