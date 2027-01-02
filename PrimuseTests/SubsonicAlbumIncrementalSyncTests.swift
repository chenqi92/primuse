import Foundation
import Observation
import PrimuseKit
import XCTest
@testable import Primuse

/// 按专辑增量同步(`SubsonicSource+AlbumIncrementalSync.swift`)对着一台假的 Navidrome 走一遍:
/// 完整走查记账本 → 加专辑 → 删整张专辑 → 删专辑里一首(有 / 没有网页端变化源)→ 只改标签。
@MainActor
final class SubsonicAlbumIncrementalSyncTests: XCTestCase {
    private var host = ""
    private var sourceID = ""
    private var server: FakeNavidrome!
    private var ledger: SubsonicAlbumLedgerStore!
    private var source: SubsonicSource!
    private var session: URLSession!

    override func setUp() async throws {
        host = UUID().uuidString.lowercased() + ".invalid"
        sourceID = "nav-\(UUID().uuidString.prefix(6))"
        server = FakeNavidrome()
        server.addAlbum("A", tracks: ["a1", "a2"])
        server.addAlbum("B", tracks: ["b1"])
        FakeNavidromeURLProtocol.install(server, host: host)
        ledger = try SubsonicAlbumLedgerStore(path: ":memory:")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeNavidromeURLProtocol.self]
        session = URLSession(configuration: config)
        source = SubsonicSource(
            sourceID: sourceID, sourceType: .navidrome, host: host, port: nil,
            useSsl: true, basePath: nil, username: "qa", password: "qa", session: session,
            albumCatalogStore: nil, albumLedgerStore: ledger
        )
    }

    override func tearDown() async throws {
        session.invalidateAndCancel()
        FakeNavidromeURLProtocol.remove(host)
    }

    @MainActor @Observable
    fileprivate final class TestNetwork: CatalogRefreshNetwork {
        var hasDeterminedPath = true
        var isReachable = true
        var isOnUnmeteredNetwork = true
    }

    func testColdLaunchAfterNetworkRecoveryImportsOnceAndForegroundHonorsCooldown() async throws {
        let suite = "CatalogReopen-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { @MainActor in
            defaults.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: root)
        }
        let connector = try XCTUnwrap(source)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"), publishesKeychainOptOuts: false)
        var initial = MusicSource(id: sourceID, name: "Test", type: .navidrome, host: host)
        initial.lastScannedAt = Date()
        initial.songCount = 3
        let configuration = initial
        store.add(configuration)
        let manager = SourceManager(sourcesProvider: { [configuration] }, connectorFactory: { _ in connector })
        let scan = finishingAtTeardown(ScanService(
            fileManager: ScanStateRootFileManager(root: root.appendingPathComponent("scan")),
            connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        ))
        scan.automaticScansAllowed = { true }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library"),
                                                     catalogMirroring: .enabled(startDelay: .zero)))
        await library.whenReady()
        let before = try await walkPage()
        library.addSongs(before, affectedSourceIDs: [sourceID], pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        let player = AudioPlayerService(
            library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: root.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let scraper = MusicScraperService(sourceManager: manager, checkpointDirectory: root.appendingPathComponent("scrape"))
        let network = TestNetwork()
        let previous = ServerCatalogAutoRefreshCoordinator(
            sourceManager: manager, scanService: scan, library: library, sourcesStore: store,
            scraperService: scraper, player: player, defaults: defaults, network: network
        )
        previous.setApplicationActive(true)
        previous.setRefreshInterval(.onAppOpen, for: sourceID)
        previous.setEnabled(true, for: sourceID)
        for _ in 0..<150 where previous.lastCheckAfterScan(for: configuration) == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let firstCheck = try XCTUnwrap(previous.lastCheckAfterScan(for: configuration))
        previous.setApplicationActive(false)
        let refresh = ServerCatalogAutoRefreshCoordinator(
            sourceManager: manager, scanService: scan, library: library, sourcesStore: store,
            scraperService: scraper, player: player, defaults: defaults, network: network
        )
        defer {
            refresh.setEnabled(false, for: sourceID)
            scraper.cancel()
        }
        var downloads: [String] = []
        let auto = SourceNewSongAutoDownloadCoordinator(
            library: library, sourcesStore: store, sourceManager: manager, defaults: defaults,
            network: network, isAutomaticRefreshEnabled: { [weak refresh] in refresh?.isEnabled(for: $0) == true },
            localDownloader: { song, _ in
                downloads.append(SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: song.filePath) ?? "")
                return .succeeded
            }, workEligibilityProvider: { network.isOnUnmeteredNetwork }
        )
        refresh.sourceAutoDownload = auto
        var commits = 0
        scan.successfulSourceScanHandler = { [weak refresh] id, completion in
            commits += 1
            refresh?.sourceScanSucceeded(sourceID: id, completion: completion)
        }
        scan.automaticRefreshDidStartHandler = { [weak refresh] in refresh?.automaticRefreshDidStart(sourceID: $0) }
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(store.source(id: sourceID)?.lastScannedAt, configuration.lastScannedAt)
        refresh.setApplicationActive(true)
        auto.setEnabled(true, for: sourceID)
        await auto.waitUntilIdle()
        XCTAssertNotNil(auto.watermark(for: sourceID))
        // 冷启动时网络未就绪，恢复后仍须检查。只改曲目总数，服务器时钟还在同一秒。
        network.hasDeterminedPath = false
        network.isReachable = false
        network.isOnUnmeteredNetwork = false
        server.addAlbum("C", tracks: ["c1"])
        refresh.startColdLaunchRefresh(after: .zero)
        refresh.setApplicationActive(true)
        refresh.setApplicationActive(true)
        for _ in 0..<100 where !refresh.watchingNetwork { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(refresh.watchingNetwork)
        XCTAssertEqual(server.statusRequests, 1)
        XCTAssertEqual(commits, 0)
        network.hasDeterminedPath = true
        network.isReachable = true
        network.isOnUnmeteredNetwork = true
        for _ in 0..<300 where commits == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(commits, 1, scan.scanStates[sourceID]?.failureMessage ?? "Missing commit")
        let updated = try XCTUnwrap(store.source(id: sourceID))
        XCTAssertGreaterThan(try XCTUnwrap(updated.lastScannedAt), firstCheck)
        XCTAssertEqual(updated.songCount, 4)
        let count = await library.settledSongCount(forSourceID: sourceID)
        XCTAssertEqual(count, 4)
        await auto.waitUntilIdle()
        XCTAssertEqual(downloads, ["c1"])
        XCTAssertNil(refresh.lastCheckAfterScan(for: updated))

        let probes = server.statusRequests
        refresh.setApplicationActive(false)
        refresh.setApplicationActive(true)
        refresh.setApplicationActive(true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.statusRequests, probes)
        let manual = await refresh.refreshNow()
        XCTAssertEqual(manual.upToDateCount, 1)
        XCTAssertEqual(server.statusRequests, probes + 1)
    }

    func testLaunchFollowsRunningScanAndPicksUpNewAlbumWithoutStartingAnotherScan() async throws {
        let (library, marker) = try await walk(generation: "before-launch")
        var scans = ServerCatalogAutoRefreshCoordinator.LaunchScans()
        server.isScanning = true
        let busy = try await source.fetchServerCatalogScanStatus(changedSince: nil)
        XCTAssertEqual(scans.claim(sourceID, identity: host, isScanning: busy.isScanning), .followExisting)
        XCTAssertTrue(scans.isFollowing(sourceID))

        server.addAlbum("C", tracks: ["c1"])
        server.rescan()
        server.isScanning = false
        let done = try await source.fetchServerCatalogScanStatus(changedSince: nil)
        XCTAssertFalse(done.isScanning)
        XCTAssertEqual(scans.claim(sourceID, identity: host, isScanning: done.isScanning), .none)
        scans.finish(sourceID)
        XCTAssertFalse(scans.isFollowing(sourceID))
        XCTAssertFalse(scans.isPending(sourceID, identity: host))
        let delta = try await incremental(marker, library)
        XCTAssertEqual(delta.upserts.map(\.song.title), ["Track c1"])
        XCTAssertEqual(server.getAlbumCalls, ["C"])
    }

    func testLaunchScanRetriesOnlyCheckStatusUntilIdentityChangesOrAuthenticationRecovers() {
        var scans = ServerCatalogAutoRefreshCoordinator.LaunchScans()
        XCTAssertEqual(scans.claim(sourceID, identity: host, isScanning: false), .request)
        // 即使 startScan 回包丢失，下一次探测也不能重复请求。
        XCTAssertEqual(scans.claim(sourceID, identity: host, isScanning: false), .none)
        XCTAssertTrue(scans.isFollowing(sourceID))
        scans.finish(sourceID)
        XCTAssertEqual(scans.claim(sourceID, identity: host, isScanning: false), .none)
        XCTAssertEqual(scans.claim(sourceID, identity: "another-account", isScanning: false), .request)
        scans.reset(sourceID)
        XCTAssertFalse(scans.isFollowing(sourceID))
        XCTAssertEqual(scans.claim(sourceID, identity: "another-account", isScanning: false), .request)
    }

    /// 四十多万首的库整库走一遍要很久,期间服务端定时重扫一次(`lastScan` 变了、歌数没变)就算漂移。
    /// 前后歌数、暂存条目数、账本记下的歌都对得上时账本照样留下,下一轮按专辑增量;对不上的照旧不留。
    func testDriftedWalkKeepsTheAlbumLedgerWhenEveryCountAgrees() async throws {
        let startRevision = try await source.stableSongCatalogRevision()
        let revision = try XCTUnwrap(startRevision)
        let generation = "drift-walk"
        let listed = try await source.recordAlbumListing(ledger: ledger, generation: generation, committed: nil,
            serverCount: SubsonicAlbumLedgerPlanner.itemCount(fromRevision: revision))
        XCTAssertEqual(listed, 2)
        let rows = try await walkPage()
        try ledger.recordWalk(sourceID: sourceID, generation: generation, members: rows.map {
            (songID: SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: $0.filePath) ?? "", albumID: $0.serverCatalogAlbum?.id)
        })
        server.rescan()
        let finalRevision = try await source.stableSongCatalogRevision()
        XCTAssertNotEqual(finalRevision, revision)
        let verified = ScanService.driftVerifiedItemCount(finalRevision: finalRevision, expected: 3, staged: 3)
        XCTAssertEqual(verified, 3)
        XCTAssertNil(ScanService.driftVerifiedItemCount(finalRevision: finalRevision, expected: 4, staged: 3))
        XCTAssertNil(ScanService.driftVerifiedItemCount(finalRevision: finalRevision, expected: 3, staged: 2))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drift-ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let scan = ScanService(fileManager: ScanStateRootFileManager(root: root))
        ScanService.subsonicAlbumLedgerForTesting = ledger
        defer { ScanService.subsonicAlbumLedgerForTesting = nil }
        let navidrome = MusicSource(id: sourceID, name: "W1", type: .navidrome, host: host, username: "qa")
        let mismatched = await scan.subsonicAlbumLedgerSurvivesDrift(
            source: navidrome, driftObserved: true, stageSessionID: generation, verifiedItemCount: 4
        )
        XCTAssertFalse(mismatched)
        let survives = await scan.subsonicAlbumLedgerSurvivesDrift(
            source: navidrome, driftObserved: true, stageSessionID: generation, verifiedItemCount: verified
        )
        XCTAssertTrue(survives)
        func committedState(ledgerSurvivesDrift: Bool) -> SourceSyncState {
            scan.pagedCandidateSyncState(
                sourceID: sourceID, scopeFingerprint: "scope", identityScopeFingerprint: "scope", index: SourceSyncIndex(),
                previousState: nil, committedAt: Date(), driftObserved: true,
                deletionPlan: ServerCatalogDeletionConfirmationPolicy.Plan(), initialRevision: revision,
                stageSessionID: generation, ledgerSurvivesDrift: ledgerSurvivesDrift, itemCount: rows.count
            )
        }
        XCTAssertNil(committedState(ledgerSurvivesDrift: false).catalogSyncMarker?.albumLedgerGeneration)
        let kept = committedState(ledgerSurvivesDrift: true)
        let marker = try XCTUnwrap(kept.catalogSyncMarker)
        XCTAssertEqual(marker.albumLedgerGeneration, generation)
        XCTAssertNil(ServerCatalogIncrementalSyncPolicy.refusal(
            mode: .automatic, marker: marker, lastFullScanAt: kept.lastFullScanAt,
            requiresDeepScan: kept.requiresDeepScan, requiresAlbumLedger: true
        ))

        // 下一轮:按专辑增量,只拉新加的那一张。
        server.addAlbum("C", tracks: ["c1"])
        server.rescan()
        let changes = try await incremental(marker, rows)
        XCTAssertEqual(changes.upserts.map(\.song.title), ["Track c1"])
        XCTAssertEqual(server.getAlbumCalls, ["C"])
        XCTAssertEqual(try ledger.committed(sourceID: sourceID, generation: generation)?.countComparable, true)
    }

    func testLedgerProgressCountsOnlyNonemptyPagesBeforeReadingSongs() async throws {
        var pages = 0
        let count = try await source.recordAlbumListing(ledger: ledger, generation: "page", committed: nil, serverCount: 3) { pages += 1 }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(pages, 1)
    }

    func testFullWalkReusesLedgerAlbumListingWithoutDuplicateAlbumPagination() async throws {
        let scanID = UUID()
        let revision = try await source.stableSongCatalogRevision()
        try await source.beginCatalogEnrichment(scanID: scanID, revision: revision)
        let count = try await source.recordAlbumListing(ledger: ledger, generation: "full", committed: nil, serverCount: 3)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(server.albumListRequests, 1)

        let ready = await source.readyCatalogEnrichment(scanID: scanID)
        XCTAssertEqual(ready?.albums.count, 2)

        let page = try await source.songCatalogPage(from: "/", offset: 0)
        XCTAssertEqual(page.songs.count, 3)
        let finished = try await source.finishCatalogEnrichment(scanID: scanID, progress: nil)
        await source.endCatalogEnrichment(scanID: scanID)

        XCTAssertEqual(finished?.albums, ready?.albums)
        XCTAssertEqual(server.albumListRequests, 1, "song walk must not re-fetch the entire album catalog a second time")
        let trailing = await source.readyCatalogEnrichment(scanID: scanID)
        XCTAssertNil(trailing)
    }

    func testAlbumLedgerFindsAddedRemovedAndRetaggedSongs() async throws {
        var (library, marker) = try await walk(generation: "walk-1")
        XCTAssertEqual(library.count, 3)

        // 服务端没扫过:什么都不拉。
        var changes = try await incremental(marker, library)
        XCTAssertTrue(changes.upserts.isEmpty)
        XCTAssertEqual(changes.verifiedDeletedSongIDs, [])
        XCTAssertEqual(changes.marker, marker)
        XCTAssertEqual(server.getAlbumCalls, [])

        // 加了一张专辑:只拉这一张。
        server.addAlbum("C", tracks: ["c1", "c2"])
        server.rescan()
        changes = try await incremental(marker, library)
        XCTAssertEqual(Set(changes.upserts.map(\.song.title)), ["Track c1", "Track c2"])
        XCTAssertEqual(changes.verifiedDeletedSongIDs, [])
        XCTAssertEqual(server.getAlbumCalls, ["C"])
        XCTAssertEqual(changes.marker.itemCount, 5)
        XCTAssertNotEqual(changes.marker.albumLedgerGeneration, marker.albumLedgerGeneration)
        // 同一首歌在增量与完整走查里得到同一行(专辑补全一致),不会来回重写。
        let walked = try await walkRows()
        for scanned in changes.upserts {
            XCTAssertEqual(scanned.song, walked[scanned.song.id], scanned.song.title)
        }
        (library, marker) = commit(changes, into: library)

        // 整张专辑没了(文件都丢了):服务端确认后直接删。
        server.removeAlbum("B")
        server.rescan()
        changes = try await incremental(marker, library)
        XCTAssertTrue(changes.upserts.isEmpty)
        XCTAssertEqual(changes.verifiedDeletedSongIDs, [libraryID("b1", library)])
        (library, marker) = commit(changes, into: library)

        // 专辑还在、删了其中一首:专辑曲目数把丢失的文件也算进去,指纹看不出来。
        server.markMissing("a2")
        server.rescan()
        server.nativeEnabled = false
        do {
            _ = try await incremental(marker, library)
            XCTFail("without the change feed the count mismatch hands the scan to the complete walk")
        } catch let error as PagedSongCatalogError {
            XCTAssertEqual(error, .unavailable)
        }
        server.nativeEnabled = true
        changes = try await incremental(marker, library)
        XCTAssertEqual(changes.verifiedDeletedSongIDs, [libraryID("a2", library)])
        XCTAssertTrue(changes.upserts.isEmpty)
        (library, marker) = commit(changes, into: library)

        // 只改了标签:专辑指纹不变,变化源点名这张专辑。
        server.retitle("a1", to: "Track a1 (Remastered)")
        server.rescan()
        changes = try await incremental(marker, library)
        XCTAssertEqual(changes.upserts.map(\.song.title), ["Track a1 (Remastered)"])
        XCTAssertEqual(changes.upserts.first?.song.id, libraryID("a1", library))
        XCTAssertEqual(changes.verifiedDeletedSongIDs, [])
        (library, marker) = commit(changes, into: library)
        XCTAssertEqual(marker.itemCount, 3)
    }

    func testNativeDeltaSkipsAlbumPagesAndChecksMissingSongsAgainstAlbum() async throws {
        var (library, marker) = try await walk(generation: "native")
        let lists = server.albumListRequests
        server.addAlbum("C", tracks: ["c1"])
        server.rescan()
        let added = try await incremental(marker, library)
        XCTAssertEqual(added.upserts.map(\.song.title), ["Track c1"])
        XCTAssertEqual(server.getAlbumCalls, ["C"])
        (library, marker) = commit(added, into: library)

        server.retitle("a1", to: "Changed")
        server.rescan()
        let edited = try await incremental(marker, library)
        XCTAssertTrue(edited.upserts.contains { $0.song.title == "Changed" })
        XCTAssertEqual(server.getAlbumCalls, ["A"])
        (library, marker) = commit(edited, into: library)

        server.reportMissingOnly("a2")
        server.rescan()
        let stillHere = try await incremental(marker, library)
        XCTAssertEqual(stillHere.verifiedDeletedSongIDs, [])
        XCTAssertEqual(server.getAlbumCalls, ["A"])
        (library, marker) = commit(stillHere, into: library)

        server.markMissing("a2")
        server.rescan()
        let removed = try await incremental(marker, library)
        XCTAssertEqual(removed.verifiedDeletedSongIDs, [libraryID("a2", library)])
        XCTAssertEqual(server.getAlbumCalls, ["A"])
        XCTAssertEqual(server.albumListRequests, lists)
        (library, marker) = commit(removed, into: library)

        server.rescan()
        let unchanged = try await incremental(marker, library)
        XCTAssertEqual(server.getAlbumCalls, [], "the album details from the native pass must not cause another fetch")
        XCTAssertTrue(unchanged.upserts.isEmpty)
        XCTAssertEqual(unchanged.verifiedDeletedSongIDs, [])
    }

    func testNativeFeedWithAnOlderUnreportedAdditionFallsBackToAlbumsBeforeSongs() async throws {
        let (library, marker) = try await walk(generation: "gap")
        let lists = server.albumListRequests
        server.addAlbum("C", tracks: ["old"])
        server.backdate("old")
        server.addAlbum("D", tracks: ["recent"])
        server.rescan()
        let delta = try await incremental(marker, library)
        XCTAssertEqual(Set(delta.upserts.map(\.song.title)), ["Track old", "Track recent"])
        XCTAssertEqual(server.albumListRequests, lists + 1)
        XCTAssertEqual(delta.marker.itemCount, 5)
        XCTAssertEqual(delta.verifiedDeletedSongIDs, [])
    }

    func testNativeUnavailableStillFindsAddedAlbums() async throws {
        let (library, marker) = try await walk(generation: "offline")
        let lists = server.albumListRequests
        server.nativeEnabled = false
        server.addAlbum("C", tracks: ["c1"])
        server.rescan()
        let delta = try await incremental(marker, library)
        XCTAssertEqual(delta.upserts.map(\.song.title), ["Track c1"])
        XCTAssertEqual(server.getAlbumCalls, ["C"])
        XCTAssertEqual(server.albumListRequests, lists + 1)
    }

    func testLargeAlbumListingSpillsMetadataAndStillEnrichesSongPages() async throws {
        server.extraAlbums = 100_000
        let scanID = UUID()
        try await source.beginCatalogEnrichment(scanID: scanID, revision: nil)
        let count = try await source.recordAlbumListing(ledger: ledger, generation: "large", committed: nil, serverCount: 3)
        XCTAssertEqual(count, 100_002)
        XCTAssertEqual(try ledger.openWalkGeneration(sourceID: sourceID), "large")
        let ready = await source.readyCatalogEnrichment(scanID: scanID)
        XCTAssertLessThan(try XCTUnwrap(ready?.albums.count), 10_000)
        let page = try await source.songCatalogPage(from: "/", offset: 0)
        XCTAssertEqual(page.songs.first?.song.albumArtistName, "Various Artists")
        XCTAssertEqual(server.albumListRequests, 51)
        await source.endCatalogEnrichment(scanID: scanID)

        let revision = try await source.stableSongCatalogRevision()
        let library = page.songs.map(\.song)
        try ledger.recordWalk(sourceID: sourceID, generation: "large", members: library.map {
            (SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: $0.filePath) ?? "", $0.serverCatalogAlbum?.id)
        })
        let marker = ServerCatalogSyncMarker(catalogRevision: try XCTUnwrap(revision), modifiedSince: server.now,
                                             itemCount: library.count, albumLedgerGeneration: "large")
        server.nativeEnabled = false
        server.addAlbum("C", tracks: ["c1"])
        server.rescan()
        let delta = try await incremental(marker, library)
        XCTAssertEqual(delta.upserts.map(\.song.title), ["Track c1"])
        XCTAssertEqual(server.getAlbumCalls, ["C"])
        XCTAssertEqual(server.albumListRequests, 102)
    }

    /// 切到后台、断线打断之后再扫,从停下的那一页接着比、已经拉过的专辑不再拉;服务端又扫过就从头比。
    func testInterruptedAlbumCheckContinuesUntilTheServerRescans() async throws {
        server.extraAlbums = 10_000
        let scanID = UUID()
        try await source.beginCatalogEnrichment(scanID: scanID, revision: nil)
        let count = try await source.recordAlbumListing(ledger: ledger, generation: "base", committed: nil, serverCount: 3)
        XCTAssertEqual(count, 10_002)
        let library = try await source.songCatalogPage(from: "/", offset: 0).songs.map(\.song)
        await source.endCatalogEnrichment(scanID: scanID)
        try ledger.recordWalk(sourceID: sourceID, generation: "base", members: library.map {
            (SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: $0.filePath) ?? "", $0.serverCatalogAlbum?.id)
        })
        let revision = try await source.stableSongCatalogRevision()
        let marker = ServerCatalogSyncMarker(catalogRevision: try XCTUnwrap(revision), modifiedSince: server.now,
                                             itemCount: library.count, albumLedgerGeneration: "base")
        server.nativeEnabled = false
        server.addAlbum("C", tracks: ["c1"])
        server.addAlbum("D", tracks: ["d1", "d2"])
        server.rescan()

        // 读到第四页断线:前三页比过了,下一轮只读剩下的三页。
        server.failingAlbumOffset = 6_000
        var lists = server.albumListRequests
        await assertNetworkFailure { _ = try await self.incremental(marker, library) }
        XCTAssertEqual(server.albumListRequests, lists + 3)
        server.failingAlbumOffset = nil
        lists = server.albumListRequests
        // 比完之后在拉专辑 D 时断线:列表和专辑 C 都留着。
        server.failingAlbumID = "D"
        await assertNetworkFailure { _ = try await self.incremental(marker, library) }
        XCTAssertEqual(server.albumListRequests, lists + 3)
        server.failingAlbumID = nil
        lists = server.albumListRequests
        let changes = try await incremental(marker, library)
        XCTAssertEqual(server.albumListRequests, lists, "the finished listing is not read again")
        XCTAssertTrue(server.getAlbumCalls.contains("D"))
        XCTAssertEqual(Set(changes.upserts.map(\.song.title)), ["Track c1", "Track d1", "Track d2"])
        XCTAssertEqual(changes.verifiedDeletedSongIDs, [])
        XCTAssertEqual(changes.marker.itemCount, library.count + 3)

        // 断在半路之后服务端又扫过:旧的进度不能用。
        server.addAlbum("E", tracks: ["e1"])
        server.rescan()
        server.failingAlbumOffset = 2_000
        await assertNetworkFailure { _ = try await self.incremental(changes.marker, library + changes.upserts.map(\.song)) }
        server.failingAlbumOffset = nil
        server.rescan()
        lists = server.albumListRequests
        let fresh = try await incremental(changes.marker, library + changes.upserts.map(\.song))
        XCTAssertEqual(server.albumListRequests, lists + 6)
        XCTAssertEqual(fresh.upserts.map(\.song.title), ["Track e1"])
    }

    private func assertNetworkFailure(line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("the interrupted check must report the lost connection", line: line)
        } catch {
            XCTAssertTrue(SourceNetworkFailurePolicy.isNetworkFailure(error), "\(error)", line: line)
        }
    }

    func testIncrementalRefusesWithoutTheCommittedLedger() async throws {
        let (library, marker) = try await walk(generation: "walk-1")
        server.rescan()
        var stale = marker
        stale.albumLedgerGeneration = "never-committed"
        do {
            _ = try await incremental(stale, library)
            XCTFail("an unknown ledger version must hand the scan to the complete walk")
        } catch let error as PagedSongCatalogError {
            XCTAssertEqual(error, .unavailable)
        }
    }

    // MARK: - 夹具

    /// 完整走查:开始前读专辑指纹,走一页歌(套专辑补全),记进账本。返回本机曲库与提交的标记。
    private func walk(generation: String) async throws -> ([Song], ServerCatalogSyncMarker) {
        let revision = try await source.stableSongCatalogRevision()
        let count = try await source.recordAlbumListing(ledger: ledger, generation: generation, committed: nil,
            serverCount: SubsonicAlbumLedgerPlanner.itemCount(fromRevision: revision))
        XCTAssertNotNil(count)
        let rows = try await walkPage()
        try ledger.recordWalk(sourceID: sourceID, generation: generation, members: rows.map {
            (songID: SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: $0.filePath) ?? "", albumID: $0.serverCatalogAlbum?.id)
        })
        let marker = ServerCatalogSyncMarker(
            catalogRevision: try XCTUnwrap(revision), modifiedSince: server.now,
            itemCount: rows.count, albumLedgerGeneration: generation
        )
        return (rows, marker)
    }

    private func walkPage() async throws -> [Song] {
        let scanID = UUID()
        try await source.beginCatalogEnrichment(scanID: scanID, revision: nil)
        let page = try await source.songCatalogPage(from: "/", offset: 0)
        let enrichment = try await source.finishCatalogEnrichment(scanID: scanID, progress: nil)
        await source.endCatalogEnrichment(scanID: scanID)
        return page.songs.map { enrichment?.applying(to: $0.song) ?? $0.song }
    }

    private func walkRows() async throws -> [String: Song] {
        Dictionary(uniqueKeysWithValues: try await walkPage().map { ($0.id, $0) })
    }

    private func incremental(_ marker: ServerCatalogSyncMarker, _ library: [Song]) async throws -> SongCatalogChanges {
        server.getAlbumCalls = []
        return try await source.songCatalogChanges(
            since: marker, knownEntries: library.map { ($0.id, $0.filePath) }, progress: nil
        )
    }

    /// 像 ScanService 那样落地:改动并进曲库,确认删除的移出,标记换成这一轮的。
    private func commit(_ changes: SongCatalogChanges, into library: [Song]) -> ([Song], ServerCatalogSyncMarker) {
        var rows = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        for scanned in changes.upserts { rows[scanned.song.id] = scanned.song }
        for id in changes.verifiedDeletedSongIDs ?? [] { rows[id] = nil }
        return (rows.values.sorted { $0.id < $1.id }, changes.marker)
    }

    private func libraryID(_ serverSongID: String, _ library: [Song]) -> String {
        library.first { SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: $0.filePath) == serverSongID }?.id ?? "?"
    }
}

