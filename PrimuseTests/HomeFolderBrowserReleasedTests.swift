import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 6c 单元 4 U9a:「目录」页打开的文件夹在歌曲模型放掉之后照样列出它的歌 —— 同样的歌、同样的先后(每一种「目录」顺序),
/// 行按页从曲库目录物化成与模型在内存里时相同的歌;作用于整个文件夹的「播放」队列、「下载整个文件夹」、「专辑元数据」
/// 与模型在内存里时相同;歌曲页多选按目录修剪的结果与按内存修剪的相同。都不装模型、不读整库数组。目录答不了时什么都不做。
@MainActor
final class HomeFolderBrowserReleasedTests: LibraryReadyCatalogFixture {
    func testLargeFolderOnlyBuildsNearbyChildRowsAndCanScrollToTheLastFolder() async throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "wide", displayName: "Music", scanRoots: ["/Music"], pathSemantics: .hierarchical
        )
        let songs = (0..<640).map { number in
            Song(id: "song-\(number)", title: "Track", fileFormat: .flac,
                 filePath: "/Music/Folder \(number)/track.flac", sourceID: "wide")
        }
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let root = try XCTUnwrap(index.sourceNode(for: "wide"))
        let children = LibraryFolderBrowsePolicy.displayedChildIDs(in: index, of: root.id)
        XCTAssertEqual(children.count, songs.count)
        let first = try XCTUnwrap(children.first)
        let last = try XCTUnwrap(children.last)
        let model = HomeDiscoveryModel()
        model.publish(
            index: index, songs: [:], covers: [:],
            request: .init(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: [source]),
            metadataToken: UUID(), directoryNames: [:]
        )
        let constructed = Box(Set<LibraryFolderNodeID>())
        func pin(_ id: LibraryFolderNodeID) -> some View {
            constructed.value.insert(id)
            return Image(systemName: "heart")
        }
        let services = AppServices.shared
        let window = try host(
            NavigationStack {
                HomeFolderDetailScrollView(
                    nodeID: root.id, order: .trackOrder, songList: HomeFolderSongList(),
                    songLocation: SongListLocation(), childContextMenu: { _ in EmptyView() }, pinButton: pin
                )
            }
            .environment(model).environment(services.musicLibrary).environment(services.playerService)
        )
        defer { unhost(window) }
        try await waitUntil("first folder is mounted") { constructed.value.contains(first) }
        XCTAssertLessThan(constructed.value.count, 100)
        XCTAssertFalse(constructed.value.contains(last))

        func folderScroll(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > 30_000 { return scroll }
            for child in view.subviews {
                if let found = folderScroll(child) { return found }
            }
            return nil
        }
        try await waitUntil("offscreen folder heights are reserved") { folderScroll(window) != nil }
        let scroll = try XCTUnwrap(folderScroll(window))
        let height = scroll.contentSize.height
        let middle = children[children.count / 2]
        scroll.setContentOffset(CGPoint(x: 0, y: (height - scroll.bounds.height) / 2), animated: false)
        try await waitUntil("middle folder is reachable") { constructed.value.contains(middle) }
        XCTAssertFalse(constructed.value.contains(last))
        XCTAssertEqual(scroll.contentSize.height, height, accuracy: 1)
        scroll.setContentOffset(CGPoint(x: 0, y: height - scroll.bounds.height), animated: false)
        try await waitUntil("last folder is reachable") { constructed.value.contains(last) }
        XCTAssertEqual(scroll.contentSize.height, height, accuracy: 1)
        XCTAssertLessThan(constructed.value.count, 200)
    }

    func testFolderWindowsKeepSongOriginStableThroughFastScrollAndShrink() throws {
        let count = 29_369
        for rowHeight: CGFloat in [60, 80, 144] {
            for row in [0, 15, 16, 14_701, count - 1, count + 500] {
                let window = HomeFolderRowWindow(
                    count: count, firstVisible: row, viewportHeight: 850, rowHeight: rowHeight
                )
                XCTAssertLessThan(window.range.count, 64)
                let start = min(row, count - 1)
                let end = min(count - 1, start + Int(ceil(850 / rowHeight)))
                XCTAssertTrue(window.range.contains(start) && window.range.contains(end))
                let rendered = CGFloat(window.range.count) * (try XCTUnwrap(window.fixedHeight))
                XCTAssertEqual(window.leadingHeight + rendered + window.trailingHeight, CGFloat(count) * rowHeight)
            }
        }
        for remaining in [0, 3] {
            let window = HomeFolderRowWindow(count: remaining, firstVisible: count, viewportHeight: 850, rowHeight: 80)
            XCTAssertEqual(window.range, 0..<remaining)
            XCTAssertNil(window.fixedHeight)
            XCTAssertEqual(window.leadingHeight + window.trailingHeight, 0)
        }
    }

    func testBrowserRecoversMissingIndexWhenPlayerClosesWithoutReturningHome() async throws {
        let (library, _) = try makeLaunchedTwin("folder-return", songs: Self.fixture(prefix: "return"))
        await assertShadowMatches(library, "folder return")
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        store.add(MusicSource(id: Self.sourceA, name: "Music", type: .webdav))
        let model = HomeDiscoveryModel()
        func screen(covered: Bool) -> some View {
            withFolderPageServices(
                NavigationStack { HomeFolderBrowser(showsInlineBack: true) }, model: model, library: library, sources: store
            )
            .environment(\.scenePhase, .active)
            .environment(\.playerCoversContent, covered)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: screen(covered: true))
        window.rootViewController = controller
        window.isHidden = false
        defer { unhost(window) }
        controller.view.layoutIfNeeded()
        await Task.yield()
        XCTAssertNil(model.index)

        controller.rootView = screen(covered: false)
        try await waitUntil("visible browser loads without a home observer", timeout: .seconds(4)) {
            model.index?.sourceNode(for: Self.sourceA) != nil
        }
        XCTAssertNotNil(model.index?.nodeID(containingSongID: "return-blue-1"))
    }

    /// 目录页连同它列出的歌曲行要的服务,和 App 里注入的一样:少一个,行一出现测试进程就退出。
    private func withFolderPageServices(
        _ page: some View, model: HomeDiscoveryModel, library: MusicLibrary, sources: SourcesStore
    ) -> some View {
        let services = AppServices.shared
        return page
            .environment(model).environment(library).environment(sources)
            .environment(services.playerService).environment(services.sourceManager)
            .environment(services.scanService).environment(services.themeService)
            .environment(services.batchRemoval).environment(services.metadataBackfill)
            .environment(services.scraperService).environment(services.scraperSettingsStore)
            .environment(services.musicIntelligence).environment(services.playbackSettingsStore)
            .environment(services.coverTintProvider)
    }

    /// 停在目录页退到后台再回来:页面用的索引留着,回来不清空、不整库重建。后台的内存告警照样放,回前台页面自己重建;
    /// 离开目录页后退后台照旧放。
    func testFolderPageKeepsItsIndexThroughTheBackground() async throws {
        let (library, _) = try makeLaunchedTwin("folder-background", songs: Self.fixture(prefix: "background"))
        await assertShadowMatches(library, "folder background")
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        store.add(MusicSource(id: Self.sourceA, name: "Music", type: .webdav))
        let model = HomeDiscoveryModel()
        let folder = LibraryFolderNodeID(sourceID: Self.sourceA, kind: .source, normalizedRelativePath: "")
        func screen(_ phase: ScenePhase, showsFolder: Bool = true) -> some View {
            withFolderPageServices(
                NavigationStack {
                    if showsFolder { HomeFolderBrowser(nodeID: folder) } else { Color.clear }
                },
                model: model, library: library, sources: store
            )
            .environment(\.scenePhase, phase)
            .environment(\.playerCoversContent, false)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let controller = UIHostingController(rootView: screen(.active))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKey()
        }
        func move(through phases: [ScenePhase]) {
            for phase in phases {
                controller.rootView = screen(phase)
                controller.view.layoutIfNeeded()
            }
        }
        try await waitUntil("the folder page loads", timeout: .seconds(4)) { model.index?.node(withID: folder) != nil }
        // 歌曲行真画出来了才往下走:行还没出现就结束的话,缺哪个服务都看不出来。
        let titles = Self.fixture(prefix: "background").filter { $0.sourceID == Self.sourceA }.map(\.title)
        try await waitUntil("the folder page lists its songs") {
            window.layoutIfNeeded()
            return AccessibilityTreeForTests.first(in: window) { element in
                guard let label = element.accessibilityLabel else { return false }
                return titles.contains { label.contains($0) }
            } != nil
        }
        let shown = try XCTUnwrap(model.index)

        move(through: [.inactive, .background])
        // 观察者在 App 真到后台时调的就是这一步(测试宿主一直在前台,不会自己调)。
        XCTAssertFalse(model.releaseRebuildableIndex(keepingVisible: true), "a folder page is showing")
        move(through: [.inactive, .active])
        await Task.yield()
        XCTAssertTrue(model.index === shown, "back in the foreground: the same index, nothing rebuilt")
        if HomeDiscoveryModel.isApplicationForegroundActive {
            NotificationCenter.default.post(name: .primuseMemoryPressure, object: nil)
            XCTAssertTrue(model.index === shown, "memory pressure in the foreground keeps what the page shows")
        }

        move(through: [.inactive, .background])
        XCTAssertTrue(model.releaseRebuildableIndex(keepingVisible: false), "memory pressure in the background")
        XCTAssertNil(model.index)
        move(through: [.inactive, .active])
        try await waitUntil("the page rebuilds its index back in the foreground", timeout: .seconds(4)) {
            model.index?.node(withID: folder) != nil
        }

        controller.rootView = screen(.active, showsFolder: false)
        controller.view.layoutIfNeeded()
        try await waitUntil("left the folder page: the background releases again") {
            model.releaseRebuildableIndex(keepingVisible: true)
        }
        XCTAssertNil(model.index)
    }

    /// 退后台(`keepingVisible`)时有目录页登记着就留着索引;后台的内存告警、注销之后照旧放。
    func testVisibleFolderPagesDecideWhetherTheIndexIsReleased() {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "keep", displayName: "Music", scanRoots: ["/Music"], pathSemantics: .hierarchical
        )
        let songs = (0..<3).map {
            Song(id: "keep-\($0)", title: "Song \($0)", fileFormat: .flac, filePath: "/Music/A/\($0).flac", sourceID: "keep")
        }
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let model = HomeDiscoveryModel()
        let request = HomeDiscoveryModel.Request(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: [source])
        func publish() {
            model.publish(index: index, songs: [:], covers: [:], request: request, metadataToken: UUID(), directoryNames: [:])
        }
        let page = UUID(), childPage = UUID()
        publish()
        model.setIndexVisible(true, for: page)
        model.setIndexVisible(true, for: childPage)
        model.setIndexVisible(false, for: page)
        XCTAssertFalse(model.releaseRebuildableIndex(keepingVisible: true), "the child folder page is still showing")
        XCTAssertTrue(model.index === index)
        XCTAssertTrue(model.releaseRebuildableIndex(keepingVisible: false), "memory pressure in the background")
        XCTAssertNil(model.index)

        publish()
        model.setIndexVisible(false, for: childPage)
        XCTAssertTrue(model.releaseRebuildableIndex(keepingVisible: true), "no folder page is showing")
        XCTAssertNil(model.index)
    }

    private static let orders: [HomeFolderSongOrder] = [
        .trackOrder, .sorted(.title), .sorted(.artistDescending), .sorted(.album), .originalName(ascending: false),
        .titleLanguageFirst(.chineseFirst, ascending: true), .sorted(.dateAddedOldest),
    ]

    /// 夹具之外:一个曲号打乱、标题夹着中英文的文件夹(叶子),扫描根下直接放着的两首(中间节点自己的歌),
    /// 扫描根之外的三首(落在源的「其他」里,源的根上直接列出)。
    private static func extra(prefix: String) -> [Song] {
        var songs: [Song] = []
        func add(_ id: String, _ title: String, artist: String, track: Int?, path: String, added: TimeInterval) {
            var song = Song(
                id: "\(prefix)-\(id)", title: title, albumTitle: "Shuffle", artistName: artist, trackNumber: track,
                discNumber: 1, duration: 200, fileFormat: .flac, filePath: path, sourceID: sourceA, genre: "Pop"
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_400_000 + added)
            songs.append(song)
        }
        let titles = ["雨", "apple", "Zebra", "第2集", "Apple", "风", "mango", "10 Bells"]
        for (offset, track) in [5, 2, 8, 1, 7, 3, 6, 4].enumerated() {
            add("shuffle-\(offset)", titles[offset], artist: ["Ada", "ben", "Cleo"][offset % 3], track: track,
                path: "/Music/Shuffle/\(String(format: "%02d", 9 - offset)) \(titles[offset]).flac", added: Double(offset % 3))
        }
        add("direct-1", "Root Two", artist: "Ada", track: 2, path: "/Music/direct-b.flac", added: 10)
        add("direct-2", "Root One", artist: "Ben", track: nil, path: "/Music/direct-a.flac", added: 11)
        for index in 1...3 {
            add("elsewhere-\(index)", "Away \(4 - index)", artist: "Dee", track: index, path: "/Elsewhere/away-\(index).flac",
                added: 20)
        }
        return songs
    }

    /// 叶子、中间节点、源的根。
    private func probeNodes(_ index: LibraryFolderIndex, prefix: String) throws -> [LibraryFolderNodeID] {
        let leaf = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-shuffle-0"))
        let middle = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-direct-1"))
        let root = try XCTUnwrap(index.sourceNode(for: Self.sourceA)?.id)
        XCTAssertNotEqual(leaf, middle)
        XCTAssertTrue(LibraryFolderBrowsePolicy.displayedSongIDs(in: index, of: root).contains("\(prefix)-elsewhere-1"),
                      "the songs outside the scan roots are listed on the source root")
        return [leaf, middle, root]
    }

    /// 下载请求里的歌:模型在内存里是那一份,放掉了按页取(同 `downloadForOfflineBatch(pages:)` 的取法)。
    private static func songs(of request: HomeFolderDownloadRequest?) async -> [Song] {
        switch request {
        case .songs(let request)?:
            return request.songs
        case .pages(_, let pages)?:
            let feed = OfflineSourceCachePageFeed(pages: pages)
            var songs: [Song] = []
            while let song = await feed.next() { songs.append(song) }
            return songs
        case nil:
            return []
        }
    }

    private struct Picture: Equatable {
        var orders: [String: [String]] = [:]
        var offline: [String] = []
        var batch: [String] = []
    }

    /// 每个节点、页面列出的与「播放」的队列、每种顺序;整个文件夹的下载请求与专辑元数据。
    private func picture(
        _ library: MusicLibrary, index: LibraryFolderIndex, nodes: [LibraryFolderNodeID], expectRowids: Bool
    ) async throws -> Picture {
        var picture = Picture()
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        for node in nodes {
            for scope in [LibraryFolderCatalogSongOrder.Scope.displayed, .descendants] {
                for order in Self.orders {
                    let answer = await HomeFolderSongs.ordered(
                        in: node, scope: scope, index: index, order: order, spokenWordSongIDs: library.spokenWordSongIDs,
                        library: library, wait: .action
                    )
                    let ordered = try XCTUnwrap(answer, "\(node) \(scope) \(order) answered")
                    XCTAssertEqual(ordered.rowids != nil, expectRowids, "rows come from the catalog only while released")
                    picture.orders["\(node.normalizedRelativePath)|\(node.kind)|\(scope)|\(order)"] = ordered.ids
                }
            }
            let request = await HomeFolderSongs.offlineRequest(
                node: try XCTUnwrap(index.node(withID: node)), index: index, library: library, source: source,
                cloudBackedLocalSourceIDs: []
            )
            let answered = try XCTUnwrap(request, "the download request is answered")
            // 模型在内存里是那一份 `[Song]`;放掉了是按页的计划(U12),按下载那一轮的取法一页页取出来比。
            let songs = await Self.songs(of: answered)
            XCTAssertEqual(answered?.count ?? 0, songs.count, "the confirmation's number")
            if case .songs? = answered, expectRowids { XCTFail("released: the paged plan, not one [Song]") }
            picture.offline += songs.map { "\($0.id)|\($0.title)|\($0.filePath)" }
            let batch = Box<BatchSongSelection?>(nil)
            HomeFolderSongs.selectBatch(in: node, index: index, library: library) { batch.value = $0 }
            try await waitUntil("album metadata songs") { batch.value != nil }
            picture.batch += (batch.value?.songs ?? []).map { "\($0.id)|\($0.title)|\($0.albumTitle ?? "-")" }
        }
        return picture
    }

    func testFolderSongsAndFolderActionsMatchTheLoadedOnesWhileReleased() async throws {
        let prefix = "u9a-folders"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.extra(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let memoryIndex = LibraryHubPinsReleasedTests.memoryFolderIndex(library)
        let nodes = try probeNodes(memoryIndex, prefix: prefix)
        let loaded = try await picture(library, index: memoryIndex, nodes: nodes, expectRowids: true)
        XCTAssertGreaterThan(loaded.orders.values.map(\.count).reduce(0, +), 50)
        let leafKey = "\(nodes[0].normalizedRelativePath)|\(nodes[0].kind)|displayed|"
        XCTAssertNotEqual(loaded.orders[leafKey + "\(HomeFolderSongOrder.trackOrder)"],
                          loaded.orders[leafKey + "\(HomeFolderSongOrder.sorted(.title))"], "the orders differ on the fixture")
        XCTAssertFalse(loaded.offline.isEmpty, "something to download")
        let loadedSongs = Dictionary(library.visibleSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let loadedKey = HomeFolderSongList.key(nodeID: nodes[0], order: .trackOrder, model: HomeDiscoveryModel(), library: library)
        XCTAssertNil(loadedKey.revision, "single-track: folder list is keyed on catalog source token, not model revision")
        XCTAssertNotNil(loadedKey.catalogToken)

        let before = try await releaseForReal(library)
        let catalogIndex = try await LibraryHubPinsReleasedTests.catalogFolderIndex(library)
        let released = try await picture(library, index: catalogIndex, nodes: nodes, expectRowids: true)
        XCTAssertEqual(released.orders, loaded.orders, "the same songs in the same order, every node, scope and order")
        XCTAssertEqual(released.offline, loaded.offline, "the same folder download request")
        XCTAssertEqual(released.batch, loaded.batch, "the same album metadata songs")

        // 页面上的那份:先后同上,行按页从目录物化,与模型在内存里时的歌逐首相同。
        let model = HomeDiscoveryModel()
        model.bindLibrary(library)
        model.publish(
            index: catalogIndex, songs: [:], covers: [:],
            request: HomeDiscoveryModel.Request(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: []),
            metadataToken: UUID(), directoryNames: [:], spokenWordSongIDs: library.spokenWordSongIDs
        )
        let list = HomeFolderSongList()
        for node in nodes {
            let key = HomeFolderSongList.key(nodeID: node, order: .sorted(.title), model: model, library: library)
            XCTAssertNil(key.revision)
            await list.refresh(key, model: model, library: library)
            XCTAssertEqual(list.ids(for: node), loaded.orders["\(node.normalizedRelativePath)|\(node.kind)|displayed|\(HomeFolderSongOrder.sorted(.title))"])
            let rows = try XCTUnwrap(list.rows, "rows are paged from the catalog")
            for (position, id) in list.ids(for: node).enumerated() {
                let song = await rows.waitForItem(at: position)
                XCTAssertEqual(song, loadedSongs[id], "row \(position) of \(node)")
            }
            XCTAssertFalse(list.isPending(node))
        }
        // 后台收进一批封面时首页模型的 revision 加一:模型不在内存里时那不是重排文件夹的理由。
        let keyBefore = HomeFolderSongList.key(nodeID: nodes[0], order: .trackOrder, model: model, library: library)
        model.adoptCatalogCovers([nodes[0]: []], for: catalogIndex)
        XCTAssertEqual(HomeFolderSongList.key(nodeID: nodes[0], order: .trackOrder, model: model, library: library), keyBefore)
        assertNoLoadAndNoArrayRead(library, since: before, "folder songs and folder actions while released")

        // 按艺人排序始终在目录端用保底下限完成排序并返回行号。
        let limit = HomeFolderSongs.catalogSongLimit
        HomeFolderSongs.catalogSongLimit = 2
        defer { HomeFolderSongs.catalogSongLimit = limit }
        let orderedFromCatalog = await HomeFolderSongs.ordered(
            in: nodes[0], scope: .displayed, index: catalogIndex, order: .sorted(.artistDescending),
            spokenWordSongIDs: library.spokenWordSongIDs, library: library, wait: .action
        )
        XCTAssertEqual(orderedFromCatalog?.ids, loaded.orders["\(nodes[0].normalizedRelativePath)|\(nodes[0].kind)|displayed|\(HomeFolderSongOrder.sorted(.artistDescending))"])
        XCTAssertNotNil(orderedFromCatalog?.rowids, "ordered in catalog")
    }

    func testFolderSongsAnswerFromTheCatalogAfterALaunchThatNeverLoadedTheModel() async throws {
        let name = "u9a-launch"
        let (source, library) = try await launchWithoutTheSongModel(name)
        let memoryIndex = LibraryHubPinsReleasedTests.memoryFolderIndex(source)
        let leaf = try XCTUnwrap(memoryIndex.nodeID(containingSongID: "\(name)-blue-1"))
        let root = try XCTUnwrap(memoryIndex.sourceNode(for: Self.sourceA)?.id)
        let before = TwinBaseline()
        let catalogIndex = try await LibraryHubPinsReleasedTests.catalogFolderIndex(library)
        for node in [leaf, root] {
            for scope in [LibraryFolderCatalogSongOrder.Scope.displayed, .descendants] {
                for order in Self.orders {
                    let expected = await HomeFolderSongs.ordered(
                        in: node, scope: scope, index: memoryIndex, order: order, spokenWordSongIDs: source.spokenWordSongIDs,
                        library: source, wait: .action
                    )
                    let answered = await HomeFolderSongs.ordered(
                        in: node, scope: scope, index: catalogIndex, order: order, spokenWordSongIDs: library.spokenWordSongIDs,
                        library: library, wait: .action
                    )
                    XCTAssertEqual(answered?.ids, expected?.ids, "\(node) \(scope) \(order)")
                    XCTAssertNotNil(answered?.rowids)
                }
            }
        }
        assertNoLoadAndNoArrayRead(library, since: before, "folder songs after an unloaded launch")
    }

    /// 歌曲页多选:模型在内存里时按这一页的歌(整库是音乐)修剪;放掉之后按目录修剪,结果相同,不装、不读整库数组。
    func testSongsPageSelectionPrunesAgainstTheCatalogLikeTheLoadedPage() async throws {
        let prefix = "u9a-prune"
        let songs = Self.fixture(prefix: prefix)
        let (library, _) = try makeLaunchedTwin(prefix, songs: songs)
        await assertShadowMatches(library, "fixture")
        let chosen = ["\(prefix)-blue-1", "\(prefix)-book-1", "\(prefix)-rain", "\(prefix)-pod-1", "\(prefix)-comp-2", "ghost-song"]
        let loaded = SongSelectionModel()
        loaded.activate()
        loaded.selectAll(chosen)
        loaded.prune(to: Set(library.musicSongs.map(\.id)))
        XCTAssertTrue(loaded.selectedIDs.isSuperset(of: ["\(prefix)-blue-1", "\(prefix)-comp-2"]), "music stays")
        XCTAssertTrue(loaded.selectedIDs.isDisjoint(with: ["ghost-song", "\(prefix)-pod-1"]), "gone and disabled are pruned")

        let before = try await releaseForReal(library)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let selection = SongSelectionModel()
        selection.activate()
        selection.selectAll(chosen)
        SongSelectionCatalogPrune.prune(selection, scope: SongListFolderCatalogScope(kinds: [.music], sourceID: nil).songScope,
                                        reader: reader)
        try await waitUntil("the selection is pruned") { selection.selectedIDs.count < chosen.count }
        XCTAssertEqual(selection.selectedIDs, loaded.selectedIDs)
        assertNoLoadAndNoArrayRead(library, since: before, "selection pruning while released")
    }

    /// 目录答不了、模型也装不回来:不播、不弹下载确认、不打开专辑元数据 —— 不把「答不了」当成「文件夹里没有歌」。
    func testFolderActionsThatCannotBeAnsweredDoNothing() async throws {
        let prefix = "u9a-stuck"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let index = LibraryHubPinsReleasedTests.memoryFolderIndex(library)
        let node = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-blue-1"))
        library.catalogHost?.revisions.setReadable(false)
        defer {
            library.catalogHost?.revisions.setReadable(true)
        }
        XCTAssertNil(library.readableCatalogReader)
        let ordered = await HomeFolderSongs.ordered(
            in: node, scope: .descendants, index: index, order: .trackOrder, spokenWordSongIDs: [], library: library, wait: .action
        )
        XCTAssertNil(ordered, "cannot answer: nothing is played")
        let request = await HomeFolderSongs.offlineRequest(
            node: try XCTUnwrap(index.node(withID: node)), index: index, library: library,
            source: MusicSource(id: Self.sourceA, name: "A", type: .webdav), cloudBackedLocalSourceIDs: []
        )
        XCTAssertNil(request, "cannot answer, not \"nothing to download\"")
        let batch = Box<BatchSongSelection?>(nil)
        HomeFolderSongs.selectBatch(in: node, index: index, library: library) { batch.value = $0 }
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(batch.value, "the album metadata sheet is not opened")
    }

    /// 打开文件夹时目录暂时答不了:页面转圈,目录能答了就排出来,不用等下一次目录变化;途中离开(任务取消)不算答过,
    /// 回来重新排,排好的不再转圈。
    func testAnOpenedFolderWaitsForTheCatalogAndReadsAgainAfterLeaving() async throws {
        let prefix = "folder-wait"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let index = LibraryHubPinsReleasedTests.memoryFolderIndex(library)
        let node = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-blue-1"))
        let model = HomeDiscoveryModel()
        model.bindLibrary(library)
        let list = HomeFolderSongList()
        // 索引还没建好:不记成「这个文件夹是空的」。
        await list.refresh(HomeFolderSongList.key(nodeID: node, order: .trackOrder, model: model, library: library),
                           model: model, library: library)
        XCTAssertNil(list.nodeID)
        XCTAssertTrue(list.isPending(node, hasIndex: true), "not an empty folder in the frame the index arrives")
        model.publish(
            index: index, songs: [:], covers: [:],
            request: HomeDiscoveryModel.Request(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: []),
            metadataToken: UUID(), directoryNames: [:], spokenWordSongIDs: library.spokenWordSongIDs
        )
        let key = HomeFolderSongList.key(nodeID: node, order: .trackOrder, model: model, library: library)
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }

        let left = Task { await list.refresh(key, model: model, library: library) }
        try await waitUntil("the folder is loading") { list.isPending(node) }
        left.cancel()
        await left.value
        XCTAssertTrue(list.ids(for: node).isEmpty)
        XCTAssertTrue(list.isPending(node), "leaving is not an answer: not shown as an empty folder")

        let back = Task { await list.refresh(key, model: model, library: library) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(list.isPending(node))
        revisions.setReadable(true)
        await back.value
        XCTAssertFalse(list.isPending(node), "the spinner ends")
        XCTAssertFalse(list.ids(for: node).isEmpty)
    }

    /// 扫描期间目录一直在变:正在排的那一次不因此重来(页面的键停住),排完先显示,再按最新的补一次。
    func testAFolderBeingSortedIsNotStartedOverByEveryCatalogChange() async throws {
        let prefix = "folder-scan"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let index = LibraryHubPinsReleasedTests.memoryFolderIndex(library)
        let node = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-blue-1"))
        let model = HomeDiscoveryModel()
        model.bindLibrary(library)
        model.publish(
            index: index, songs: [:], covers: [:],
            request: HomeDiscoveryModel.Request(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: []),
            metadataToken: UUID(), directoryNames: [:], spokenWordSongIDs: library.spokenWordSongIDs
        )
        let list = HomeFolderSongList()
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        let key = list.pageKey(nodeID: node, order: .trackOrder, model: model, library: library)
        XCTAssertEqual(key, HomeFolderSongList.key(nodeID: node, order: .trackOrder, model: model, library: library))
        // 目录这会儿答不了,这一次就停在「正在排」上。
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let sorting = Task { await list.refresh(key, model: model, library: library) }
        try await waitUntil("the folder is being sorted") { list.isPending(node) }

        revisions.apply(.everything(revision: revisions.catalogRevision))
        XCTAssertNotEqual(HomeFolderSongList.key(nodeID: node, order: .trackOrder, model: model, library: library), key)
        XCTAssertEqual(list.pageKey(nodeID: node, order: .trackOrder, model: model, library: library), key,
                       "a scan does not cancel the sort the page is waiting for")
        XCTAssertNotEqual(list.pageKey(nodeID: node, order: .sorted(.title), model: model, library: library), key,
                          "another order starts at once")

        revisions.setReadable(true)
        await sorting.value
        XCTAssertFalse(list.isPending(node, hasIndex: true))
        XCTAssertFalse(list.ids(for: node).isEmpty)
        XCTAssertNotEqual(list.pageKey(nodeID: node, order: .trackOrder, model: model, library: library), key,
                          "then the page asks for the newest content")
    }

    /// 超过 300 首的目录在同一份 `HomeFolderSongList` 内完整列出并按页物化,滚动或定位到 300 首之后预取目标页即可就地显示。
    func testLargeFolderPagesAllSongsInPlaceAndPrefetchesBeyondThreeHundredWhileReleased() async throws {
        let prefix = "u9a-seamless"
        let largeFolderSongs: [Song] = (1...800).map { number in
            Song(
                id: "\(prefix)-large-\(number)",
                title: String(format: "Track %03d", number),
                albumTitle: "Large WebDAV Folder",
                artistName: "Ada",
                trackNumber: number,
                discNumber: 1,
                duration: 180,
                fileFormat: .flac,
                filePath: String(format: "/Music/WebDAVLarge/%03d.flac", number),
                sourceID: Self.sourceA
            )
        }
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: largeFolderSongs)
        await assertShadowMatches(library, "large folder fixture")

        let before = try await releaseForReal(library)
        let catalogIndex = try await LibraryHubPinsReleasedTests.catalogFolderIndex(library)
        let node = try XCTUnwrap(catalogIndex.nodeID(containingSongID: "\(prefix)-large-1"))

        let model = HomeDiscoveryModel()
        model.bindLibrary(library)
        model.publish(
            index: catalogIndex, songs: [:], covers: [:],
            request: HomeDiscoveryModel.Request(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: []),
            metadataToken: UUID(), directoryNames: [:], spokenWordSongIDs: library.spokenWordSongIDs
        )

        let list = HomeFolderSongList()
        let key = HomeFolderSongList.key(nodeID: node, order: .trackOrder, model: model, library: library)
        await list.refresh(key, model: model, library: library)

        let ids = list.ids(for: node)
        XCTAssertEqual(ids.count, 800, "all songs in the folder stay on the single folder page without 300-row truncation")
        XCTAssertEqual(ids.first, "\(prefix)-large-1")
        XCTAssertEqual(ids.last, "\(prefix)-large-800")

        let rows = try XCTUnwrap(list.rows)
        let firstSong = await rows.waitForItem(at: 0)
        XCTAssertEqual(firstSong?.id, "\(prefix)-large-1")
        XCTAssertNotNil(rows.cachedItem(at: 0))
        XCTAssertNil(rows.cachedItem(at: 350), "pages past 300 stay unmaterialized until scrolled or located")
        XCTAssertNil(rows.cachedItem(at: 780))

        for target in [350, 550, 780] {
            list.prefetch(at: target)
            try await waitUntil("page around row \(target) materializes") {
                rows.cachedItem(at: target) != nil
            }
        }
        XCTAssertEqual(list.song(at: 780, id: ids[780], library: library)?.id, "\(prefix)-large-781")
        list.prefetch(at: 795)
        XCTAssertNil(rows.cachedItem(at: 0), "sliding window trims distant early pages once budget is exceeded")
        assertNoLoadAndNoArrayRead(library, since: before, "seamless large folder paging while released")
    }

    func testEmptyLoadingFolderDetailExpandsToFullWidthAndCachesIndexWithCloudDirectoryNames() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "cloud-115", displayName: "115", scanRoots: [], pathSemantics: .opaque
        )
        let index = LibraryFolderIndexBuilder.build(
            sources: [source],
            songs: [Song(id: "s1", title: "Track", fileFormat: .flac, filePath: "pick://1", sourceID: "cloud-115")]
        )
        let root = try XCTUnwrap(index.sourceNode(for: "cloud-115"))
        let reuseKey = LibraryFolderIndexReuseKey(
            songsRevision: 1, collectionRevision: 1, replacementToken: UUID(),
            virtualCollectionRevision: 0, hierarchyRevision: 0, sources: [source], catalogRevision: 1
        )
        let names = ["cloud-115": ["dir-1": "我的音乐"]]
        HomeDiscoveryFolderIndexCache.shared.releaseAll()
        HomeDiscoveryFolderIndexCache.shared.store(
            index, for: reuseKey, spokenWordSongIDs: [], directoryNames: names, sharesLibraryIndex: false
        )
        XCTAssertTrue(
            HomeDiscoveryFolderIndexCache.shared.index(
                for: reuseKey, spokenWordSongIDs: [], directoryNames: names, sharesLibraryIndex: false
            ) === index
        )
        XCTAssertNil(
            HomeDiscoveryFolderIndexCache.shared.index(
                for: reuseKey, spokenWordSongIDs: [], directoryNames: ["cloud-115": ["dir-1": "改名"]], sharesLibraryIndex: false
            )
        )

        let model = HomeDiscoveryModel()
        let services = AppServices.shared
        let window = try host(
            NavigationStack {
                HomeFolderDetailScrollView(
                    nodeID: root.id, order: .trackOrder, songList: HomeFolderSongList(),
                    songLocation: SongListLocation(), childContextMenu: { _ in EmptyView() },
                    pinButton: { _ in EmptyView() }
                )
            }
            .environment(model).environment(services.musicLibrary).environment(services.playerService)
        )
        defer { unhost(window) }
        window.layoutIfNeeded()
        func findScrollView(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            for subview in view.subviews {
                if let found = findScrollView(subview) { return found }
            }
            return nil
        }
        let scroll = try XCTUnwrap(findScrollView(window))
        XCTAssertGreaterThan(scroll.bounds.width, window.bounds.width * 0.8)
    }
}
