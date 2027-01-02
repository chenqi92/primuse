import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// Audiobookshelf 扫描与增量同步只入库「书 / 播客节目」代表行（不展开全书单集），章节与单集在打开详情页或播放时按需分页查询。
@MainActor
final class AudiobookshelfPagedScanTests: IncomingRowsTwinTestCase {
    private var server: FakeAudiobookshelfServer!

    override func setUp() async throws {
        try await super.setUp()
        server = FakeAudiobookshelfServer()
    }

    override func tearDown() async throws {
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

    /// 书库 B1…B4(2、3、1、1 个文件),播客库 P1…P3(5、1、7 集):扫描只落 7 条书籍/节目代表行，不拉单集详情。
    private func seedServer() async {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "B1", tracks: 2), .init(id: "B2", tracks: 3), .init(id: "B3", tracks: 1), .init(id: "B4", tracks: 1),
        ])
        await server.addLibrary(id: "lib-pods", name: "Podcasts", mediaType: "podcast", items: [
            .init(id: "P1", tracks: 5), .init(id: "P2", tracks: 1), .init(id: "P3", tracks: 7),
        ])
    }

    #if DEBUG
    func testFrozenCatalogFinishesTheSameManualWalkWithoutContactingTheServerAgain() async throws {
        try await checkFrozenFinalCommit(cancel: false)
    }

    func testCancellingWhileFrozenDoesNotPublishTheOldWalkAfterThaw() async throws {
        try await checkFrozenFinalCommit(cancel: true)
    }

    private func checkFrozenFinalCommit(cancel: Bool) async throws {
        await seedServer()
        let rig = try makeRig(cancel ? "abs-cancel-grouping" : "abs-wait-grouping")
        let mirror = try XCTUnwrap(rig.library.catalogHost?.mirror)
        let sourceID = rig.source.id
        var finalAttempts = 0
        ScanService.pagedCommitEventsForTesting = { event in
            guard event == "final" else { return }
            finalAttempts += 1
            ScanService.pagedCommitAcknowledgementPatienceForTesting = .milliseconds(400)
            do {
                try mirror.freezeReadsOrMakeUnreadable(XCTUnwrap(mirror.caughtUpCatalog))
            } catch {
                XCTFail("Could not freeze catalog: \(error)")
            }
        }
        defer {
            ScanService.pagedCommitEventsForTesting = nil
            ScanService.pagedCommitAcknowledgementPatienceForTesting = nil
            mirror.releaseFrozenView(reason: "test cleanup")
        }
        XCTAssertTrue(rig.scan.scanSource(
            rig.source, mode: .deep, sourceManager: rig.manager, library: rig.library, sourceStore: rig.store,
            requestsContinuedProcessing: false
        ))
        let deadline = ContinuousClock.now + .seconds(10)
        while finalAttempts == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(mirror.readsAreFrozen)
        let listRequests = await server.listRequests
        XCTAssertGreaterThan(listRequests, 0)
        // 冻结时间超过一次无进展超时，期间重建仍在分批推进。
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(130))
            mirror.lock.withLock { mirror.state.statistics.groupingBatchProgress += 1 }
        }
        XCTAssertEqual(rig.scan.scanStates[sourceID]?.isScanning, true)
        XCTAssertNil(rig.scan.syncStates[sourceID]?.lastSuccessfulSyncAt)
        XCTAssertNotNil(rig.scan.checkpoints[sourceID]?.subsonicCatalogState)
        if cancel { rig.scan.cancelScan(for: sourceID, automaticallyResumes: false) }
        mirror.releaseFrozenView(reason: "test")
        await rig.scan.waitForActiveScansToComplete()
        let after = await server.listRequests
        XCTAssertEqual(after, listRequests)
        XCTAssertEqual(finalAttempts, 1)
        if cancel {
            XCTAssertNil(rig.scan.syncStates[sourceID]?.lastSuccessfulSyncAt)
        } else {
            XCTAssertEqual(rig.scan.syncStates[sourceID]?.scanEpoch, 1)
            XCTAssertNil(rig.scan.checkpoints[sourceID])
            XCTAssertNil(rig.scan.scanStates[sourceID]?.failureMessage)
            XCTAssertEqual(songCount(rig), 7)
        }
    }
    #endif

    func testWalkScansOnlyBookAndShowEntriesWithoutExpandingTracks() async throws {
        await seedServer()
        let rig = try makeRig("abs-book-entries")
        try await runScan(rig)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 7, "4 books + 3 podcast shows, one catalog entry per book/show")
        let expandedBatches = await server.expandedBatches
        XCTAssertEqual(expandedBatches, [], "scanning must not fetch expanded audioFile/episode lists")
        let statsRequests = await server.statsRequests
        XCTAssertEqual(statsRequests, 0, "expected scan count uses library item totals rather than audio track stats")
        XCTAssertFalse(SourceSyncFolderTopologyPolicy.requiresRebuild(
            sourceType: .audiobookshelf, state: rig.scan.syncStates[rig.source.id]
        ))
        let b2ID = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "B2", kind: .book)
        let b2Song = try XCTUnwrap(rig.library.storedSong(id: b2ID))
        XCTAssertEqual(b2Song.contentMetadata?.embeddedChapterCount, 3)
    }

    func testBookChaptersAreFetchedOnDemandByPageWithoutEnteringLibraryCatalog() async throws {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "MEGA", tracks: 250, title: "二百五十集长书"),
        ])
        let rig = try makeRig("abs-on-demand-page", routed: true)
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 1)
        let expandedDuringScan = await server.expandedBatches
        XCTAssertEqual(expandedDuringScan, [])

        let reference = ServerPagedBookReference(
            provider: .audiobookshelf,
            sourceID: rig.source.id,
            itemID: "MEGA",
            isPodcast: false
        )
        let page1 = try await rig.manager.fetchBookChapterPage(reference: reference, offset: 0, limit: 100)
        XCTAssertEqual(page1.totalCount, 250)
        XCTAssertEqual(page1.songs.count, 100)
        XCTAssertEqual(page1.nextOffset, 100)
        XCTAssertEqual(page1.songs.first?.trackNumber, 1)
        XCTAssertEqual(page1.songs.last?.trackNumber, 100)

        let page3 = try await rig.manager.fetchBookChapterPage(reference: reference, offset: 200, limit: 100)
        XCTAssertEqual(page3.songs.count, 50)
        XCTAssertNil(page3.nextOffset)
        XCTAssertEqual(page3.songs.first?.trackNumber, 201)
        XCTAssertEqual(page3.songs.last?.trackNumber, 250)
        XCTAssertEqual(songCount(rig), 1, "on-demand paged chapters stay out of the persistent library catalog")
    }

    func testNewWalkRefreshesBothCachedListingAndPreviouslyOpenedBook() async throws {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "SERIAL", tracks: 50, title: "星塔")
        ])
        let rig = try makeRig("abs-append")
        let reference = ServerPagedBookReference(provider: .audiobookshelf, sourceID: rig.source.id, itemID: "SERIAL")
        let suite = "abs-shelf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ServerPagedBookResumeStore.record(bookKey: reference.serverBookKey, chapterSongID: "playing",
                                          chapterIndex: 37, defaults: defaults)
        for count in [50, 338] {
            if count != 50 { await server.setTracks(of: "SERIAL", to: count) }
            let listing = try await rig.connector.songCatalogPage(from: "/", offset: 0)
            XCTAssertEqual(listing.songs.count, 1)
            let song = try XCTUnwrap(listing.songs.first?.song)
            let book = try XCTUnwrap(SpokenWordBookGrouping.books(from: [.init(song: song)]).first)
            XCTAssertEqual(book.catalogChapterCount, count)
            XCTAssertTrue(SpokenWordBookSupport.summary(book).contains(String(count)))
            XCTAssertEqual(
                SpokenWordBookSupport.chapterPosition(book, playingItemID: "playing", defaults: defaults),
                String(format: String(localized: "spoken_word_chapter_position_format"), 38, count)
            )
            let page = try await rig.connector.fetchBookChapterPage(reference: reference, offset: 0, limit: 50)
            XCTAssertEqual(page.totalCount, count)
            XCTAssertEqual(page.songs.count, 50)
        }
        let last = try await rig.connector.fetchBookChapterPage(reference: reference, offset: 300, limit: 50)
        XCTAssertEqual(last.songs.last?.trackNumber, 338)
    }

    func testLegacyExpandedChaptersFoldIntoBookEntriesInOneScanWithoutMassDisappearanceHold() async throws {
        await addThreeBooksToTheServer()
        let rig = try makeRig("abs-legacy-fold")
        await addLegacyChapters(rig)
        XCTAssertEqual(songCount(rig), 120)

        #if DEBUG
        var removals: [String] = []
        ScanService.pagedCommitBatchSizeForTesting = 55
        ScanService.pagedCommitEventsForTesting = { if $0.hasPrefix("removals ") { removals.append($0) } }
        defer {
            ScanService.pagedCommitBatchSizeForTesting = nil
            ScanService.pagedCommitEventsForTesting = nil
        }
        #endif
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        #if DEBUG
        XCTAssertEqual(removals, ["removals 40", "removals 40", "removals 40"])
        #endif
        XCTAssertEqual(songCount(rig), 3, "120 legacy chapter rows fold immediately into 3 book entries in one scan")
        for book in ["B1", "B2", "B3"] {
            let id = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: book, kind: .book)
            XCTAssertNotNil(rig.library.song(id: id))
        }
        XCTAssertTrue(rig.scan.syncStates[rig.source.id]?.missingCatalogSongIDs.isEmpty ?? true)
    }

    private func addThreeBooksToTheServer() async {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "B1", tracks: 40), .init(id: "B2", tracks: 40), .init(id: "B3", tracks: 40),
        ])
    }

    /// 旧版按章节入库的样子：B1、B2、B3 各 40 章。
    @discardableResult
    private func addLegacyChapters(_ rig: Rig) async -> [Song] {
        let chapters: [Song] = ["B1", "B2", "B3"].flatMap { bookID in
            (0..<40).map { idx in
                Song(
                    id: AudiobookshelfAPIProtocol.songID(sourceID: rig.source.id, itemID: bookID, kind: .file(ino: "\(bookID)-\(idx)")),
                    title: "\(bookID) \(idx + 1)",
                    albumID: bookID,
                    albumTitle: bookID,
                    trackNumber: idx + 1,
                    duration: 60,
                    fileFormat: .mp3,
                    filePath: AudiobookshelfAPIProtocol.trackPath(itemID: bookID, kind: .file(ino: "\(bookID)-\(idx)"), fileExtension: "mp3"),
                    sourceID: rig.source.id,
                    revision: "audiobookshelf:1690000000000:1000",
                    serverLibraryID: "lib-books"
                )
            }
        }
        rig.library.addSongs(chapters)
        await rig.library.waitForPendingIndex()
        await rig.library.waitForCatalogMirror()
        return chapters
    }

    #if DEBUG
    /// 收尾那一刻目录读不了（上次的分组重建没做完就退出了）：等它能读再分批收掉旧章节，不退回整源的单次提交。
    func testLegacyChaptersFoldInBatchesWhenTheCatalogIsUnreadableAtTheFinalCommit() async throws {
        await addThreeBooksToTheServer()
        let rig = try makeRig("abs-fold-unreadable")
        await addLegacyChapters(rig)
        let mirror = try XCTUnwrap(rig.library.catalogHost?.mirror)
        var events: [String] = []
        var held = false
        ScanService.pagedCommitBatchSizeForTesting = 55
        ScanService.pagedPreviewPublishesForTesting = { _ in
            guard !held else { return }
            held = true
            mirror.holdUnreadableForTesting(true)
        }
        ScanService.pagedCommitEventsForTesting = { event in
            events.append(event)
            if event == "waiting" { mirror.holdUnreadableForTesting(false) }
        }
        defer {
            ScanService.pagedCommitBatchSizeForTesting = nil
            ScanService.pagedPreviewPublishesForTesting = nil
            ScanService.pagedCommitEventsForTesting = nil
            mirror.holdUnreadableForTesting(false)
        }
        try await runScan(rig, mode: .deep)
        XCTAssertTrue(held, "the catalog became unreadable during the walk")
        XCTAssertEqual(events.first, "waiting")
        XCTAssertEqual(events.filter { $0.hasPrefix("removals ") }, ["removals 40", "removals 40", "removals 40"])
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 3)
    }

    /// 每删一批都给系统任务记进展；跟着曲库变化走的整库读压到删完，删完一定会补上。
    func testFoldingReportsProgressAndHoldsWholeLibraryReadsUntilTheLastBatch() async throws {
        await addThreeBooksToTheServer()
        let rig = try makeRig("abs-fold-quiet")
        let chapters = await addLegacyChapters(rig)
        _ = rig.library.createPlaylist(name: "Road", songIDs: [chapters[0].id, chapters[40].id, chapters[80].id])
        let continuation = FoldContinuation()
        var removing: [Bool] = []
        var removingAtTheEnd: Bool?
        var scheduledWhileRemoving = 0
        ScanService.pagedCommitBatchSizeForTesting = 55
        MusicLibrary.placeholderCandidateReadsForTesting = []
        ScanService.pagedCommitEventsForTesting = { event in
            if event.hasPrefix("removals ") {
                if removing.isEmpty { rig.scan.continuedScanSessions[rig.source.id] = continuation }
                removing.append(rig.library.isRemovingInBulk)
                if !rig.library.playlistPendingEntries.isEmpty, rig.library.playlistPendingResolutionTask != nil {
                    scheduledWhileRemoving += 1
                }
            } else if event == "final" {
                removingAtTheEnd = rig.library.isRemovingInBulk
            }
        }
        defer {
            ScanService.pagedCommitBatchSizeForTesting = nil
            ScanService.pagedCommitEventsForTesting = nil
            MusicLibrary.placeholderCandidateReadsForTesting = nil
        }
        try await runScan(rig, mode: .deep)
        XCTAssertEqual(removing, [true, true, true])
        XCTAssertEqual(removingAtTheEnd, false)
        XCTAssertEqual(scheduledWhileRemoving, 0, "no whole-library match between removal batches")
        XCTAssertGreaterThanOrEqual(continuation.inFlightCalls, 3, "every removed batch counts as progress")
        XCTAssertEqual(rig.library.playlistPendingEntries.count, 3, "playlist members keep their placeholders")
        await rig.library.waitForPendingPlaylistResolution()
        XCTAssertFalse(MusicLibrary.placeholderCandidateReadsForTesting?.isEmpty ?? true, "the held match ran afterwards")
        XCTAssertEqual(songCount(rig), 3)
        let gone = Set(chapters.map(\.id))
        XCTAssertTrue(rig.library.spokenWordSongIDs.isDisjoint(with: gone), "each batch takes its own chapters out of the spoken set")
    }

    /// 要删的行在主线程外读的这会儿曲库变了：读好的那份作废重读，别处刚写的不丢。
    func testAChangeWhileChaptersAreReadIsKeptAndTheBatchIsReadAgain() async throws {
        await addThreeBooksToTheServer()
        let rig = try makeRig("abs-fold-change")
        await addLegacyChapters(rig)
        let entryID = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "B1", kind: .book)
        var reads = 0
        ScanService.pagedCommitBatchSizeForTesting = 55
        MusicLibrary.incomingRowsReadDidFinishForTesting = {
            reads += 1
            guard reads == 1, var entry = rig.library.storedSong(id: entryID) else { return }
            entry.genre = "历史"
            rig.library.replaceSong(entry)
        }
        defer {
            ScanService.pagedCommitBatchSizeForTesting = nil
            MusicLibrary.incomingRowsReadDidFinishForTesting = nil
        }
        try await runScan(rig, mode: .deep)
        XCTAssertGreaterThanOrEqual(reads, 4, "three batches, the first one read twice")
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 3)
        XCTAssertEqual(rig.library.storedSong(id: entryID)?.genre, "历史")
    }

    /// 读的这会儿扫描被取消：这一批不删，压着的活放开，之后的一轮收完。
    func testCancellingWhileChaptersAreReadRemovesNothingAndTheNextScanFinishes() async throws {
        await addThreeBooksToTheServer()
        let rig = try makeRig("abs-fold-cancel")
        await addLegacyChapters(rig)
        var cancelled = false
        ScanService.pagedCommitBatchSizeForTesting = 55
        MusicLibrary.incomingRowsReadDidFinishForTesting = {
            guard !cancelled else { return }
            cancelled = true
            rig.scan.cancelScan(for: rig.source.id)
        }
        defer {
            ScanService.pagedCommitBatchSizeForTesting = nil
            MusicLibrary.incomingRowsReadDidFinishForTesting = nil
        }
        try await runScan(rig, mode: .deep)
        XCTAssertTrue(cancelled)
        for _ in 0..<200 where rig.library.isRemovingInBulk { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(rig.library.isRemovingInBulk)
        XCTAssertEqual(songCount(rig), 123, "three book entries landed, no chapter was removed")
        MusicLibrary.incomingRowsReadDidFinishForTesting = nil
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertEqual(songCount(rig), 3)
    }

    /// 服务端只列出几首、库里还有很多行的源也分批；有声书源不看目录这一刻读不读得了。
    func testTheCommitPathDependsOnSizeAndNotOnWhetherTheCatalogIsReadable() async throws {
        let rig = try makeRig("abs-route")
        let nav = MusicSource(id: "abs-route-nav", name: "Navidrome", type: .navidrome, host: "nav.example.com")
        let songs = (0..<6).map { index in
            Self.row("route-\(index)", "Song \(index)", album: "Album", artist: "Artist", path: "/\(index).flac", source: nav.id)
        }
        rig.library.addSongs(songs, affectedSourceIDs: [nav.id])
        await rig.library.waitForPendingIndex()
        await rig.library.waitForCatalogMirror()
        let mirror = try XCTUnwrap(rig.library.catalogHost?.mirror)
        defer {
            ScanService.pagedBatchedCommitThresholdForTesting = nil
            mirror.holdUnreadableForTesting(false)
        }
        ScanService.pagedBatchedCommitThresholdForTesting = 6
        XCTAssertFalse(rig.scan.commitsPagedStageInBatches(source: nav, stagedSongCount: 1, library: rig.library))
        ScanService.pagedBatchedCommitThresholdForTesting = 5
        XCTAssertTrue(rig.scan.commitsPagedStageInBatches(source: nav, stagedSongCount: 1, library: rig.library))
        mirror.holdUnreadableForTesting(true)
        XCTAssertFalse(rig.library.appliesIncomingSongsWithoutTheModel)
        XCTAssertTrue(rig.scan.commitsPagedStageInBatches(source: rig.source, stagedSongCount: 1, library: rig.library))
    }
    #endif

    func testUnreadableBookKeepsPreviousEntryUntilTracksReturn() async throws {
        await server.addLibrary(id: "books", name: "Books", mediaType: "book", items: [
            .init(id: "A", tracks: 3, title: "远岸"), .init(id: "B", tracks: 1),
        ])
        let rig = try makeRig("abs-skip")
        let unread = AudiobookshelfUnreadBooks(sourceID: rig.source.id)
        defer { unread.replace(with: []) }
        try await runScan(rig, mode: .deep)
        await server.setTracks(of: "A", to: 0)
        await server.rename("B", to: "雨后")
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertTrue(rig.scan.scanStates[rig.source.id]?.reconciliationMessage?.contains("远岸") == true)
        let a = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "A", kind: .book)
        let b = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "B", kind: .book)
        XCTAssertEqual(rig.library.storedSong(id: a)?.contentMetadata?.embeddedChapterCount, 3)
        XCTAssertEqual(rig.library.storedSong(id: b)?.title, "雨后")
        await server.setTracks(of: "A", to: 4)
        try await runScan(rig, mode: .deep)
        XCTAssertTrue(unread.books.isEmpty)
        XCTAssertEqual(rig.library.storedSong(id: a)?.contentMetadata?.embeddedChapterCount, 4)
    }

    func testPodcastLibraryDefaultsUpgradeOldTagsAndPreserveExplicitChoices() async throws {
        await seedServer()
        let rig = try makeRig("abs-podcast-defaults")
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("kinds.json"))
        store.updateFolderTagSources([rig.source])
        let id = rig.source.id
        let libraries = try await rig.connector.fetchServerLibraries()
        let page = try await rig.connector.songCatalogPage(from: "/", offset: 4)
        let showEntry = try XCTUnwrap(page.songs.first?.song)
        XCTAssertEqual(showEntry.serverLibraryID, "lib-pods")
        store.setLibraryKind(.spokenWord, sourceID: id, libraryID: "lib-pods")
        XCTAssertTrue(store.isPodcast(showEntry))
        store.registerDefaultSpokenWordLibraries(sourceID: id, libraries: libraries)
        XCTAssertEqual(store.libraryKind(sourceID: id, libraryID: "lib-pods"), .podcast)
        XCTAssertEqual(store.libraryKind(sourceID: id, libraryID: "lib-books"), .spokenWord)
        store.setLibraryKind(.spokenWord, sourceID: id, libraryID: "lib-pods", marksPodcastDecision: true)
        store.registerDefaultSpokenWordLibraries(sourceID: id, libraries: libraries)
        XCTAssertEqual(store.kind(for: showEntry), .spokenWord)
        store.setKind(.podcast, forSongIDs: [showEntry.id])
        XCTAssertTrue(store.isPodcast(showEntry))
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
        XCTAssertTrue(paths.first?.contains("/last-book/catalog/") == true)
    }

    func testDuplicateAcrossListBlocksKeepsRawOffsetsAndDeduplicatesEntries() async throws {
        let items = ["A", "B", "B", "C", "D", "E"].map { FakeAudiobookshelfServer.Item(id: $0, tracks: 1) }
        await server.addLibrary(id: "books", name: "Books", mediaType: "book", items: items)
        let rig = try makeRig("abs-block-overlap")
        var collected: [ConnectorScannedSong] = []
        var rawIDs: [String] = []
        var sawWithhold = false
        var offset: Int? = 0
        while let current = offset {
            let page = try await rig.connector.songCatalogPage(from: "/", offset: current)
            rawIDs += page.itemIDs
            collected += page.songs
            if page.withholdsRemovals { sawWithhold = true }
            offset = page.nextOffset
        }
        XCTAssertEqual(rawIDs, items.map(\.id))
        XCTAssertTrue(sawWithhold)
        XCTAssertEqual(collected.count, 5)
        XCTAssertEqual(Set(collected.map(\.song.id)).count, 5)
    }

    func testRepeatedBookAcrossScanPagesDefersRemovalUntilStableWalk() async throws {
        let items = ["A", "B", "C", "D", "E", "F", "G"].map { FakeAudiobookshelfServer.Item(id: $0, tracks: 1) }
        await server.addLibrary(id: "books", name: "Books", mediaType: "book", items: items)
        let rig = try makeRig("abs-page-overlap")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 7)
        await server.replace("F", with: .init(id: "E", tracks: 1))
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        let previous = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "F", kind: .book)
        XCTAssertNotNil(rig.library.song(id: previous))
        XCTAssertEqual(songCount(rig), 7)
        await server.replace("E", with: .init(id: "H", tracks: 1))
        try await runScan(rig, mode: .deep)
        XCTAssertNil(rig.scan.scanStates[rig.source.id]?.failureMessage)
        XCTAssertNil(rig.library.song(id: previous))
        XCTAssertEqual(songCount(rig), 7)
    }

    func testIncrementalDeltaUpdatesBookEntriesWithoutExpandingTracks() async throws {
        await seedServer()
        let rig = try makeRig("abs-delta")
        try await runScan(rig)
        let baseline = try await rig.connector.fetchServerCatalogScanStatus(changedSince: nil)
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 7)

        await server.rename("B3", to: "暮春")
        let edited = try await rig.connector.fetchServerCatalogScanStatus(changedSince: nil)
        XCTAssertNotEqual(edited.contentRevision, baseline.contentRevision)
        try await runScan(rig)
        let b3ID = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "B3", kind: .book)
        XCTAssertEqual(rig.library.storedSong(id: b3ID)?.title, "暮春")

        await server.setTracks(of: "B2", to: 18)
        try await runScan(rig)
        let b2ID = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "B2", kind: .book)
        XCTAssertEqual(rig.library.storedSong(id: b2ID)?.contentMetadata?.embeddedChapterCount, 18)
        XCTAssertEqual(songCount(rig), 7)

        await server.removeItem("B4")
        try await runScan(rig)
        XCTAssertEqual(songCount(rig), 6)
        let expandedBatches = await server.expandedBatches
        XCTAssertEqual(expandedBatches, [], "incremental refreshes never expand book track lists")
    }

    func testWhatTheListenerFilledInAndServerCoverRemovalBehaveCorrectlyOnBookEntries() async throws {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "B1", tracks: 10, author: nil, hasCover: true),
            .init(id: "B2", tracks: 5, author: nil, hasCover: false),
        ])
        let rig = try makeRig("abs-cover-and-edits")
        try await runScan(rig)
        let b1ID = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "B1", kind: .book)
        let b2ID = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "B2", kind: .book)

        var filled = try XCTUnwrap(rig.library.storedSong(id: b2ID))
        filled.genre = "历史"
        filled.year = 2020
        rig.library.replaceSong(filled)
        await rig.library.waitForPendingIndex()
        await rig.library.waitForCatalogMirror()

        await server.edit("B1", hasCover: false)
        try await runScan(rig)
        XCTAssertNil(rig.library.storedSong(id: b1ID)?.coverArtFileName)
        XCTAssertEqual(rig.library.storedSong(id: b2ID)?.genre, "历史")
        XCTAssertEqual(rig.library.storedSong(id: b2ID)?.year, 2020)
    }

    /// 播放接近远程分页有声书页尾时，自动预取下一页并更新追踪器会话，不得触发 Swift 独占访问冲突。
    func testPlaybackNearEndOfPagePrefetchesNextPageWithoutExclusivityConflict() async throws {
        await server.addLibrary(id: "lib-books", name: "Books", mediaType: "book", items: [
            .init(id: "LONG", tracks: 150, title: "Long Book")
        ])
        let rig = try makeRig("abs-paged-prefetch")
        try await runScan(rig)
        let entryID = AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: rig.source.id, itemID: "LONG", kind: .book)
        let entry = try XCTUnwrap(rig.library.storedSong(id: entryID))
        let reference = try XCTUnwrap(
            ServerPagedBookReference.fromCatalogEntry(sourceID: entry.sourceID, filePath: entry.filePath)
        )
        let page1 = try await rig.manager.fetchBookChapterPage(reference: reference, offset: 0, limit: 100)
        XCTAssertEqual(page1.songs.count, 100)
        XCTAssertEqual(page1.nextOffset, 100)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "abs-paged-prefetch-\(UUID().uuidString)"))
        let player = AudioPlayerService(
            sourceManager: rig.manager,
            library: rig.library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("prefetch-session.json")),
            activateAudioSession: { _ in }
        )
        defer {
            player.stop()
            PagedSpokenWordPlaybackTracker.shared.clearIfUnrelated(to: nil)
        }

        player.queueEntries = page1.songs.map { QueueEntry(song: $0) }
        player.installPagedSpokenWordSession(
            reference: reference,
            windowStartOffset: page1.offset,
            nextOffset: page1.nextOffset,
            totalCount: page1.totalCount,
            totalDuration: page1.totalDuration
        )
        player.notePagedSpokenWordTrackChange(to: page1.songs[95])
        XCTAssertEqual(PagedSpokenWordPlaybackTracker.shared.activeSession?.isFetchingNextPage, false)
        player.notePagedSpokenWordTrackChange(to: page1.songs[98])

        let deadline = ContinuousClock.now + .seconds(10)
        while player.queueEntries.count < 150, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.queueEntries.count, 150)
        XCTAssertEqual(Set(player.queueEntries.map(\.song.id)).count, 150)
        XCTAssertEqual(PagedSpokenWordPlaybackTracker.shared.activeSession?.totalCount, 150)
        XCTAssertNil(PagedSpokenWordPlaybackTracker.shared.activeSession?.nextOffset)
    }

    func testReopeningSameBookWhileFetchingDoesNotUnlockNewPage() async throws {
        let reference = try XCTUnwrap(ServerPagedBookReference.fromCatalogEntry(
            sourceID: "abs", filePath: AudiobookshelfAPIProtocol.catalogEntryPath(itemID: "BOOK", kind: .book)
        ))
        let tracker = PagedSpokenWordPlaybackTracker.shared
        defer { tracker.clearIfUnrelated(to: nil) }
        let (started, start) = AsyncStream<Void>.makeStream()
        let (pending, finish) = AsyncStream<Void>.makeStream()
        defer { finish.finish() }
        tracker.install(reference: reference, windowStartOffset: 0, nextOffset: 100, totalCount: 300, totalDuration: 600)
        let first = try XCTUnwrap(tracker.scheduleFetch {
            start.finish()
            for await _ in pending {}
        })
        for await _ in started {}
        tracker.install(reference: reference, windowStartOffset: 100, nextOffset: 200, totalCount: 300, totalDuration: 600)
        let (current, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let second = try XCTUnwrap(tracker.scheduleFetch { for await _ in current {} })
        await first.value
        XCTAssertNil(tracker.scheduleFetch { XCTFail("A duplicate prefetch was started") })
        release.finish()
        await second.value
        XCTAssertEqual(tracker.activeSession?.isFetchingNextPage, false)
    }
}