/// 一台假的 Navidrome:专辑的曲目数把丢失的文件也算进去,专辑列表、`getAlbum`、`search3` 不给丢失的文件,
/// 网页端 `/api/song` 按 `updatedAt` 倒序给全部歌(含丢失的),与 0.64 实测一致。
final class FakeNavidrome: @unchecked Sendable {
    struct Track {
        var title: String
        var albumID: String
        var missing = false
        var updatedAt: Date
    }

    private let lock = NSLock()
    private var albumOrder: [String] = []
    private var albumTracks: [String: [String]] = [:]
    private var tracks: [String: Track] = [:]
    private var scanCount = 1
    private var statusRequestCount = 0
    var statusRequests: Int { lock.withLock { statusRequestCount } }
    private var scanning = false
    var isScanning: Bool {
        get { lock.withLock { scanning } }
        set { lock.withLock { scanning = newValue } }
    }
    private var clock = Date(timeIntervalSince1970: 1_780_000_000)
    private var _nativeEnabled = true
    private var _getAlbumCalls: [String] = []
    private var _albumListRequests = 0
    private var reportedMissing: String?
    private var _failingAlbumOffset: Int?
    private var _failingAlbumID: String?
    /// 读专辑列表的这一页、拉这张专辑时断线,直到清掉。
    var failingAlbumOffset: Int? {
        get { lock.withLock { _failingAlbumOffset } }
        set { lock.withLock { _failingAlbumOffset = newValue } }
    }
    var failingAlbumID: String? {
        get { lock.withLock { _failingAlbumID } }
        set { lock.withLock { _failingAlbumID = newValue } }
    }
    private var _extraAlbums = 0
    var extraAlbums: Int {
        get { lock.withLock { _extraAlbums } }
        set { lock.withLock { _extraAlbums = newValue } }
    }

