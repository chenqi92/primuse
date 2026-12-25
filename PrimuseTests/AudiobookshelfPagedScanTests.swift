import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// Audiobookshelf 走可续扫的分页暂存目录:用真的 `AudiobookshelfSource` 对一个假服务端(书库 + 播客库)扫描。
/// 页宽与精简清单块调得很小,一轮走查就有好几页;按条目分页,被打断后从停下的那一页接着走,有条目没读到或库在
/// 走查途中变了的那一轮只增改不删,播客新下载的单集不妨碍删除。
@MainActor
final class AudiobookshelfPagedScanTests: IncomingRowsTwinTestCase {
    private var server: FakeAudiobookshelfServer!

    override func setUp() async throws {
        try await super.setUp()
        server = FakeAudiobookshelfServer()
    }

    override func tearDown() async throws {
        // 上层会删除临时库目录，先等已提交分页的后台回收完成。
        await withCheckedContinuation { finished in
            SourceCacheReclamationQueue.enqueue { finished.resume() }
        }
        server = nil
        try await super.tearDown()
    }

    private struct Rig {
        let source: MusicSource
        let connector: AudiobookshelfSource
        let scan: ScanService
        let store: SourcesStore
        let manager: SourceManager
        let library: MusicLibrary
    }

    private func makeRig(_ name: String, routed: Bool = false) throws -> Rig {
        let source = MusicSource(id: "\(name)-abs", name: "Audiobookshelf", type: .audiobookshelf, host: "abs.example.com")
        AudiobookshelfUnreadBooks(sourceID: source.id).replace(with: [])
        let (library, _) = try makeLaunchedTwin(name, songs: Self.fixture(prefix: name))
        let root = directory.appendingPathComponent("\(name)-abs-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        let fake = server!
        let connector = AudiobookshelfSource(
            sourceID: source.id, host: "abs.example.com", port: nil, useSSL: true, basePath: nil,
            username: "", secret: "fixture", authType: .apiKey,
            transport: AudiobookshelfRequestTransport(
                data: { try await fake.respond(to: $0) },
                download: { _ in throw URLError(.unsupportedURL) },
                restartPatience: Array(repeating: .milliseconds(5), count: 6)
            ),
            catalogPaging: .init(pageSongTarget: 4, listBlockSize: 2)
        )
        let provider: any MusicSourceConnector
        if routed {
            let router = SourceConnectionRouter(sourceID: source.id, candidates: [
                .init(kind: .localAddress, endpoint: nil, connector: connector),
                .init(kind: .publicAddress, endpoint: nil, connector: connector)
            ], runtime: SourceConnectionRuntime(), endpointProbe: { _ in }) { _ in }
            provider = RoutedAudiobookshelfConnector(
                sourceID: source.id, routing: router, routedSupportsSidecarWriting: false, routedPreferredDeleteBatchSize: 1
            )
        } else {
            provider = connector
        }
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root),
            connectorProvider: { _ in provider },
            diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) }
        )
        scan.serverCatalogRemovalModeHandler = { _ in .confirmFirst }
        // 断网的用例由用例自己决定什么时候接着扫;一页没成也不必真的等上几秒。
        scan.sceneHistory.continuation = ScanContinuationPolicy(pauses: [600], restartPauses: [600], requestPauses: [0.01])
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in provider })
        return Rig(source: source, connector: connector, scan: scan, store: store, manager: manager, library: library)
    }

    private func runScan(_ rig: Rig, mode: SourceSyncMode = .automatic) async throws {
        XCTAssertTrue(rig.scan.scanSource(
            rig.source, mode: mode, sourceManager: rig.manager, library: rig.library, sourceStore: rig.store,
            requestsContinuedProcessing: false
        ))
        await rig.scan.waitForActiveScansToComplete()
        let deadline = ContinuousClock.now + .seconds(30)
        while rig.scan.postScanMaintenance.pendingSourceIDs.contains(rig.source.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await rig.library.waitForPendingIndex()
        _ = await rig.library.persistIncrementalWithoutWaitingForTheModel()
    }

    private func songCount(_ rig: Rig) -> Int {
        rig.library.songCountsBySourceID()[rig.source.id] ?? 0
    }

    /// 书库 B1…B4(2、3、1、1 个文件),播客库 P1…P3(5、1、7 集),一共 20 首。库按 id 排:书库在前。
    private func seedServer() async {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "B1", tracks: 2), .init(id: "B2", tracks: 3), .init(id: "B3", tracks: 1), .init(id: "B4", tracks: 1),
        ])
        await server.addLibrary(id: "lib-pods", name: "Podcasts", mediaType: "podcast", items: [
            .init(id: "P1", tracks: 5), .init(id: "P2", tracks: 1), .init(id: "P3", tracks: 7),
        ])
    }

    func testTheWalkPagesByItemsAndEpisodeCountsAndLandsEverySong() async throws {
        await seedServer()
        let rig = try makeRig("abs-pages")
        try await runScan(rig)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 20)
        // 首页一条(B1);B2+B3 凑到 4 首;B4;P1 单独就超过;P2(下一条 P3 会超过);P3;收尾只核对精简清单。
        let pages = await server.expandedBatches
        XCTAssertEqual(pages, [["B1"], ["B2", "B3"], ["B4"], ["P1"], ["P2"], ["P3"]])
        // 文件夹层级随走查提交,回前台不会再触发整源重建。
        XCTAssertFalse(SourceSyncFolderTopologyPolicy.requiresRebuild(
            sourceType: .audiobookshelf, state: rig.scan.syncStates[rig.source.id]
        ))
        let libraries = await rig.connector.takeObservedServerLibraries()
        XCTAssertEqual(Set(libraries?.map(\.id) ?? []), ["lib-books", "lib-pods"])
        let statsRequests = await server.statsRequests
        XCTAssertGreaterThan(statsRequests, 0, "the walk asked for the expected total")
    }

    func testPodcastLibraryDefaultsUpgradeOldTagsAndPreserveExplicitChoices() async throws {
        await seedServer()
        let rig = try makeRig("abs-podcast-defaults")
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("kinds.json"))
        store.updateFolderTagSources([rig.source])
        let id = rig.source.id
        let libraries = try await rig.connector.fetchServerLibraries()
        let page = try await rig.connector.songCatalogPage(from: "/", offset: 4)
        let episode = try XCTUnwrap(page.songs.first?.song)
        XCTAssertEqual(episode.serverLibraryID, "lib-pods")
        store.setLibraryKind(.spokenWord, sourceID: id, libraryID: "lib-pods")
        XCTAssertTrue(store.isPodcast(episode))
        store.registerDefaultSpokenWordLibraries(sourceID: id, libraries: libraries)
        XCTAssertEqual(store.libraryKind(sourceID: id, libraryID: "lib-pods"), .podcast)
        XCTAssertEqual(store.libraryKind(sourceID: id, libraryID: "lib-books"), .spokenWord)
        store.setLibraryKind(.spokenWord, sourceID: id, libraryID: "lib-pods", marksPodcastDecision: true)
        store.registerDefaultSpokenWordLibraries(sourceID: id, libraries: libraries)
        XCTAssertEqual(store.kind(for: episode), .spokenWord)
        store.setKind(.podcast, forSongIDs: [episode.id])
        XCTAssertTrue(store.isPodcast(episode))
        store.setLibraryFollowsSource(sourceID: id, libraryID: "lib-pods")
        store.registerDefaultSpokenWordLibraries(sourceID: id, libraries: libraries)
        XCTAssertNil(store.libraryKind(sourceID: id, libraryID: "lib-pods"))
    }

    func testLegacyWalkWithoutTotalsKeepsReadingAfterAFullPage() async throws {
        await server.omitItemTotals()
        var items = (0..<AudiobookshelfServiceClient.pageSize).map {
            FakeAudiobookshelfServer.Item(id: "empty-\($0)", tracks: 0)
        }
        items.append(.init(id: "last-book", tracks: 1))
        await server.addLibrary(id: "legacy", name: "Books", mediaType: "book", items: items)
        let rig = try makeRig("abs-no-total")
        var paths: [String] = []
        for try await row in try await rig.connector.scanSongs(from: "/") {
            paths.append(row.song.filePath)
        }
        XCTAssertEqual(paths.count, 1)
        XCTAssertTrue(paths.first?.contains("/last-book/") == true)
    }

    func testDuplicateAcrossListBlocksKeepsRawOffsetsAndExpandsEachBookOnce() async throws {
        let items = ["A", "B", "B", "C", "D", "E"].map { FakeAudiobookshelfServer.Item(id: $0, tracks: 1) }
        await server.addLibrary(id: "books", name: "Books", mediaType: "book", items: items)
        let rig = try makeRig("abs-block-overlap")
        let first = try await rig.connector.songCatalogPage(from: "/", offset: 0)
        let middle = try await rig.connector.songCatalogPage(from: "/", offset: XCTUnwrap(first.nextOffset))
        let last = try await rig.connector.songCatalogPage(from: "/", offset: XCTUnwrap(middle.nextOffset))
        XCTAssertEqual(first.itemIDs + middle.itemIDs + last.itemIDs, items.map(\.id))
        XCTAssertEqual(middle.nextOffset, 5)
        XCTAssertTrue(middle.withholdsRemovals)
        XCTAssertNil(last.nextOffset)
        let songs = first.songs + middle.songs + last.songs
        XCTAssertEqual(songs.count, 5)
        XCTAssertEqual(Set(songs.map(\.song.id)).count, 5)
        let batches = await server.expandedBatches
        XCTAssertEqual(batches, [["A"], ["B", "C", "D"], ["E"]])
    }

    func testRepeatedBookAcrossScanPagesDefersRemovalUntilStableWalk() async throws {
        let items = ["A", "B", "C", "D", "E", "F", "G"].map { FakeAudiobookshelfServer.Item(id: $0, tracks: 1) }
        await server.addLibrary(id: "books", name: "Books", mediaType: "book", items: items)
        let rig = try makeRig("abs-page-overlap")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 7)
        // 第二页以 E 结束，第三页又从 E 开始；F 暂时不可见。
        await server.replace("F", with: .init(id: "E", tracks: 1))
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        let previous = AudiobookshelfAPIProtocol.songID(sourceID: rig.source.id, itemID: "F", kind: .file(ino: "F-0"))
        XCTAssertNotNil(rig.library.song(id: previous))
        XCTAssertEqual(songCount(rig), 7)
        await server.replace("E", with: .init(id: "H", tracks: 1))
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertNil(rig.library.song(id: previous))
        XCTAssertEqual(songCount(rig), 7)
    }

    func testAnInterruptedWalkResumesFromTheStagedPage() async throws {
        await seedServer()
        let rig = try makeRig("abs-resume")
        await server.failExpansion(of: "P1")
        try await runScan(rig)
        XCTAssertEqual(rig.scan.scanStates[rig.source.id]?.hasPendingWork, true, "the checkpoint is kept")
        XCTAssertEqual(songCount(rig), 7, "the books staged before the failure are already in the library")

        await server.failExpansion(of: nil)
        await server.resetLog()
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 20)
        // 从失败的那一页接着走,书一本都不再取，收尾也无需展开。
        let resumed = await server.expandedBatches
        XCTAssertEqual(resumed, [["P1"], ["P2"], ["P3"]])
    }

    func testUnchangedCatalogAndSingleBookChangesOnlyFetchAffectedDetails() async throws {
        await seedServer()
        let rig = try makeRig("abs-delta")
        try await runScan(rig)
        let baseline = try await rig.connector.fetchServerCatalogScanStatus(changedSince: nil)
        await server.resetLog()
        try await runScan(rig)
        var batches = await server.expandedBatches
        XCTAssertEqual(batches, [])
        XCTAssertEqual(songCount(rig), 20)

        await server.rename("B3", to: "暮春")
        let edited = try await rig.connector.fetchServerCatalogScanStatus(changedSince: nil)
        XCTAssertNotEqual(edited.contentRevision, baseline.contentRevision)
        try await runScan(rig)
        batches = await server.expandedBatches
        XCTAssertEqual(batches, [["B3"]])
        XCTAssertTrue(rig.scan.syncStates[rig.source.id]?.index.contains { $0.value.displayName == "暮春" } == true)

        await server.resetLog()
        await server.setTracks(of: "P1", to: 7)
        await server.setTracks(of: "B2", to: 2)
        try await runScan(rig)
        batches = await server.expandedBatches
        XCTAssertEqual(batches.flatMap { $0 }.sorted(), ["B2", "P1"])
        XCTAssertEqual(songCount(rig), 21)
        await server.resetLog()
        await server.replace("B4", with: .init(id: "B9", tracks: 1))
        try await runScan(rig)
        batches = await server.expandedBatches
        XCTAssertEqual(batches, [["B9"]])
        XCTAssertEqual(songCount(rig), 21)
        await server.resetLog()
        await server.removeItem("B9")
        try await runScan(rig)
        batches = await server.expandedBatches
        XCTAssertEqual(batches, [])
        XCTAssertEqual(songCount(rig), 20)
    }

    /// 在服务器上改书名、给资料库改名,音频一个没换:下载好的章节不清,保持离线的不重下,书名照样跟上。
    /// 平常的刷新和整库重读各来一遍;最后原地换掉一个文件,只有那一章算新的。
    func testEditingABookOnTheServerKeepsItsDownloadedChapters() async throws {
        await seedServer()
        let rig = try makeRig("abs-edited")
        try await runScan(rig)
        let ids = (0..<3).map {
            AudiobookshelfAPIProtocol.songID(sourceID: rig.source.id, itemID: "B2", kind: .file(ino: "B2-\($0)"))
        }
        let before = ids.compactMap { rig.library.storedSong(id: $0) }
        XCTAssertEqual(before.map(\.albumTitle), ["B2", "B2", "B2"])
        func offlineSignatures(_ songs: [Song]) -> [String] {
            AlwaysDownloadCoordinator.makeDesiredSongs(selectedPlaylists: [("kept", songs)], sources: [rig.source])
                .flatMap { [$0.contentSignature, $0.artifactSignature, $0.artifactPath] }
        }
        XCTAssertEqual(offlineSignatures(before).count, 9)

        let edits: [(mode: SourceSyncMode, title: String)] = [(.automatic, "纸塔"), (.deep, "纸塔 (修订版)")]
        for edit in edits {
            await server.edit("B2", title: edit.title)
            await server.renameLibrary("lib-books", to: edit.title)
            let landing = try await land(rig.library) { try await self.runScan(rig, mode: edit.mode) }
            XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
            XCTAssertEqual(landing.notes.filter { !$0.hasPrefix("pruned") }, [], "\(edit.title): no chapter is a new file")
            let after = ids.compactMap { rig.library.storedSong(id: $0) }
            XCTAssertEqual(after.map(\.albumTitle), [edit.title, edit.title, edit.title])
            XCTAssertEqual(offlineSignatures(after), offlineSignatures(before), "\(edit.title): nothing is downloaded again")
        }

        await server.edit("B2", replacingFile: 1)
        let landing = try await land(rig.library) { try await self.runScan(rig) }
        XCTAssertEqual(landing.notes.filter { !$0.hasPrefix("pruned") }, ["content \(ids[1])@\(before[1].filePath)"])
        XCTAssertEqual(ids.map { rig.library.storedSong(id: $0)?.fileSize }, [1_000, 2_048, 1_000])
    }

    /// 选中几章「补全缺失信息」补上的歌手、流派、年份,服务器那边一直空着:书没再动过,平常的刷新和整库重读都留着。
    /// 补之前书在服务器上改过一次,手机上的行还是最早的版本,从此和服务器的对不上,这不算又改了一次。
    func testWhatTheListenerFilledInSurvivesARefresh() async throws {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "B1", tracks: 2, author: nil, hasCover: true), .init(id: "B2", tracks: 1, author: nil),
        ])
        let rig = try makeRig("abs-filled")
        try await runScan(rig)
        await server.edit("B1", title: "纸塔")
        try await runScan(rig)
        let ids = [("B1", "B1-0"), ("B2", "B2-0")].map {
            AudiobookshelfAPIProtocol.songID(sourceID: rig.source.id, itemID: $0.0, kind: .file(ino: $0.1))
        }
        for id in ids {
            var filled = try XCTUnwrap(rig.library.storedSong(id: id))
            XCTAssertNil(filled.artistName)
            filled.artistName = "夜航"
            filled.albumArtistName = "夜航"
            filled.genre = "悬疑"
            filled.year = 2008
            rig.library.replaceSong(filled)
        }
        await rig.library.waitForPendingIndex()
        await rig.library.waitForCatalogMirror()
        for mode in [SourceSyncMode.automatic, .deep] {
            try await runScan(rig, mode: mode)
            XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
            for id in ids {
                let row = try XCTUnwrap(rig.library.storedSong(id: id))
                XCTAssertEqual([row.artistName, row.albumArtistName, row.genre], ["夜航", "夜航", "悬疑"], "\(mode)")
                XCTAssertEqual(row.year, 2008, "\(mode)")
            }
        }
    }

    /// 在服务器上撤掉封面:行里不再指着它,手机上按歌曲存着的那张也跟着丢掉,不然没有引用时显示的还是它。
    /// 用本机封面的那一章不动。平常的刷新和整库重读落地的路不同,各来一遍。
    func testACoverTakenOffTheServerIsNoLongerShown() async throws {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "B1", tracks: 2), .init(id: "B2", tracks: 1),
        ])
        let rig = try makeRig("abs-cover")
        try await runScan(rig)
        let ids = (0..<2).map {
            AudiobookshelfAPIProtocol.songID(sourceID: rig.source.id, itemID: "B1", kind: .file(ino: "B1-\($0)"))
        }
        let assets = MetadataAssetStore.shared
        addTeardownBlock { for id in ids { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: id) } }
        let theirs = try picture(.red), mine = try picture(.blue)
        let own = assets.expectedCoverFileName(for: ids[1])
        var second = try XCTUnwrap(rig.library.storedSong(id: ids[1]))
        second.coverArtFileName = own
        rig.library.replaceSong(second)
        await rig.library.waitForPendingIndex()
        await rig.library.waitForCatalogMirror()
        let storedOwn = await assets.cacheCover(mine, forSongID: ids[1])
        XCTAssertTrue(storedOwn)

        for mode in [SourceSyncMode.automatic, .deep] {
            await server.edit("B1", hasCover: true)
            try await runScan(rig)
            let reference = try XCTUnwrap(rig.library.storedSong(id: ids[0])?.coverArtFileName)
            let stored = await assets.cacheSourceCover(
                theirs, songID: ids[0], sourceID: rig.source.id, reference: reference, maximumPixels: 1536
            )
            XCTAssertTrue(stored)
            let key = try XCTUnwrap(SourceArtworkPolicy.cacheID(sourceID: rig.source.id, reference: reference, maximumPixels: 1536))
            addTeardownBlock { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: key) }
            XCTAssertEqual(assets.displayCoverData(songID: ids[0], reference: reference), theirs)

            await server.edit("B1", hasCover: false)
            try await runScan(rig, mode: mode)
            XCTAssertNil(rig.library.storedSong(id: ids[0])?.coverArtFileName, "\(mode)")
            XCTAssertNil(assets.displayCoverData(songID: ids[0], reference: nil), "\(mode): the picture goes with it")
            XCTAssertEqual(rig.library.storedSong(id: ids[1])?.coverArtFileName, own, "\(mode)")
            XCTAssertEqual(assets.displayCoverData(songID: ids[1], reference: own), mine, "\(mode): this device's own cover stays")
        }
    }

    private func picture(_ color: UIColor) throws -> Data {
        try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }.pngData())
    }

    func testPodcastWithoutReportedEpisodeCountOnlyExpandsThatShow() async throws {
        await seedServer()
        await server.addLibrary(id: "lib-empty", name: "New", mediaType: "podcast", items: [.init(id: "P0", tracks: 0)])
        let rig = try makeRig("abs-empty")
        try await runScan(rig)
        await server.resetLog()
        try await runScan(rig)
        let batches = await server.expandedBatches
        XCTAssertEqual(batches, [["P0"]])
        XCTAssertEqual(songCount(rig), 20)
        await server.setTracks(of: "P0", to: 1)
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 21)
    }

    func testRefreshAfterInterruptedBookUpdateKeepsUnreadTracksAndRetries() async throws {
        await seedServer()
        let rig = try makeRig("abs-retry")
        try await runScan(rig)
        await server.resetLog()
        await server.setTracks(of: "B3", to: 2)
        await server.removeItem("B4")
        await server.makeUnreadable("B3")
        try await runScan(rig)
        // 完整清单里已经没有 B4,它照常移除;B3 给不出内容,原来那一行留着。
        let priorID = AudiobookshelfAPIProtocol.songID(sourceID: rig.source.id, itemID: "B4", kind: .file(ino: "B4-0"))
        let keptID = AudiobookshelfAPIProtocol.songID(sourceID: rig.source.id, itemID: "B3", kind: .file(ino: "B3-0"))
        XCTAssertEqual(songCount(rig), 19)
        XCTAssertNotNil(rig.library.song(id: keptID))
        let refreshed = await server.expandedBatches
        XCTAssertEqual(refreshed, [["B3"]], "one unreadable book must not send the refresh back to a complete walk")
        XCTAssertEqual(rig.scan.scanStates[rig.source.id]?.reconciliationMessage?.contains("B3"), true)

        await server.makeUnreadable(nil)
        await server.resetLog()
        try await runScan(rig)
        let pages = await server.expandedBatches
        XCTAssertTrue(pages.flatMap { $0 }.contains("B3"))
        XCTAssertEqual(songCount(rig), 20)
        XCTAssertNil(rig.library.song(id: priorID))
        XCTAssertNil(rig.scan.syncStates[rig.source.id]?.index["hierarchy-song:\(priorID)"])
    }

    func testSocketHintRefreshesOneUnchangedBookOnlyOnce() async throws {
        await seedServer()
        let rig = try makeRig("abs-event", routed: true)
        try await runScan(rig)
        await server.resetLog()
        let provider = try XCTUnwrap(rig.manager.connector(for: rig.source) as? any AudiobookshelfCatalogConnector)
        let endpoint = try await provider.connectedAudiobookshelf()
        await endpoint.noteChangedItems(["B2", "B2"])
        try await runScan(rig)
        try await runScan(rig)
        let batches = await server.expandedBatches
        XCTAssertEqual(batches, [["B2"]])
        XCTAssertEqual(songCount(rig), 20)
    }


    func testAPageWithAnUnreadItemRemovesNothingUntilEveryItemIsReadAgain() async throws {
        await seedServer()
        let rig = try makeRig("abs-unread")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 20)

        // B3 与 B2 同一页:B2 读得到、B3 读不到,这一页只增改不删。
        await server.removeItem("P3")
        await server.makeUnreadable("B3")
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 20, "a walk that could not read B3 removes nothing, not even P3")

        await server.makeUnreadable(nil)
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 13, "a walk that read everything removes P3's seven episodes")
    }

    func testEpisodesDownloadedDuringTheWalkDoNotStopRemovals() async throws {
        await seedServer()
        let rig = try makeRig("abs-episodes")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 20)

        await server.removeItem("B4")
        // 走到第二页之后 P1 又下载了两集:条目没变,修订不变。
        await server.afterBatch(2, .setTracks("P1", 7))
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 21, "B4 is removed and the two new episodes are added")
    }

    func testAnItemRemovedDuringTheWalkKeepsEveryRowThisRound() async throws {
        await seedServer()
        let rig = try makeRig("abs-moved")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 20)

        // 读完前两页之后 B1 被删:书库后面的条目前移一位,这一轮按漂移处理。
        await server.afterBatch(2, .removeItem("B1"))
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 20, "nothing is removed by a walk that saw the catalogue move")

        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 18, "the next still walk removes B1's two files")
    }

    /// 大书一页一本。这一本取不回来,原来会让整个库每次都停在同一页(REQ-516)。
    func testOneUnreadableBookNeitherStopsTheWalkNorRepeatsIt() async throws {
        await seedServer()
        await server.rename("P1", to: "长夜书")
        await server.makeUnreadable("P1")
        let rig = try makeRig("abs-one-bad")
        try await runScan(rig)
        let state = rig.scan.scanStates[rig.source.id]
        XCTAssertNil(state?.failureMessage)
        XCTAssertNotEqual(state?.hasPendingWork, true)
        XCTAssertEqual(state?.reconciliationMessage?.contains("长夜书"), true, "the card names the skipped item")
        XCTAssertEqual(songCount(rig), 15, "everything but P1's five episodes")
        XCTAssertEqual(AudiobookshelfUnreadBooks(sourceID: rig.source.id).books.map(\.id), ["P1"])

        // 之后每次刷新只再问这一条,不会退回整库走查。
        await server.resetLog()
        try await runScan(rig)
        try await runScan(rig)
        var batches = await server.expandedBatches
        XCTAssertEqual(batches, [["P1"], ["P1"]])
        XCTAssertEqual(songCount(rig), 15)

        await server.makeUnreadable(nil)
        await server.resetLog()
        try await runScan(rig)
        batches = await server.expandedBatches
        XCTAssertEqual(batches, [["P1"]])
        XCTAssertEqual(songCount(rig), 20)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.reconciliationMessage)
        XCTAssertTrue(AudiobookshelfUnreadBooks(sourceID: rig.source.id).books.isEmpty)
    }

    func testABookThatNeverAnswersIsSkippedWhileTheServerIsStillThere() async throws {
        await seedServer()
        await server.stallExpansion(of: "P1")
        let rig = try makeRig("abs-stalled")
        try await runScan(rig)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 15)
        XCTAssertEqual(AudiobookshelfUnreadBooks(sourceID: rig.source.id).books.map(\.id), ["P1"])
    }

    /// Audiobookshelf 碰到坏数据时进程整个退出,由 Docker 拉起来。原来每次续扫都再问同一本,服务端就再退出一次。
    func testABookThatStopsTheServerIsSkippedAndNotAskedForAgainUntilItChanges() async throws {
        await seedServer()
        await server.stopServer(whenAskedFor: "P1")
        let rig = try makeRig("abs-stops")
        try await runScan(rig)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertNotEqual(rig.scan.scanStates[rig.source.id]?.hasPendingWork, true)
        XCTAssertEqual(songCount(rig), 15)
        let unread = AudiobookshelfUnreadBooks(sourceID: rig.source.id)
        XCTAssertEqual(unread.books.map(\.id), ["P1"])
        XCTAssertNotNil(unread.books.first?.avoidedSignature)

        let stopsSoFar = await server.stops
        try await runScan(rig)
        try await runScan(rig)
        var stops = await server.stops
        XCTAssertEqual(stops, stopsSoFar, "later refreshes leave the server alone")
        XCTAssertEqual(unread.books.map(\.id), ["P1"])

        await server.stopServer(whenAskedFor: nil)
        await server.rename("P1", to: "修好了")
        try await runScan(rig)
        stops = await server.stops
        XCTAssertEqual(stops, stopsSoFar)
        XCTAssertEqual(songCount(rig), 20, "it changed on the server, so it is asked for again")
        XCTAssertTrue(unread.books.isEmpty)
    }

    func testAServerThatCannotDeliverAnyBookIsReportedInsteadOfWalkedThrough() async throws {
        let count = AudiobookshelfUnreadRun.limit + 5
        await server.addLibrary(id: "books", name: "Books", mediaType: "book",
                                items: (0..<count).map { .init(id: String(format: "B%03d", $0), tracks: 4) })
        let rig = try makeRig("abs-all-bad")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), count * 4)

        await server.makeEverythingUnreadable()
        await server.resetLog()
        try await runScan(rig, mode: .deep)
        XCTAssertNotNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        let batches = await server.expandedBatches
        XCTAssertLessThanOrEqual(batches.count, AudiobookshelfUnreadRun.limit)
        XCTAssertEqual(songCount(rig), count * 4, "nothing is removed")
    }

    /// 每一本都一直等不到:到了限数一样停下来写明白,不因为「超时隔一会儿再要就好」把数清零、一页页等到底。
    func testAServerWhereEveryBookTimesOutIsReportedInsteadOfWalkedThrough() async throws {
        let count = AudiobookshelfUnreadRun.limit + 5
        await server.addLibrary(id: "books", name: "Books", mediaType: "book",
                                items: (0..<count).map { .init(id: String(format: "B%03d", $0), tracks: 4) })
        let rig = try makeRig("abs-all-slow")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), count * 4)

        await server.stallEverything()
        await server.resetLog()
        try await runScan(rig, mode: .deep)
        let state = try XCTUnwrap(rig.scan.scanStates[rig.source.id])
        XCTAssertEqual(state.failureMessage?.contains(PMString("error.audiobookshelf.noBookReadable")), true, state.failureMessage ?? "")
        XCTAssertNil(state.pauseMessage, "it does not go on by itself")
        let books = await Set(server.expandedBatches.joined())
        XCTAssertEqual(books.count, AudiobookshelfUnreadRun.limit, "one book a page; the rest of the library is not asked for")
        XCTAssertEqual(songCount(rig), count * 4, "nothing is removed")
    }

    func testAnUnreadBookIsAskedForAgainADayLaterEvenIfTheListingStandsStill() async throws {
        await seedServer()
        await server.makeUnreadable("P1")
        let rig = try makeRig("abs-ask-again")
        try await runScan(rig)
        var status = try await rig.connector.fetchServerCatalogScanStatus(changedSince: nil)
        XCTAssertNil(status.changedItemCount, "not before a day has passed")

        let unread = AudiobookshelfUnreadBooks(sourceID: rig.source.id)
        let yesterday = Date(timeIntervalSinceNow: -AudiobookshelfUnreadBooks.retryInterval - 60)
        unread.noteRetry(at: yesterday)
        status = try await rig.connector.fetchServerCatalogScanStatus(changedSince: nil)
        XCTAssertNil(status.changedItemCount, "still unreadable")
        XCTAssertTrue(unread.dueForRetry().isEmpty, "asked once, the next time is a day away")

        await server.makeUnreadable(nil)
        unread.noteRetry(at: yesterday)
        status = try await rig.connector.fetchServerCatalogScanStatus(changedSince: nil)
        XCTAssertEqual(status.changedItemCount, 1)
    }
}