@MainActor
private final class FoldContinuation: ScanBackgroundContinuation {
    let identifier = UUID()
    var isGranted = true
    var inFlightCalls = 0
    func update(scannedCount: Int, totalCount: Int, pagedComparisonCount: Int?) {}
    func updateAuxiliaryProgress(_ count: Int) {}
    func noteActivity() {}
    func noteInFlightWork() { inFlightCalls += 1 }
    func finish(scanCompleted: Bool) { isGranted = false }
}

actor FakeAudiobookshelfServer {
    struct Item: Sendable {
        var id: String
        var tracks: Int
        var title: String?
        var added = 0
        var edits = 0
        var replacedFile: Int?
        var author: String? = "Author"
        var hasCover = false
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
    private(set) var expandedBatches: [[String]] = []
    private(set) var statsRequests = 0
    private(set) var listRequests = 0

    func addLibrary(id: String, name: String, mediaType: String, items: [Item]) {
        let base = libraries.reduce(0) { $0 + $1.items.count }
        let stamped = items.enumerated().map { index, item -> Item in
            var stamped = item
            stamped.added = (base + index) * 1_000
            return stamped
        }
        libraries.append(Library(id: id, name: name, mediaType: mediaType, items: stamped))
    }

    func resetLog() { expandedBatches = [] }

    func rename(_ id: String, to title: String) {
        for i in libraries.indices {
            if let j = libraries[i].items.firstIndex(where: { $0.id == id }) {
                libraries[i].items[j].title = title
                libraries[i].items[j].edits += 1
            }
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

    func replace(_ id: String, with replacement: Item) {
        for i in libraries.indices {
            if let j = libraries[i].items.firstIndex(where: { $0.id == id }) { libraries[i].items[j] = replacement }
        }
    }

    func removeItem(_ itemID: String) {
        for index in libraries.indices { libraries[index].items.removeAll { $0.id == itemID } }
    }

    func setTracks(of itemID: String, to count: Int) {
        for index in libraries.indices {
            for item in libraries[index].items.indices where libraries[index].items[item].id == itemID {
                libraries[index].items[item].tracks = count
                libraries[index].items[item].edits += 1
            }
        }
    }

    func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let parts = url.path.split(separator: "/").map(String.init)
        let query = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, last in last }
        )
        switch parts {
        case ["api", "libraries"]:
            listRequests += 1
            let listed = libraries.enumerated().map { index, library -> [String: Any] in
                ["id": library.id, "name": library.name, "mediaType": library.mediaType, "displayOrder": index]
            }
            return try Self.json(url, ["libraries": listed] as [String: Any])
        case let path where path.count == 4 && path[1] == "libraries" && path[3] == "items":
            listRequests += 1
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
            expandedBatches.append(ids)
            let found = ids.compactMap { expanded($0) }
            return try Self.json(url, ["libraryItems": found] as [String: Any])
        case let path where path.count == 3 && path[1] == "items":
            guard let item = expanded(path[2]) else { return try Self.json(url, [String: Any](), status: 404) }
            return try Self.json(url, item)
        case ["api", "me"]:
            return try Self.json(url, ["mediaProgress": [Any]()] as [String: Any])
        default:
            return try Self.json(url, [String: Any](), status: 404)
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