    func backdate(_ id: String) { lock.withLock { tracks[id]?.updatedAt = Date(timeIntervalSince1970: 1_600_000_000) } }

    func reportMissingOnly(_ id: String) {
        lock.withLock {
            tracks[id]?.updatedAt = tick()
            reportedMissing = id
        }
    }

    /// 服务端的时钟:每次改动往前走一分钟;完整走查时取它当水位。
    var now: Date { lock.withLock { clock } }
    var albumListRequests: Int { lock.withLock { _albumListRequests } }

    var nativeEnabled: Bool {
        get { lock.withLock { _nativeEnabled } }
        set { lock.withLock { _nativeEnabled = newValue } }
    }

    var getAlbumCalls: [String] {
        get { lock.withLock { _getAlbumCalls.sorted() } }
        set { lock.withLock { _getAlbumCalls = newValue } }
    }

    func addAlbum(_ albumID: String, tracks ids: [String]) {
        lock.withLock {
            albumOrder.append(albumID)
            albumTracks[albumID] = ids
            for id in ids { tracks[id] = Track(title: "Track \(id)", albumID: albumID, updatedAt: tick()) }
        }
    }

    func removeAlbum(_ albumID: String) {
        lock.withLock {
            for id in albumTracks[albumID] ?? [] {
                tracks[id]?.missing = true
                tracks[id]?.updatedAt = tick()
            }
        }
    }