/// 假的 Audiobookshelf 服务端:库、条目(每条几个文件或几集),按入库顺序分页;可以让某一条取不回来、
/// 在第几次批量展开之后改目录。
actor FakeAudiobookshelfServer {
    struct Item: Sendable {
        var id: String
        var tracks: Int
        var title: String?
        /// 入库先后(毫秒偏移),加库时按顺序给,删掉别的条目也不变。
        var added = 0
        /// 在服务器上改过几次:每改一次,修改时间往后走一天。
        var edits = 0
        /// 原地换过内容的那个文件(第几个)。
        var replacedFile: Int?
        /// 服务器上登记的作者,nil 是没填。
        var author: String? = "Author"
        var hasCover = false
    }

    enum Change: Sendable {
        case setTracks(String, Int)
        case removeItem(String)
    }

    private struct Library {
        var id: String
        var name: String
        var mediaType: String
        var items: [Item]
    }

    private var libraries: [Library] = []
    private var sendsTotals = true
    func omitItemTotals() { sendsTotals = false }
    private var failing: String?
    /// 取到 `failing` 那一刻网络断开,之后什么请求都不通,直到用例恢复它。
    private var isDown = false
    private var unreadable: Set<String> = []
    /// 服务端还在,只有要到这几条时一直等不到答复。
    private var stalling: Set<String> = []
    /// 一问到就让服务端整个退出的条目;退出后先拒绝几个请求,再回来。
    private var stopper: String?
    private var refusals = 0
    private(set) var stops = 0
    private var batchCount = 0
    private var pendingChange: (after: Int, change: Change)?
    private(set) var expandedBatches: [[String]] = []
    private(set) var statsRequests = 0

    func addLibrary(id: String, name: String, mediaType: String, items: [Item]) {
        let base = libraries.reduce(0) { $0 + $1.items.count }
        let stamped = items.enumerated().map { index, item -> Item in
            var stamped = item
            stamped.added = (base + index) * 1_000
            return stamped
        }
        libraries.append(Library(id: id, name: name, mediaType: mediaType, items: stamped))
    }

    func failExpansion(of itemID: String?) { failing = itemID; isDown = false }
    func makeUnreadable(_ itemID: String?) { unreadable = itemID.map { [$0] } ?? [] }
    func makeEverythingUnreadable() { unreadable = Set(libraries.flatMap { $0.items.map(\.id) }) }
    func stopServer(whenAskedFor itemID: String?) { stopper = itemID }
    func stallExpansion(of itemID: String?) { stalling = itemID.map { [$0] } ?? [] }
    func stallEverything() { stalling = Set(libraries.flatMap { $0.items.map(\.id) }) }
    func resetLog() { expandedBatches = [] }
    func rename(_ id: String, to title: String) {
        for i in libraries.indices {
            if let j = libraries[i].items.firstIndex(where: { $0.id == id }) { libraries[i].items[j].title = title }
        }
    }
    func edit(_ id: String, title: String? = nil, replacingFile file: Int? = nil, hasCover: Bool? = nil) {
        for i in libraries.indices {
            guard let j = libraries[i].items.firstIndex(where: { $0.id == id }) else { continue }
            libraries[i].items[j].edits += 1
            if let title { libraries[i].items[j].title = title }
            if let file { libraries[i].items[j].replacedFile = file }
            if let hasCover { libraries[i].items[j].hasCover = hasCover }
        }
    }
    func renameLibrary(_ id: String, to name: String) {
        for i in libraries.indices where libraries[i].id == id { libraries[i].name = name }
    }
    func replace(_ id: String, with replacement: Item) {
        for i in libraries.indices {
            if let j = libraries[i].items.firstIndex(where: { $0.id == id }) { libraries[i].items[j] = replacement }
        }
    }
    func removeItem(_ itemID: String) { removeItemNow(itemID) }

    func removeItemNow(_ itemID: String) {
        for index in libraries.indices { libraries[index].items.removeAll { $0.id == itemID } }
    }

    func setTracks(of itemID: String, to count: Int) {
        for index in libraries.indices {
            for item in libraries[index].items.indices where libraries[index].items[item].id == itemID {
                libraries[index].items[item].tracks = count
            }
        }
    }

    func afterBatch(_ count: Int, _ change: Change) {
        batchCount = 0
        pendingChange = (count, change)
    }

    func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        if isDown { throw URLError(.networkConnectionLost) }
        if refusals > 0 { refusals -= 1; throw URLError(.cannotConnectToHost) }
        let parts = url.path.split(separator: "/").map(String.init)
        let query = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, last in last }
        )
        switch parts {
        case ["api", "libraries"]:
            let listed = libraries.enumerated().map { index, library -> [String: Any] in
                ["id": library.id, "name": library.name, "mediaType": library.mediaType, "displayOrder": index]
            }
            return try Self.json(url, ["libraries": listed] as [String: Any])
        case let path where path.count == 4 && path[1] == "libraries" && path[3] == "items":
            guard let library = libraries.first(where: { $0.id == path[2] }) else { return try Self.json(url, [String: Any](), status: 404) }
            let limit = Int(query["limit"] ?? "") ?? 0
            let page = Int(query["page"] ?? "") ?? 0
            let ordered = query["desc"] == "1" ? Array(library.items.reversed()) : library.items
            let start = min(page * limit, ordered.count)
            let slice = ordered[start..<min(start + limit, ordered.count)]
            var body: [String: Any] = ["page": page, "results": slice.map { Self.minified($0, library: library) }]
            if sendsTotals { body["total"] = library.items.count }
            return try Self.json(url, body)
        case let path where path.count == 4 && path[1] == "libraries" && path[3] == "stats":
            statsRequests += 1
            guard let library = libraries.first(where: { $0.id == path[2] }) else { return try Self.json(url, [String: Any](), status: 404) }
            let stats: [String: Any] = ["totalItems": library.items.count,
                                        "numAudioTracks": library.items.reduce(0) { $0 + $1.tracks }]
            return try Self.json(url, stats)
        case ["api", "items", "batch", "get"]:
            let body = try XCTUnwrap(request.httpBody)
            let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            let ids = try XCTUnwrap(payload["libraryItemIds"] as? [String])
            if let failing, ids.contains(failing) { isDown = true; throw URLError(.networkConnectionLost) }
            expandedBatches.append(ids)
            if let stopper, ids.contains(stopper) { stops += 1; refusals = 3; throw URLError(.networkConnectionLost) }
            if !stalling.isDisjoint(with: ids) { throw URLError(.timedOut) }
            let found = ids.filter { !unreadable.contains($0) }.compactMap { expanded($0) }
            defer { applyPendingChange() }
            return try Self.json(url, ["libraryItems": found] as [String: Any])
        case let path where path.count == 3 && path[1] == "items":
            if path[2] == failing { isDown = true; throw URLError(.networkConnectionLost) }
            if path[2] == stopper { stops += 1; refusals = 3; throw URLError(.networkConnectionLost) }
            if stalling.contains(path[2]) { throw URLError(.timedOut) }
            guard !unreadable.contains(path[2]), let item = expanded(path[2]) else { return try Self.json(url, [String: Any](), status: 500) }
            return try Self.json(url, item)
        case ["api", "me"]:
            return try Self.json(url, ["mediaProgress": [Any]()] as [String: Any])
        default:
            return try Self.json(url, [String: Any](), status: 404)
        }
    }

    private func applyPendingChange() {
        batchCount += 1
        guard let pending = pendingChange, batchCount == pending.after else { return }
        pendingChange = nil
        switch pending.change {
        case .setTracks(let id, let count): setTracks(of: id, to: count)
        case .removeItem(let id): removeItemNow(id)
        }
    }

    private func expanded(_ id: String) -> [String: Any]? {
        for library in libraries {
            guard let item = library.items.first(where: { $0.id == id }) else { continue }
            var row = Self.minified(item, library: library)
            var media = row["media"] as? [String: Any] ?? [:]
            let files = (0..<item.tracks).map { index -> [String: Any] in
                let size = index == item.replacedFile ? 2_048 : 1_000
                return ["ino": "\(id)-\(index)", "index": index + 1, "duration": 60.0,
                        "metadata": ["filename": "\(index + 1).mp3", "ext": ".mp3", "size": size]]
            }
            if library.mediaType == "podcast" {
                media["episodes"] = files.enumerated().map { index, file -> [String: Any] in
                    ["id": "\(id)-ep\(index)", "index": index + 1, "title": "\(id) episode \(index + 1)",
                     "publishedAt": 1_700_000_000_000 + index * 1_000, "audioFile": file]
                }
            } else {
                media["audioFiles"] = files
            }
            row["media"] = media
            return row
        }
        return nil
    }

    private static func minified(_ item: Item, library: Library) -> [String: Any] {
        var metadata: [String: Any] = ["title": item.title ?? item.id]
        if let author = item.author { metadata["authors"] = [["id": "au-1", "name": author]] }
        var media: [String: Any] = ["metadata": metadata]
        if item.hasCover { media["coverPath"] = "/metadata/items/\(item.id)/cover.jpg" }
        if library.mediaType == "podcast" {
            if item.tracks > 0 { media["numEpisodes"] = item.tracks }
        } else {
            media["numTracks"] = item.tracks
            media["numAudioFiles"] = item.tracks
        }
        let updatedAt = 1_690_000_000_000 + item.edits * 86_400_000
        return ["id": item.id, "libraryId": library.id, "mediaType": library.mediaType,
                "addedAt": 1_690_000_000_000 + item.added, "updatedAt": updatedAt, "media": media]
    }

    private static func json(_ url: URL, _ object: Any, status: Int = 200) throws -> (Data, URLResponse) {
        (try JSONSerialization.data(withJSONObject: object),
         HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