    func markMissing(_ id: String) {
        lock.withLock {
            tracks[id]?.missing = true
            tracks[id]?.updatedAt = tick()
        }
    }

    func retitle(_ id: String, to title: String) {
        lock.withLock {
            tracks[id]?.title = title
            tracks[id]?.updatedAt = tick()
        }
    }

    func rescan() { lock.withLock { scanCount += 1 } }

    func noteGetAlbum(_ id: String) { lock.withLock { _getAlbumCalls.append(id) } }

    private func tick() -> Date {
        clock = clock.addingTimeInterval(60)
        return clock
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func child(_ id: String) -> [String: Any] {
        let track = tracks[id]!
        return ["id": id, "albumId": track.albumID, "album": "Album \(track.albumID)", "title": track.title,
                "artist": "Artist", "displayArtist": "Artist", "suffix": "mp3", "duration": 200,
                "created": "2026-06-14T06:43:48.525657451+08:00", "coverArt": "mf-\(id)"]
    }

    private func albumIsPresent(_ albumID: String) -> Bool {
        (albumTracks[albumID] ?? []).contains { tracks[$0]?.missing == false }
    }

    private func album(_ albumID: String) -> [String: Any] {
        let ids = albumTracks[albumID] ?? []
        return ["id": albumID, "name": "Album \(albumID)", "artist": "Various Artists", "songCount": ids.count,
                "duration": 200 * ids.count, "coverArt": "al-\(albumID)_0bec09c84a1401f0",
                "created": "2026-06-14T06:43:48.525657451+08:00", "playCount": Int.random(in: 0...99)]
    }

    func scanStatus() -> [String: Any] {
        lock.withLock {
            statusRequestCount += 1
            let count = tracks.values.filter { !$0.missing }.count
            return ["scanStatus": ["scanning": scanning, "count": count, "lastScan": "2026-12-11T00:00:0\(scanCount % 10)Z"]]
        }
    }

    func albumList(offset: Int) -> [String: Any] {
        lock.withLock {
            let visible = albumOrder.filter(albumIsPresent)
            let end = min(offset + 2_000, _extraAlbums + visible.count)
            guard offset < end else { return ["searchResult3": ["album": []]] }
            _albumListRequests += 1
            let page: [[String: Any]] = (offset..<end).map { index in
                index < _extraAlbums ? ["id": "extra-\(index)", "name": "Album"] : album(visible[index - _extraAlbums])
            }
            return ["searchResult3": ["album": page]]
        }
    }

    func songList(offset: Int) -> [String: Any] {
        lock.withLock {
            let ids = albumOrder.flatMap { albumTracks[$0] ?? [] }.filter { tracks[$0]?.missing == false }
            return ["searchResult3": ["song": offset == 0 ? ids.map(child) : []]]
        }
    }

    func getAlbum(_ albumID: String) -> [String: Any] {
        lock.withLock {
            guard albumTracks[albumID] != nil else { return ["error": ["code": 70, "message": "Album not found"]] }
            var body = album(albumID)
            body["song"] = (albumTracks[albumID] ?? []).filter { tracks[$0]?.missing == false }.map(child)
            return ["album": body]
        }
    }

    func nativeSongs() -> [[String: Any]] {
        lock.withLock {
            tracks.sorted { $0.value.updatedAt > $1.value.updatedAt }.map { id, track in
                ["id": id, "albumId": track.albumID, "missing": track.missing || reportedMissing == id,
                 "updatedAt": Self.stamp(track.updatedAt), "libraryId": 1]
            }
        }
    }
}

final class FakeNavidromeURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: FakeNavidrome] = [:]

    static func install(_ server: FakeNavidrome, host: String) { lock.withLock { servers[host] = server } }
    static func remove(_ host: String) { _ = lock.withLock { servers.removeValue(forKey: host) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let server = Self.lock.withLock({ Self.servers[host] }) else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
        switch url.lastPathComponent {
        case "login":
            guard server.nativeEnabled else { return respond(status: 404, raw: Data("not found".utf8)) }
            respond(json: ["id": "u1", "username": "qa", "isAdmin": true, "token": "token"])
        case "song":
            guard server.nativeEnabled else { return respond(status: 404, raw: Data("not found".utf8)) }
            let start = Int(value("_start") ?? "0") ?? 0
            let end = Int(value("_end") ?? "0") ?? 0
            let rows = server.nativeSongs()
            respond(json: Array(rows[min(start, rows.count)..<min(end, rows.count)]))
        case "ping.view": subsonic(["type": "navidrome", "openSubsonic": true])
        case "getMusicFolders.view": subsonic(["musicFolders": ["musicFolder": [["id": 1, "name": "Music"]]]])
        case "getScanStatus.view": subsonic(server.scanStatus())
        case "search3.view":
            if value("songCount") == "0" {
                let offset = Int(value("albumOffset") ?? "0") ?? 0
                guard server.failingAlbumOffset != offset else { return loseConnection() }
                subsonic(server.albumList(offset: offset))
            } else {
                subsonic(server.songList(offset: Int(value("songOffset") ?? "0") ?? 0))
            }
        case "getAlbum.view":
            let id = value("id") ?? ""
            guard server.failingAlbumID != id else { return loseConnection() }
            server.noteGetAlbum(id)
            subsonic(server.getAlbum(id))
        default: subsonic(["error": ["code": 70, "message": "Unsupported fixture"]])
        }
    }

    private func loseConnection() {
        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
    }

    private func subsonic(_ body: [String: Any]) {
        var body = body
        body["status"] = body["error"] == nil ? "ok" : "failed"
        respond(json: ["subsonic-response": body])
    }

    private func respond(json: Any) {
        respond(status: 200, raw: try! JSONSerialization.data(withJSONObject: json))
    }

    private func respond(status: Int, raw: Data) {
        guard let url = request.url else { return }
        let headers = ["Content-Type": status == 200 ? "application/json" : "text/plain"]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: raw)
        client?.urlProtocolDidFinishLoading(self)
    }
}
