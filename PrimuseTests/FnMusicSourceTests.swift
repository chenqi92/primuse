import AVFoundation
import CryptoKit
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class FnMusicSourceTests: XCTestCase {
    func testArtworkFetchDoesNotReuseLegacyThumbnailForFullCover() async throws {
        let source = makeSource()
        let host = await source.sourceID
        let reference = "fnmusic-cover/artwork-fixture"
        let legacy = try await source.imageURL(for: reference)
        defer { if let legacy, legacy.isFileURL { try? FileManager.default.removeItem(at: legacy) } }
        for purpose in [ArtworkFetchPurpose.thumbnail, .fullResolution, .fullResolution] {
            let data = try await source.fetchArtworkData(for: reference, maximumBytes: 1024, purpose: purpose)
            XCTAssertNotNil(data)
        }
        XCTAssertEqual(FnMusicSourceURLProtocol.pageSizes(path: "/static/cover", host: host), [640, 480, 1536, 1536])
        await source.disconnect()
    }

    func testCatalogAndAlbumPagingReadAllRowsWithLargePagesAndLegacyFallback() async throws {
        for (count, serverPageSize, reauthenticate) in [(2_001, 2_000, false), (121, 50, false), (121, 50, true)] {
            let source = makeSource()
            let host = await source.sourceID
            FnMusicSourceURLProtocol.setCatalog(count: count, maximumPageSize: serverPageSize, host: host,
                                                rejectSecondPageOnce: reauthenticate)
            var scanned: [ConnectorScannedSong] = []
            for try await item in try await source.scanSongs(from: "/") { scanned.append(item) }
            XCTAssertEqual(scanned.count, count)
            XCTAssertEqual(Set(scanned.map { $0.song.id }).count, count)
            XCTAssertEqual(scanned.last?.song.title, "Song \(count - 1)")
            XCTAssertEqual(scanned.last?.song.albumArtistName, "Album artist \(count - 1)")
            let drift = await source.takeCatalogDriftObservation()
            XCTAssertEqual(drift, reauthenticate)
            let expected = serverPageSize == 2_000 ? [2_000, 2_000] : [2_000, 50, 50]
            XCTAssertEqual(FnMusicSourceURLProtocol.pageSizes(path: "/track/list", host: host), reauthenticate ? expected + [50] : expected)
            XCTAssertEqual(FnMusicSourceURLProtocol.pageSizes(path: "/album/list", host: host), expected)
            await source.disconnect()
        }
    }

    func testWholeImageTracksAcrossPagesKeepTheirOwnTitlesAndOriginalFilename() async throws {
        let source = makeSource()
        let host = await source.sourceID
        FnMusicSourceURLProtocol.setCatalog(count: 51, maximumPageSize: 50, host: host)
        let image = ["duration": 3_358_000, "path": "/音乐/夜航 24K.wav"] as [String: Any]
        for (index, ordinal, length) in [(0, 3, 1_158_000), (49, 1, 1_000_000), (50, 2, 1_200_000)] {
            FnMusicSourceURLProtocol.setCatalogRow([
                "guid": "movement-\(ordinal)", "title": "夜航第\(ordinal)乐章",
                "album": ["guid": "album-0", "name": "夜航"], "trackNo": ordinal,
                "isCue": true, "duration": length, "audioSpec": image
            ], at: index, host: host)
        }
        var movements: [ConnectorScannedSong] = []
        for try await item in try await source.scanSongs(from: "/") where item.song.isCueTrack {
            movements.append(item)
        }
        XCTAssertEqual(movements.map(\.song.title), ["夜航第1乐章", "夜航第2乐章", "夜航第3乐章"])
        XCTAssertEqual(movements.map(\.song.cueStartTime), [0, 1_000, 2_200])
        XCTAssertEqual(movements.map(\.song.cueEndTime), [1_000, 2_200, 3_358])
        XCTAssertEqual(Set(movements.map(\.song.id)).count, 3)
        for item in movements {
            let indexedFile = try XCTUnwrap(item.providerHierarchyItems.last)
            XCTAssertEqual(indexedFile.displayName, "夜航 24K.wav")
            XCTAssertEqual(item.song.serverFilePath, "/音乐/夜航 24K.wav")
            XCTAssertEqual(indexedFile.path, item.song.filePath)
        }
        await source.disconnect()
    }

    func testSingleCatalogCueRowRecoversOtherMovementsFromAlbumDetails() async throws {
        let source = makeSource()
        let host = await source.sourceID
        let image: [String: Any] = ["duration": 120_000, "path": "/disc/image.wav"]
        func movement(_ number: Int, path: String? = nil) -> [String: Any] {
            ["guid": "movement-\(number)", "title": "Movement \(number)", "duration": 60_000,
             "isCue": true, "trackNo": number, "album": ["guid": "album-0", "name": "Album"],
             "audioSpec": path.map { ["path": $0, "duration": 60_000] } ?? image]
        }
        FnMusicSourceURLProtocol.setCatalog(count: 1, maximumPageSize: 2_000, host: host)
        var onlyListedMovement = movement(2)
        onlyListedMovement["startTime"] = 60
        FnMusicSourceURLProtocol.setCatalogRow(onlyListedMovement, at: 0, host: host)
        FnMusicSourceURLProtocol.setAlbumTracks([movement(3, path: "/other/image.wav"), movement(2), movement(1)], host: host)
        var songs: [Song] = []
        for try await item in try await source.scanSongs(from: "/") { songs.append(item.song) }
        XCTAssertEqual(songs.map(\.title), ["Movement 1", "Movement 2"])
        XCTAssertEqual(songs.map(\.cueStartTime), [0, 60])
        XCTAssertEqual(songs.map(\.cueEndTime), [60, 120])
        await source.disconnect()
    }

    func testInteractiveDiagnosticsPublishStepsAndContinueAfterFailedRoute() async {
        let source = diagnosticSource(type: .fnMusic)
        let local = InteractiveDiagnosticConnector(sourceID: source.id)
        let remote = InteractiveDiagnosticConnector(sourceID: source.id, failsConnect: true)
        let vendor = InteractiveDiagnosticConnector(sourceID: source.id)
        var projectedSources: [MusicSource] = []
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: {
            projectedSources.append($0)
            if $0.host == "192.168.1.8" { return local }
            return $0.host == "nas.example.com" ? remote : vendor
        })
        var snapshots: [SourceDiagnosticProgress] = []
        let report = await manager.diagnoseAllConnections(source: source, endpointProbe: { _ in }) {
            snapshots.append($0)
        }
        XCTAssertEqual(projectedSources.map(\.host), ["192.168.1.8", "nas.example.com", "mynas"])
        XCTAssertEqual(projectedSources.map(\.effectiveFnMusicConnectionMode), [.address, .address, .fnConnect])
        XCTAssertEqual(report.connections.map(\.isAvailable), [true, false, true])
        XCTAssertEqual(report.summaryStatus, .warning)
        XCTAssertEqual(report.checks.filter { $0.status == .failed }.count, 1)
        XCTAssertEqual(report.checks.filter { $0.status == .skipped }.count, 1)
        XCTAssertEqual(snapshots.last?.completedChecks, snapshots.last?.totalChecks)
        XCTAssertTrue(snapshots.contains { $0.checks.contains { $0.status == .passed }
            && $0.checks.last?.status == .running && $0.completedChecks < $0.totalChecks })
        for running in snapshots.flatMap(\.checks).filter({ $0.status == .running }) {
            XCTAssertTrue(report.checks.contains { $0.id == running.id && $0.status != .running })
        }
        let reads = await vendor.readPaths
        XCTAssertEqual(reads, ["/"])
    }

    func testInteractiveDiagnosticsProbeEveryDirectoryAfterAReadFailure() async {
        var source = MusicSource(id: UUID().uuidString, name: "Folders", type: .webdav,
                                 host: "nas.example.com", authType: .none)
        source.extraConfig = MusicSource.encodeScannedDirectories(
            ["/first", "/blocked", "/last", "/fourth"], into: nil, type: source.type
        )
        let connector = InteractiveDiagnosticConnector(sourceID: source.id, failedPath: "/blocked")
        let manager = SourceManager(sourcesProvider: { [] }, connectorFactory: { _ in connector })
        let report = await manager.diagnoseAllConnections(source: source, endpointProbe: { _ in }) { _ in }
        let paths = await connector.readPaths
        XCTAssertEqual(paths, source.scannedDirectories)
        XCTAssertEqual(report.summaryStatus, .failed)
        XCTAssertEqual(report.connections.map(\.isAvailable), [false])
    }

    func testInteractiveDiagnosticsSkipUnreachableRouteAndStillTestVendor() async {
        let source = diagnosticSource(type: .synologyAudioStation)
        var hosts: [String?] = []
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: {
            hosts.append($0.host)
            return InteractiveDiagnosticConnector(sourceID: $0.id)
        })
        let report = await manager.diagnoseAllConnections(source: source, endpointProbe: { _ in
            throw URLError(.timedOut)
        }) { _ in }
        XCTAssertEqual(hosts, ["mynas"])
        XCTAssertEqual(report.connections.map(\.isAvailable), [false, false, true])
        XCTAssertEqual(report.checks.filter { $0.status == .skipped }.count, 4)
        XCTAssertEqual(report.summaryStatus, .warning)
    }

    func testInteractiveDiagnosticsCancellationDoesNotStartNextRoute() async throws {
        let source = diagnosticSource(type: .fnMusic)
        let connector = InteractiveDiagnosticConnector(sourceID: source.id, waitsForCancellation: true)
        var created = 0
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            created += 1
            return connector
        })
        let task = Task {
            await manager.diagnoseAllConnections(source: source, endpointProbe: { _ in }) { _ in }
        }
        for _ in 0..<200 {
            if await connector.connectCount > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        let report = await task.value
        XCTAssertTrue(report.wasCancelled)
        XCTAssertEqual(report.summaryStatus, .warning)
        XCTAssertEqual(created, 1)
        XCTAssertFalse(report.checks.contains { $0.status == .running || $0.status == .failed })
        for _ in 0..<200 {
            if await connector.disconnectCount > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let disconnects = await connector.disconnectCount
        XCTAssertEqual(disconnects, 1)
    }

    func testInteractiveDiagnosticsLeaveCachedPlaybackConnectorAlive() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Playback", type: .webdav,
                                 host: "nas.example.com", authType: .none)
        var created: [InteractiveDiagnosticConnector] = []
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: {
            let connector = InteractiveDiagnosticConnector(sourceID: $0.id)
            created.append(connector)
            return connector
        })
        let cached = manager.connector(for: source)
        _ = await manager.diagnoseAllConnections(source: source, endpointProbe: { _ in }) { _ in }
        XCTAssertEqual(created.count, 2)
        XCTAssertTrue((manager.connector(for: source) as AnyObject) === (cached as AnyObject))
        for _ in 0..<200 {
            if await created[1].disconnectCount > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let cachedDisconnects = await created[0].disconnectCount
        let diagnosticDisconnects = await created[1].disconnectCount
        XCTAssertEqual(cachedDisconnects, 0)
        XCTAssertEqual(diagnosticDisconnects, 1)
    }

    private func diagnosticSource(type: MusicSourceType) -> MusicSource {
        MusicSource(id: UUID().uuidString, name: "Diagnostic", type: type,
                    connectionConfiguration: SourceConnectionConfiguration(
                        localEndpoint: SourceConnectionEndpoint(host: "192.168.1.8", port: 443, useSsl: true),
                        publicEndpoint: SourceConnectionEndpoint(host: "nas.example.com", port: 443, useSsl: true),
                        remoteAccessMode: .vendor, vendorIdentifier: "mynas"
                    ), authType: .none)
    }

    func testLateLoginCancellationKeepsEstablishedSession() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        FnMusicSourceURLProtocol.register(host: host, loginDelay: 0, discoveryDelay: 0)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FnMusicSourceURLProtocol.self]
        let api = FnMusicAPI(sourceID: host, host: host, port: 5667, useSSL: true,
                             basePath: nil, connectionMode: .address, accessCode: nil,
                             session: URLSession(configuration: configuration))
        try await api.login(username: "qa", password: "test")
        await api.cancelPendingLogin()
        let loggedIn = await api.isLoggedIn
        XCTAssertTrue(loggedIn)
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: host), 1)
    }

    func testCancelledFNLoginWaiterDoesNotCancelAnotherSourceOrSharedLogin() async throws {
        let source = makeSource(loginDelay: 0.5)
        let first = Task { try await source.connect() }
        let second = Task { try await source.connect() }
        try await Task.sleep(for: .milliseconds(100))
        first.cancel()
        do { try await first.value; XCTFail("Cancelled waiter should return") } catch is CancellationError {}
        let otherSource = makeSource()
        try await otherSource.connect()
        try await second.value
        let sourceID = await source.sourceID
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 1)
    }

    func testFNLoginDeadlineReleasesWaitingPlaybackAndCanRetry() async throws {
        let source = makeSource(loginDelay: 5, loginTimeout: 0.1)
        let start = Date()
        do { try await source.connect(); XCTFail("Expected bounded login timeout") }
        catch { XCTAssertTrue(error is FnMusicSource.LoginTimeoutError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let sourceID = await source.sourceID
        FnMusicSourceURLProtocol.setLoginDelay(0, host: sourceID)
        try await source.connect()
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 2)
    }

    func testDisconnectCancelsFNDiscoveryAndNextGenerationCanConnect() async throws {
        let source = makeSource(connectionMode: .fnConnect, discoveryDelay: 5)
        let pending = Task { try await source.connect() }
        try await Task.sleep(for: .milliseconds(100))
        await source.disconnect()
        do { try await pending.value; XCTFail("Retired discovery must be cancelled") }
        catch { XCTAssertTrue(OperationCancellationPolicy.isCancellation(error)) }
        let sourceID = await source.sourceID
        FnMusicSourceURLProtocol.setDiscoveryDelay(0, host: sourceID)
        try await source.connect()
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 1)
    }

    func testFNDiagnosticAllowsLoginBeyondTheGenericFifteenSecondBudget() async throws {
        let connector = makeSource(loginDelay: 16)
        let sourceID = await connector.sourceID
        XCTAssertTrue(KeychainService.setPassword("test", for: sourceID))
        defer { _ = KeychainService.deletePassword(for: sourceID) }
        let source = MusicSource(id: sourceID, name: "FN diagnostic", type: .fnMusic,
                                 host: sourceID, username: "qa")
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let report = await manager.diagnose(source: source)
        XCTAssertEqual(report.summaryStatus, .passed)
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 1)
    }

    func testLibraryIdentityEncodingPreservesExistingIDs() {
        for input in ["", "Artist:Album", "林小测:某首歌", "a\u{0}b", String(repeating: "音乐", count: 500)] {
            let expected = SHA256.hash(data: Data(input.utf8)).prefix(16)
                .map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(MusicLibrary.hashID(input), expected)
        }
    }

    func testInterruptedAtomicScanPublishesWalkedRowsAndRemovesNothing() async throws {
        let fixture = try makeScanFixture(count: 250, failAfterPage: true)
        let old = Song(id: "old", title: "Old", fileFormat: .flac,
                       filePath: "/old.flac", sourceID: fixture.source.id)
        fixture.library.addSongs([old], affectedSourceIDs: [fixture.source.id])
        await fixture.library.waitForPendingIndex()
        fixture.library.ensurePlaylist(id: "saved", name: "Saved")
        fixture.library.replacePlaylistSongs(playlistID: "saved", songIDs: [old.id])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: "saved"), [old.id])
        let baseline = fixture.library.songs
        var inspectedIDs: Set<String> = []
        fixture.scan.metadataInspectionHandler = { inspectedIDs.formUnion($0) }
        XCTAssertTrue(fixture.start())
        let deadline = Date().addingTimeInterval(10)
        while await !fixture.connector.isWaiting, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let reachedPage = await fixture.connector.isWaiting
        XCTAssertTrue(reachedPage)
        // Let the main-actor consumer drain the first page while the producer
        // remains blocked.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(inspectedIDs.count, 250)
        // 整库源边走边发: 走完的行在整轮结束前就已经进资料库,
        // 7 万首的服务器不再整轮扫完之前都是空库。
        let published = fixture.library.songs
        XCTAssertGreaterThan(published.count, baseline.count)
        XCTAssertTrue(published.contains(where: { $0.id == old.id }))
        await fixture.connector.release()
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertNotNil(fixture.scan.scanStates[fixture.source.id]?.failureMessage)
        // 中途失败仍然不做删除对账: 既有歌与歌单成员一首都不能少。
        XCTAssertGreaterThanOrEqual(fixture.library.songs.count, published.count)
        XCTAssertTrue(fixture.library.songs.contains(where: { $0.id == old.id }))
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: "saved"), [old.id])
    }

    func testFnMusicCommitOnlyProcessesChangedRowsInLargeCatalog() {
        let existing = (0..<20_000).map { index in
            Song(id: "track-\(index)", title: "Track \(index)", fileFormat: .flac,
                 filePath: "/fnmusic/tracks/\(index).flac", sourceID: "fn")
        }
        var candidate = existing
        candidate[7].title = "Retagged"
        let added = Song(id: "added", title: "New song", fileFormat: .flac,
                         filePath: "/fnmusic/tracks/added.flac", sourceID: "fn")
        candidate.append(added)
        var live = existing
        live[9].lyricsFileName = "newly-read.lrc"
        let plan = ScanService.fnMusicCatalogCommitPlan(
            existing: live, candidate: candidate, changedSongIDs: ["track-7", "added"],
            authoritativeSongIDs: nil, pruneMissingSongs: true
        )
        XCTAssertEqual(plan.songs.map(\.id), ["track-7", "added"])
        XCTAssertEqual(plan.enrichmentSongs.map(\.id), ["track-7", "added"])
        XCTAssertEqual(plan.authoritativeSongIDs.count, 20_001)
        XCTAssertFalse(plan.hasRemovals)
    }

    func testFnMusicCommitKeepsAlreadyPublishedChangesForEnrichment() {
        let song = Song(id: "new", title: "New song", fileFormat: .flac,
                        filePath: "/fnmusic/tracks/new.flac", sourceID: "fn")
        let plan = ScanService.fnMusicCatalogCommitPlan(
            existing: [song], candidate: [song], changedSongIDs: [song.id],
            authoritativeSongIDs: nil, pruneMissingSongs: true
        )
        XCTAssertTrue(plan.songs.isEmpty)
        XCTAssertEqual(plan.enrichmentSongs, [song])
        XCTAssertEqual(plan.authoritativeSongIDs, [song.id])
        XCTAssertFalse(plan.hasRemovals)
    }

    func testFnMusicCommitHonorsDeletionConfirmationAndCatalogDrift() {
        let song = Song(id: "missing", title: "Missing", fileFormat: .flac,
                        filePath: "/fnmusic/tracks/missing.flac", sourceID: "fn")
        for (authoritativeIDs, prune, removes) in [
            (Set<String>?.none, true, true),
            (Set([song.id]), true, false),
            (Set<String>?.none, false, false),
        ] {
            let plan = ScanService.fnMusicCatalogCommitPlan(
                existing: [song], candidate: [], changedSongIDs: [],
                authoritativeSongIDs: authoritativeIDs, pruneMissingSongs: prune
            )
            XCTAssertEqual(plan.hasRemovals, removes)
            XCTAssertTrue(plan.songs.isEmpty)
            XCTAssertTrue(plan.enrichmentSongs.isEmpty)
        }
    }

    func testFnMusicRescanAppliesAddUpdateAndRemovalWithoutDroppingUnchangedRows() async throws {
        let fixture = try makeScanFixture(count: 100, failAfterPage: false)
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        let unchanged = try XCTUnwrap(fixture.library.storedSong(id: "track-50"))

        await fixture.connector.setCatalog(count: 101, omitted: [2], titles: [1: "Retagged"])
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()

        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.failureMessage)
        XCTAssertEqual(fixture.library.songs.count, 100)
        XCTAssertEqual(fixture.store.source(id: fixture.source.id)?.songCount, 100)
        XCTAssertEqual(fixture.library.storedSong(id: "track-1")?.title, "Retagged")
        XCTAssertNotNil(fixture.library.storedSong(id: "track-100"))
        XCTAssertNil(fixture.library.storedSong(id: "track-2"))
        XCTAssertEqual(fixture.library.storedSong(id: unchanged.id), unchanged)
    }

    func testFnMusicDriftingRescanKeepsMissingSongs() async throws {
        let fixture = try makeScanFixture(count: 100, failAfterPage: false)
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.connector.setCatalog(count: 101, omitted: [2], drift: true)
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()

        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.failureMessage)
        XCTAssertEqual(fixture.library.songs.count, 101)
        XCTAssertNotNil(fixture.library.storedSong(id: "track-2"))
        XCTAssertNotNil(fixture.library.storedSong(id: "track-100"))
    }

    func testFnMusicMassDisappearanceStillWaitsForConfirmation() async throws {
        for lostSyncState in [false, true] {
            let fixture = try makeScanFixture(count: 100, failAfterPage: false)
            XCTAssertTrue(fixture.start())
            await fixture.scan.waitForActiveScansToComplete()
            await fixture.library.waitForPendingIndex()
            let next = lostSyncState ? try makeScanFixture(count: 1, failAfterPage: false, source: fixture.source) : fixture
            await next.connector.setCatalog(count: 1)
            for expected in [100, 100, 1] {
                XCTAssertTrue(next.start(using: fixture))
                await next.scan.waitForActiveScansToComplete()
                await fixture.library.waitForPendingIndex()
                XCTAssertNil(next.scan.scanStates[fixture.source.id]?.failureMessage)
                XCTAssertEqual(fixture.library.songs.count, expected, "lostSyncState=\(lostSyncState)")
                XCTAssertEqual(fixture.store.source(id: fixture.source.id)?.songCount, expected)
            }
        }
    }

    func testUnchangedFnMusicRescanDoesNotInvalidateLibrary() async throws {
        let fixture = try makeScanFixture(count: 500, failAfterPage: false)
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.failureMessage)
        XCTAssertEqual(fixture.library.songs.count, 500)
        let baseline = fixture.library.songs
        let generation = fixture.library.songMutationGenerationForMaintenance
        let searchRevision = fixture.library.searchRevision
        let spotlightRevision = fixture.library.spotlightIndexRevision
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.failureMessage)
        XCTAssertEqual(fixture.library.songs, baseline)
        XCTAssertEqual(fixture.library.songMutationGenerationForMaintenance, generation)
        XCTAssertEqual(fixture.library.searchRevision, searchRevision)
        XCTAssertEqual(fixture.library.spotlightIndexRevision, spotlightRevision)
    }

    /// 整源重扫只认曲库走查: 仅歌单的行不在走查里也留着、不算进源的歌曲数; 走查列出来的回到歌曲列表。
    func testFnMusicRescanKeepsPlaylistOnlySongsAndReturnsWalkedOnesToTheCatalog() async throws {
        let fixture = try makeScanFixture(count: 3, failAfterPage: false)
        let sourceID = fixture.source.id
        defer { CollectionOnlySongStore.shared.replace([], forSourceID: sourceID) }
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        let online = Song(id: "online", title: "在线歌曲", fileFormat: .mp3,
                          filePath: "/fnmusic/tracks/online.mp3", sourceID: sourceID)
        fixture.library.admitCollectionOnlySongs([online], sourceID: sourceID, indexMaintenance: .immediate)
        fixture.library.ensurePlaylist(id: "saved", name: "Saved")
        fixture.library.replacePlaylistSongs(playlistID: "saved", songIDs: [online.id])
        CollectionOnlySongStore.shared.replace([online.id, "track-1"], forSourceID: sourceID)
        fixture.library.refreshContentClassification()
        await fixture.library.waitForPendingIndex()
        XCTAssertFalse(fixture.library.musicSongs.contains { $0.id == "track-1" })

        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        XCTAssertNil(fixture.scan.scanStates[sourceID]?.failureMessage)
        XCTAssertNotNil(fixture.library.storedSong(id: online.id))
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: "saved"), [online.id])
        XCTAssertEqual(CollectionOnlySongStore.shared.songIDs(forSourceID: sourceID), [online.id])
        XCTAssertEqual(fixture.store.source(id: sourceID)?.songCount, 3)
        XCTAssertFalse(fixture.library.musicSongs.contains { $0.id == online.id })
        XCTAssertTrue(fixture.library.musicSongs.contains { $0.id == "track-1" })
    }

    func testDeferredForegroundResumeWaitsForBackoffAndStartsOnlyOnce() async throws {
        let resumeAfter = Date(timeIntervalSince1970: ceil(Date().timeIntervalSince1970) + 1)
        let fixture = try makeScanFixture(count: 1, failAfterPage: false, resumeAfter: resumeAfter)
        defer { fixture.scan.cancelAllActiveScans() }
        fixture.resume()
        fixture.resume()
        try await Task.sleep(for: .milliseconds(100))
        let initialCount = await fixture.connector.scanCount
        XCTAssertEqual(initialCount, 0)
        let deadline = resumeAfter.addingTimeInterval(5)
        while fixture.library.songs.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(fixture.library.songs.count, 1)
        let finalCount = await fixture.connector.scanCount
        XCTAssertEqual(finalCount, 1)
    }

    func testSceneTransitionCancelsDeferredForegroundResume() async throws {
        let resumeAfter = Date(timeIntervalSince1970: ceil(Date().timeIntervalSince1970) + 1)
        let fixture = try makeScanFixture(count: 1, failAfterPage: false, resumeAfter: resumeAfter)
        fixture.resume()
        fixture.scan.cancelAllActiveScans()
        try await Task.sleep(for: .seconds(max(0, resumeAfter.timeIntervalSinceNow) + 1.3))
        let scanCount = await fixture.connector.scanCount
        XCTAssertEqual(scanCount, 0)
        XCTAssertTrue(fixture.scan.scanStates[fixture.source.id]?.canResume == true)
        XCTAssertTrue(fixture.library.songs.isEmpty)
    }

    func testExplicitScanBypassesAutomaticResumeBackoff() async throws {
        let fixture = try makeScanFixture(
            count: 1, failAfterPage: false, resumeAfter: Date().addingTimeInterval(300)
        )
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start())
        let deadline = Date().addingTimeInterval(5)
        while fixture.library.songs.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(fixture.library.songs.count, 1)
    }

    func testDeferredResumeKeepsManagedLocalImportIndependentOfNetwork() throws {
        let key = "local_import_source_id"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let sourceID = UUID().uuidString
        UserDefaults.standard.set(sourceID, forKey: key)
        let source = MusicSource(
            id: sourceID, name: "Local fixture", type: .local,
            basePath: LocalImportService.musicDirectory.path
        )
        let now = Date(timeIntervalSince1970: 10_000)
        let resumeAfter = now.addingTimeInterval(300)
        let fixture = try makeScanFixture(
            count: 0, failAfterPage: false, source: source, resumeAfter: resumeAfter
        )
        XCTAssertTrue(LocalImportService.isManagedSource(source))
        XCTAssertEqual(fixture.scan.nextAutomaticResumeDate(at: now, sourceStore: fixture.store), resumeAfter)
        XCTAssertNil(fixture.scan.nextAutomaticResumeDate(
            at: now, sourceStore: fixture.store, networkSourcesOnly: true
        ))
        let network = try makeScanFixture(count: 0, failAfterPage: false, resumeAfter: resumeAfter)
        XCTAssertEqual(network.scan.nextAutomaticResumeDate(
            at: now, sourceStore: network.store, networkSourcesOnly: true
        ), resumeAfter)
        network.store.updateLocal(network.source.id) { $0.isEnabled = false }
        XCTAssertNil(network.scan.nextAutomaticResumeDate(at: now, sourceStore: network.store))
    }

    /// A referenced folder is reconciled on every launch. An unchanged folder
    /// must not commit the catalogue again — that is whole-library work on the
    /// main actor and a fresh enrichment pass over every song — while an added
    /// or removed file still does.
    func testUnchangedLocalFolderRescanSkipsCatalogueCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalRescan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let music = root.appendingPathComponent("music", isDirectory: true)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        for name in ["a.flac", "b.flac"] {
            try Data(repeating: 1, count: 4_096).write(to: music.appendingPathComponent(name))
        }
        let source = MusicSource(
            id: UUID().uuidString, name: "Folder", type: .local, basePath: music.path, authType: .none,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
        )
        let connector = LocalFileSource(sourceID: source.id, basePath: music)
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        let scan = ScanService(fileManager: FnMusicScanFileManager(root: root), connectorProvider: { _ in connector },
                               diagnosticProvider: { source, _ in
            SourceDiagnosticReport(source: source, startedAt: Date(), checks: [])
        })
        let manager = SourceManager(sourcesProvider: { [source] })
        var completions: [SourceScanLifecycleCompletion] = []
        scan.successfulSourceScanHandler = { _, completion in completions.append(completion) }
        func rescan() async {
            XCTAssertTrue(scan.scanSource(source, sourceManager: manager, library: library, sourceStore: store))
            await scan.waitForActiveScansToComplete()
            await library.waitForPendingIndex()
        }

        await rescan()
        XCTAssertEqual(Set(library.songs.map(\.filePath)), ["/a.flac", "/b.flac"])
        await rescan()
        XCTAssertEqual(completions, [.committedSnapshot, .committedNoChanges])

        try Data(repeating: 2, count: 4_096).write(to: music.appendingPathComponent("c.flac"))
        await rescan()
        XCTAssertEqual(completions.last, .committedSnapshot)
        XCTAssertEqual(Set(library.songs.map(\.filePath)), ["/a.flac", "/b.flac", "/c.flac"])

        try FileManager.default.removeItem(at: music.appendingPathComponent("a.flac"))
        await rescan()
        XCTAssertEqual(completions.last, .committedSnapshot)
        XCTAssertEqual(Set(library.songs.map(\.filePath)), ["/b.flac", "/c.flac"])
        XCTAssertEqual(store.source(id: source.id)?.songCount, 2)
    }

    func testEmptyAppleMusicLocalScanRemovesOnlyItsLegacyRows() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Local Music", type: .appleMusicLibrary)
        let fixture = try makeScanFixture(count: 0, failAfterPage: false, source: source)
        let removed = Song(id: "managed-download", title: "Old download", duration: 60,
                           fileFormat: .m4a, filePath: "persistent-id", sourceID: source.id)
        let cloud = Song(id: "cloud-song", title: "Cloud song", duration: 60,
                         fileFormat: .m4a, filePath: "i.cloud", sourceID: AppleMusicLibraryIdentity.sourceID)
        fixture.library.addSongs([removed, cloud], affectedSourceIDs: [source.id, cloud.sourceID])
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        XCTAssertNil(fixture.scan.scanStates[source.id]?.failureMessage)
        XCTAssertEqual(fixture.library.songs.map(\.id), [cloud.id])
    }

    func testWebDAVCleanupDeletesFilesAndRetainsPermissionFailuresAcrossRescanAndReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DuplicateCleanup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var source = MusicSource(id: UUID().uuidString, name: "WebDAV fixture", type: .webdav)
        source.extraConfig = MusicSource.encodeScannedDirectories(["/"], into: nil, type: source.type)
        let fixture = try makeScanFixture(count: 3, failAfterPage: false, source: source, root: root)
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        let songs = fixture.library.songs.sorted { $0.id < $1.id }
        XCTAssertEqual(songs.count, 3)
        let connector = try DuplicateDeletionFixtureConnector(sourceID: source.id, root: root.appendingPathComponent("audio"), paths: songs.map(\.filePath))
        await connector.setDeniedPaths([songs[1].filePath])
        let savedSource = source
        let manager = SourceManager(sourcesProvider: { [savedSource] }, connectorFactory: { _ in connector })
        let cleanup = DuplicateCleanupService(library: fixture.library, sourceManager: manager, sourcesStore: fixture.store)
        try await XCTUnwrap(cleanup.cleanup(Array(songs.dropFirst()))).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: connector.fileURL(songs[2].filePath).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: connector.fileURL(songs[1].filePath).path))
        XCTAssertEqual(Set(fixture.library.songs.map(\.id)), [songs[0].id, songs[1].id])
        XCTAssertEqual(fixture.store.source(id: source.id)?.songCount, 2)
        XCTAssertEqual(cleanup.lastCompletedCount, 1)
        XCTAssertEqual(cleanup.lastSourceFailures.first?.reasons, [.permissionDenied])
        XCTAssertEqual(cleanup.completionRevision, 1)

        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertEqual(Set(fixture.library.songs.map(\.id)), [songs[0].id, songs[1].id])
        try await fixture.library.persistNowAndWait().get()
        let reloaded = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        await reloaded.waitForPendingIndex()
        XCTAssertEqual(Set(reloaded.songs.map(\.id)), [songs[0].id, songs[1].id])
        await connector.setDeniedPaths([])
        try await XCTUnwrap(cleanup.retryFailedSource(source.id)).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: connector.fileURL(songs[1].filePath).path))
        XCTAssertEqual(fixture.library.songs.map(\.id), [songs[0].id])
        XCTAssertTrue(cleanup.lastSourceFailures.isEmpty)
    }

    func testDuplicateCleanupContinuesOtherSourcesAndRetriesOnlyTheFailedSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MixedDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = [MusicSource(id: UUID().uuidString, name: "Denied", type: .webdav),
                       MusicSource(id: UUID().uuidString, name: "Writable", type: .local),
                       MusicSource(id: UUID().uuidString, name: "Also denied", type: .smb)]
        let songs = sources.enumerated().map { i, source in
            Song(id: "song-\(i)", title: "Song \(i)", fileFormat: .flac, filePath: "/song.flac", sourceID: source.id)
        }
        let connectors = try sources.enumerated().map { i, source in
            try DuplicateDeletionFixtureConnector(sourceID: source.id, root: root.appendingPathComponent("source-\(i)"), paths: ["/song.flac"])
        }
        await connectors[0].setDeniedPaths(["/song.flac"])
        await connectors[2].setDeniedPaths(["/song.flac"])
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        for source in sources { store.add(source) }
        library.addSongs(songs, affectedSourceIDs: Set(sources.map(\.id)))
        await library.waitForPendingIndex()
        let manager = SourceManager(sourcesProvider: { sources }, connectorFactory: { source in connectors[sources.firstIndex { $0.id == source.id }!] })
        let cleaner = DuplicateCleanupService(library: library, sourceManager: manager, sourcesStore: store)
        try await XCTUnwrap(cleaner.cleanup(songs)).value
        XCTAssertEqual(Set(library.songs.map(\.id)), [songs[0].id, songs[2].id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: connectors[1].fileURL("/song.flac").path))
        XCTAssertEqual(cleaner.lastSourceFailures.count, 2)
        await connectors[0].setDeniedPaths([])
        try await XCTUnwrap(cleaner.retryFailedSource(sources[0].id)).value
        XCTAssertEqual(library.songs.map(\.id), [songs[2].id])
        XCTAssertEqual(cleaner.lastSourceFailures.map(\.id), [sources[2].id])
        let writableAttempts = await connectors[1].attempts(for: "/song.flac")
        let otherFailedAttempts = await connectors[2].attempts(for: "/song.flac")
        XCTAssertEqual(writableAttempts, 1)
        XCTAssertEqual(otherFailedAttempts, 1)
    }

    func testReadOnlyDuplicateRemovalPersistsWithoutDeletingSourceOrReturningOnScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ReadOnlyDuplicates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let catalogue = MusicSource(id: UUID().uuidString, name: "Catalogue", type: .subsonic)
        let writable = MusicSource(id: UUID().uuidString, name: "Files", type: .fnMusic)
        let sources = [catalogue, writable]
        let songs = ["纸船夜航", "灯塔-LIVE"].enumerated().flatMap { index, title in
            sources.enumerated().map { sourceIndex, source in
                Song(id: "\(index)-\(sourceIndex)", title: title, artistName: "Fixture Artist", duration: 240,
                     fileFormat: sourceIndex == 0 ? .m4a : .flac,
                     filePath: "/track-\(index).\(sourceIndex == 0 ? "m4a" : "flac")", sourceID: source.id,
                     fileSize: Int64((sourceIndex + 1) * 1_000))
            }
        }
        let directory = root.appendingPathComponent("library")
        let library = MusicLibrary(storageDirectory: directory)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        for source in sources { store.add(source) }
        library.addSongs(songs, affectedSourceIDs: Set(sources.map(\.id)))
        await library.waitForPendingIndex()
        let connector = try DuplicateDeletionFixtureConnector(
            sourceID: catalogue.id, root: root.appendingPathComponent("audio"), paths: []
        )
        let manager = SourceManager(sourcesProvider: { sources }, connectorFactory: { _ in
            XCTFail("Device-local duplicate removal must never contact the source")
            return connector
        })
        let cleaner = DuplicateCleanupService(library: library, sourceManager: manager, sourcesStore: store)

        let hidden = songs.filter { $0.sourceID == catalogue.id }
        let retainedIDs = Set(songs.filter { $0.sourceID == writable.id }.map(\.id))
        for song in hidden {
            let removed = try await cleaner.removeCopyFromThisDevice(song)
            XCTAssertEqual(removed, 1)
            XCTAssertNil(library.song(id: song.id))
            XCTAssertEqual(library.songForSynchronization(id: song.id)?.id, song.id)
        }
        XCTAssertEqual(cleaner.deviceLocalRemovalRevision, 2)
        XCTAssertEqual(cleaner.lastCompletedCount, 0, "Hiding must not claim to delete source files")
        XCTAssertEqual(store.source(id: catalogue.id)?.songCount, 0)
        XCTAssertEqual(Set(library.locallyRemovedEntries().map(\.reason)), [.sourceDoesNotSupportDeletion])

        library.addSongs(songs, affectedSourceIDs: Set(sources.map(\.id)))
        await library.waitForPendingIndex()
        XCTAssertEqual(Set(library.songs.map(\.id)), retainedIDs)
        try await library.persistNowAndWait().get()
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.waitForPendingIndex()
        XCTAssertEqual(Set(reopened.songs.map(\.id)), retainedIDs)
        XCTAssertEqual(Set(reopened.locallyRemovedEntries().map(\.id)), Set(hidden.map(\.id)))
    }

    func testStaleDuplicateRemovalCannotHideTheLastRemainingCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StaleDuplicate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "Catalogue", type: .subsonic)
        let songs = ["first", "second"].map {
            Song(id: $0, title: "Fixture Song", artistName: "Fixture Artist", duration: 180,
                 fileFormat: .flac, filePath: "/\($0).flac", sourceID: source.id)
        }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        library.addSongs(songs, affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        let cleaner = DuplicateCleanupService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [source] }), sourcesStore: store
        )
        let first = try await cleaner.removeCopyFromThisDevice(songs[0])
        let second = try await cleaner.removeCopyFromThisDevice(songs[1])
        let again = try await cleaner.removeCopyFromThisDevice(songs[0])
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 0)
        XCTAssertEqual(again, 0)
        XCTAssertEqual(library.songs.map(\.id), [songs[1].id])
        XCTAssertFalse(library.isExcludedOnThisDevice(songs[1]))
    }

    func testManualDuplicateFileDeletionRechecksRemainingCopiesBeforeWriting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ManualDuplicate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "Files", type: .webdav)
        let songs = ["first", "second"].map {
            Song(id: $0, title: "Fixture Song", artistName: "Fixture Artist", duration: 180,
                 fileFormat: .flac, filePath: "/\($0).flac", sourceID: source.id)
        }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        library.addSongs(songs, affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        let connector = try DuplicateDeletionFixtureConnector(
            sourceID: source.id, root: root.appendingPathComponent("audio"), paths: songs.map(\.filePath)
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let cleaner = DuplicateCleanupService(library: library, sourceManager: manager, sourcesStore: store)

        let cleanupTask = await cleaner.cleanupCopies([songs[0]])
        try await XCTUnwrap(cleanupTask).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: connector.fileURL(songs[0].filePath).path))
        XCTAssertEqual(library.songs.map(\.id), [songs[1].id])
        let stale = await cleaner.cleanupCopies(songs)
        XCTAssertNil(stale, "An old confirmation must not delete the only remaining file")
        XCTAssertEqual(try Data(contentsOf: connector.fileURL(songs[1].filePath)), Data([1, 2, 3]))
        let attempts = await connector.attempts(for: songs[1].filePath)
        XCTAssertEqual(attempts, 0)
    }

    func testDuplicateCleanupRetainsInaccessibleNFSExportAndContinuesWritableSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NFSDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let nfs = MusicSource(id: UUID().uuidString, name: "NFS", type: .nfs)
        let local = MusicSource(id: UUID().uuidString, name: "Writable", type: .local)
        let path = NFSSelectionPathCodec.makeSelectionPath(exportPath: "/original", relativePath: "/song.flac")
        let songs = [Song(id: "nfs-song", title: "NFS song", fileFormat: .flac, filePath: path, sourceID: nfs.id),
                     Song(id: "local-song", title: "Local song", fileFormat: .flac, filePath: "/song.flac", sourceID: local.id)]
        let nfsConnector = try DuplicateDeletionFixtureConnector(sourceID: nfs.id, root: root.appendingPathComponent("nfs"), paths: [path])
        let localConnector = try DuplicateDeletionFixtureConnector(sourceID: local.id, root: root.appendingPathComponent("local"), paths: [songs[1].filePath])
        await nfsConnector.setNFSExportConstraint("/replacement")
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(nfs)
        store.add(local)
        library.addSongs(songs, affectedSourceIDs: [nfs.id, local.id])
        await library.waitForPendingIndex()
        let manager = SourceManager(sourcesProvider: { [nfs, local] }, connectorFactory: {
            $0.id == nfs.id ? nfsConnector : localConnector
        })
        let cleaner = DuplicateCleanupService(library: library, sourceManager: manager, sourcesStore: store)

        try await XCTUnwrap(cleaner.cleanup(songs)).value

        XCTAssertEqual(library.songs.map(\.id), [songs[0].id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: nfsConnector.fileURL(path).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localConnector.fileURL(songs[1].filePath).path))
        XCTAssertEqual(cleaner.lastCompletedCount, 1)
        XCTAssertEqual(cleaner.lastSourceFailures.first?.reasons, [.unavailable])
        await nfsConnector.setNFSExportConstraint("/original")
        try await XCTUnwrap(cleaner.retryFailedSource(nfs.id)).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: nfsConnector.fileURL(path).path))
        XCTAssertTrue(library.songs.isEmpty)
        XCTAssertTrue(cleaner.lastSourceFailures.isEmpty)
    }

    func testBatchPartialDeletionConfirmsEachAudioResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BatchDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "Batch", type: .baiduPan)
        let songs = ["first", "denied"].map { Song(id: $0, title: $0, fileFormat: .flac, filePath: "/\($0).flac", sourceID: source.id) }
        let connector = try DuplicateDeletionFixtureConnector(sourceID: source.id, root: root, paths: songs.map(\.filePath), batchSize: 2)
        await connector.setDeniedPaths([songs[1].filePath])
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let outcomes = await manager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: [], onProgress: { _ in })
        XCTAssertEqual(outcomes.map { $0.result.shouldRemoveLibraryRecord }, [true, false])
        XCTAssertEqual(outcomes[0].result.audioStatus, .alreadyMissing)
        XCTAssertEqual(outcomes[1].result.failedPaths.first?.reason, .permissionDenied)
    }

    func testLocalDeletionPermissionErrorNeverRemovesLibraryRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PermissionDeletion-\(UUID().uuidString)")
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let file = locked.appendingPathComponent("song.flac")
        try Data([1, 2, 3]).write(to: file)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let source = MusicSource(id: UUID().uuidString, name: "Local", type: .local, basePath: root.path)
        let song = Song(id: "locked", title: "Locked", fileFormat: .flac, filePath: "/locked/song.flac", sourceID: source.id)
        let manager = SourceManager(sourcesProvider: { [source] })
        let result = await manager.deleteSourceFiles(for: song, deleteSidecars: false)
        XCTAssertFalse(result.shouldRemoveLibraryRecord)
        XCTAssertEqual(result.failedPaths.first?.reason, .permissionDenied)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3]))
    }

    func testDuplicateCleanupKeepsSidecarsStillUsedByFailedCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SidecarDeletion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "Share", type: .webdav)
        let kept = Song(id: "denied", title: "Song", fileFormat: .mp3, filePath: "/song.mp3", sourceID: source.id)
        let removed = Song(id: "removed", title: "Song", fileFormat: .flac, filePath: "/song.flac", sourceID: source.id)
        let connector = try DuplicateDeletionFixtureConnector(sourceID: source.id, root: root.appendingPathComponent("files"), paths: [kept.filePath, removed.filePath, "/song.lrc"])
        await connector.setDeniedPaths([kept.filePath])
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        library.addSongs([kept, removed], affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let cleaner = DuplicateCleanupService(library: library, sourceManager: manager, sourcesStore: store)
        try await XCTUnwrap(cleaner.cleanup([kept, removed])).value
        XCTAssertEqual(library.songs.map(\.id), [kept.id])
        XCTAssertEqual(try Data(contentsOf: connector.fileURL("/song.lrc")), Data([1, 2, 3]))
        let sidecarAttempts = await connector.attempts(for: "/song.lrc")
        XCTAssertEqual(sidecarAttempts, 0)
    }

    /// 115 这类按条目 ID 寻址的网盘,歌曲路径就是 ID,按名字猜出来的 `<ID>.lrc` 不可能存在;
    /// 以前每首还要白发十几次限频请求,去重清理的库记录一直等不到删除(PM-TR0559)。
    func testSidecarCleanupSkipsSourcesAddressedByItemID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpaqueSidecar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "115", type: .pan115)
        let song = Song(id: "removed", title: "Song", fileFormat: .flac, filePath: "pickcode123", sourceID: source.id)
        let connector = try DuplicateDeletionFixtureConnector(sourceID: source.id, root: root.appendingPathComponent("files"), paths: [song.filePath])
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        XCTAssertFalse(SourceManager.guessesSidecarPaths(for: source))
        XCTAssertTrue(SourceManager.guessesSidecarPaths(for: MusicSource(id: "share", name: "Share", type: .webdav)))
        await manager.deleteSidecars(for: [song], retaining: [])
        let lyricsAttempts = await connector.attempts(for: "pickcode123.lrc")
        let coverAttempts = await connector.attempts(for: "pickcode123-cover.jpg")
        XCTAssertEqual(lyricsAttempts, 0)
        XCTAssertEqual(coverAttempts, 0)
    }

    func testDeletionMissingDetectionRejectsAmbiguousProviderMessages() {
        XCTAssertFalse(SourceManager.isMissingFileError(SourceError.connectionFailed("Account not found or access denied")))
        XCTAssertFalse(SourceManager.isMissingFileError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertTrue(SourceManager.isMissingFileError(SourceError.fileNotFound("/song.flac")))
        XCTAssertTrue(SourceManager.isMissingFileError(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
        XCTAssertEqual(SourceFileDeletionFailureReason.classify(SourceError.authenticationFailed), .authenticationRequired)
        XCTAssertEqual(SourceFileDeletionFailureReason.classify(NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS))), .readOnly)
    }

    func testLocalReauthorizationPreservesRootMappingAndRejectsAnotherDisk() {
        XCTAssertEqual(LocalBookmarkStore.reauthorizationIndices(originalPaths: ["/Volumes/First", "/Volumes/Second"], selectedPaths: ["/Volumes/Second"]), [1])
        XCTAssertEqual(LocalBookmarkStore.reauthorizationIndices(originalPaths: ["/Volumes/First", "/Volumes/Second"], selectedPaths: ["/Volumes/Second", "/Volumes/First"]), [1, 0])
        XCTAssertNil(LocalBookmarkStore.reauthorizationIndices(originalPaths: ["/Volumes/First"], selectedPaths: ["/Volumes/Other"]))
        XCTAssertNil(LocalBookmarkStore.reauthorizationIndices(originalPaths: ["/Volumes/First"], selectedPaths: ["/Volumes/First", "/Volumes/First"]))
    }

    private struct ScanFixture {
        let source: MusicSource
        let connector: FnMusicScanFixtureConnector
        let scan: ScanService
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager
        @MainActor func start(using prior: ScanFixture? = nil) -> Bool {
            let input = prior ?? self
            return scan.scanSource(source, sourceManager: input.manager, library: input.library, sourceStore: input.store)
        }
        @MainActor func resume() {
            scan.resumePendingScans(sourceManager: manager, library: library, sourceStore: store, scraperService: nil)
        }
    }

    private func makeScanFixture(
        count: Int, failAfterPage: Bool, source: MusicSource? = nil, resumeAfter: Date? = nil, root: URL? = nil
    ) throws -> ScanFixture {
        let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("FnMusicScan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = source ?? MusicSource(id: UUID().uuidString, name: "Scan fixture", type: .fnMusic)
        let connector = FnMusicScanFixtureConnector(sourceID: source.id, count: count, failAfterPage: failAfterPage)
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        if let resumeAfter {
            let directory = root.appendingPathComponent("Primuse")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(
                existing: nil, directories: ["/"], mode: .automatic,
                scopeFingerprint: ScanService.scopeFingerprint(for: source, directories: ["/"])
            )
            checkpoint.automaticResumeAfter = resumeAfter
            try ScanCheckpointFileStore.writeSnapshot([source.id: checkpoint], to: directory.appendingPathComponent("scan-checkpoints.json"))
        }
        let scan = ScanService(fileManager: FnMusicScanFileManager(root: root), connectorProvider: { _ in connector },
                               diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) })
        return ScanFixture(source: source, connector: connector, scan: scan, library: library, store: store,
                           manager: SourceManager(sourcesProvider: { [] }))
    }

    /// 同一个源的播放、写回、诊断等实例共用一次登录（飞牛同一设备号只认最后一次登录）；
    /// 退役其中一个不会把别人还在用的会话注销掉，最后一个断开时才注销。
    func testFNConnectorsForOneSourceShareOneSessionAndOnlyTheLastLogsOut() async throws {
        let playback = makeSource()
        let sourceID = await playback.sourceID
        let writeback = makeSource(sharingSourceID: sourceID)
        try await playback.connect()
        try await writeback.connect()
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 1)

        await writeback.disconnect()
        XCTAssertEqual(FnMusicSourceURLProtocol.logoutCount(host: sourceID), 0)
        let snapshot = try await playback.fetchServerPlaylists()
        XCTAssertEqual(snapshot.playlists.map(\.id), ["playlist"])
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 1)

        await playback.disconnect()
        XCTAssertEqual(FnMusicSourceURLProtocol.logoutCount(host: sourceID), 1)
    }

    /// 被服务端拒绝后只重新登录一次，另一个实例随后改用新的 token，不再各自登录互相挤掉。
    func testRejectedSharedFNSessionIsRenewedOnceForAllConnectors() async throws {
        let playback = makeSource()
        let sourceID = await playback.sourceID
        let library = makeSource(sharingSourceID: sourceID)
        try await library.connect()
        let data = try await playback.fetchRange(path: "/fnmusic/tracks/song.flac", offset: 0, length: 2)
        XCTAssertEqual(data, Data([1, 2]))
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 2)
        let range = try await library.fetchRange(path: "/fnmusic/tracks/song.flac", offset: 0, length: 2)
        XCTAssertEqual(range, Data([1, 2]))
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 2)
    }

    func testMissingMediaStopsDecoderProbesAndPreservesResourceError() async throws {
        let source = makeSource()
        let sourceID = await source.sourceID
        FnMusicSourceURLProtocol.setMissingMedia(host: sourceID)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let song = Song(id: "missing-media", title: "Missing media", fileFormat: .m4a,
                        filePath: "/fnmusic/tracks/missing.m4a", sourceID: sourceID)
        let input = try XCTUnwrap(CloudPlaybackSource.makeInputSource(
            song: song, totalLength: 1_048_576, connector: source,
            cacheURL: directory.appendingPathComponent("missing.m4a"),
            streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
            prefetchAhead: 0, allowsTrailingFill: false
        ) as? CloudInputSourceObjC)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        do {
            for try await _ in NativeAudioDecoder().decode(from: input, outputFormat: format) {
                XCTFail("Missing media must not produce audio")
            }
            XCTFail("Expected missing-resource error")
        } catch {
            XCTAssertTrue(SourceManager.isMissingFileError(error), "Unexpected error: \(error)")
        }
        XCTAssertEqual(FnMusicSourceURLProtocol.streamRequestCount(host: sourceID), 1)
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 1)
        await source.disconnect()
    }

    func testMissingMediaIsNotRetriedOrTreatedAsSourceOutage() {
        let failure = SourceError.fileNotFound("missing")
        let kind = AutomaticOfflineFailureClassifier.classify(failure)
        XCTAssertFalse(kind.allowsBatchRetry)
        XCTAssertFalse(kind.requiresSourceCooldown)
        XCTAssertNil(OfflineRangeDownloadRetry.delay(after: failure, failedAttempts: 1))
        XCTAssertEqual(OfflineBatchFailureCategory.classify(failure, kind: kind, deviceIsOffline: false), .other)
    }

    func testSparseCacheWritesOnlyMissingIntervals() {
        let mb: Int64 = 1_048_576
        let missing = CloudPlaybackSource.uncachedWriteRanges(
            requested: 0..<(8 * mb), cachedRanges: [0..<mb, (7 * mb)..<(9 * mb)]
        )
        XCTAssertEqual(missing, [mb..<(7 * mb)])
        XCTAssertEqual(missing.reduce(0) { $0 + $1.count }, 6 * Int(mb))
        XCTAssertEqual(CloudPlaybackSource.uncachedWriteRanges(
            requested: mb..<(2 * mb), cachedRanges: [0..<(3 * mb)]
        ), [])
        XCTAssertEqual(CloudPlaybackSource.uncachedWriteRanges(
            requested: 0..<20, cachedRanges: [12..<15, 3..<8, 6..<10]
        ), [0..<3, 10..<12, 15..<20])
    }

    func testRangeRefreshesBusinessAuthenticationFailure() async throws {
        let source = makeSource()
        let data = try await source.fetchRange(path: "/fnmusic/tracks/song.flac", offset: 0, length: 2)
        XCTAssertEqual(data, Data([1, 2]))
        let sourceID = await source.sourceID
        XCTAssertEqual(FnMusicSourceURLProtocol.loginCount(host: sourceID), 2)
    }

    func testPlaylistAndFavoriteConnectorsUseAuthenticatedLibraryEndpoints() async throws {
        let source = makeSource()
        let delivered = DeliveredServerPlaylists()
        let snapshot = try await source.fetchServerPlaylists { await delivered.append($0) }
        XCTAssertEqual(snapshot.playlists.map(\.id), ["playlist"])
        XCTAssertEqual(snapshot.playlists.first?.trackIDs, ["song"])
        XCTAssertTrue(snapshot.failedPlaylistIDs.isEmpty)
        let deliveredIDs = await delivered.ids
        XCTAssertEqual(deliveredIDs, ["playlist"])
        let added = try await source.setServerFavorite(itemID: "song", isFavorite: true)
        XCTAssertEqual(added.itemIDs, ["song"])
        let removed = try await source.setServerFavorite(itemID: "song", isFavorite: false)
        XCTAssertTrue(removed.itemIDs.isEmpty)
    }

    /// 删歌走网页端「文件夹」页的删除：只发这一首、不带目录、连文件一起删；按名字猜的 sidecar 不发请求。
    func testTrackDeletionSendsOneTrackAndSkipsGuessedSidecars() async throws {
        let source = makeSource()
        let sourceID = await source.sourceID
        FnMusicSourceURLProtocol.setTrackDeletion(folderView: true, role: "admin", host: sourceID)

        try await source.deleteFile(at: FnMusicAPIProtocol.trackPath(guid: "song", fileExtension: "flac"))
        let bodies = FnMusicSourceURLProtocol.trackDeletionBodies(host: sourceID)
        XCTAssertEqual(bodies.count, 1)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(bodies.first)) as? [String: Any])
        XCTAssertEqual(payload["trackGUIDs"] as? [String], ["song"])
        XCTAssertEqual((payload["folderPaths"] as? [String])?.isEmpty, true)
        XCTAssertEqual(payload["isPermanent"] as? Bool, true)

        for sidecar in ["/fnmusic/tracks/song.lrc", "/fnmusic/tracks/song-cover.jpg"] {
            do {
                try await source.deleteFile(at: sidecar)
                XCTFail("sidecar \(sidecar) must not reach the server")
            } catch {
                XCTAssertTrue(SourceManager.isMissingFileError(error))
            }
        }
        XCTAssertEqual(FnMusicSourceURLProtocol.trackDeletionBodies(host: sourceID).count, 1)
    }

    /// 非管理员、没有「文件夹」页的旧版本：删之前就拒绝，请求不发出去，失败原因能走「仅从本设备移除」。
    func testTrackDeletionIsRefusedBeforeSendingWhenTheServerWouldRefuse() async throws {
        let cases: [(folderView: Bool, role: String, expected: MusicServerDeletionError, reason: SourceFileDeletionFailureReason)] = [
            (true, "member", .notPermitted(.fnMusic), .permissionDenied),
            (false, "admin", .unsupportedServer(.fnMusic), .readOnly),
        ]
        for testCase in cases {
            let source = makeSource()
            let sourceID = await source.sourceID
            FnMusicSourceURLProtocol.setTrackDeletion(folderView: testCase.folderView, role: testCase.role, host: sourceID)
            do {
                try await source.deleteFile(at: FnMusicAPIProtocol.trackPath(guid: "song", fileExtension: "flac"))
                XCTFail("deletion should be refused")
            } catch {
                XCTAssertEqual(error as? MusicServerDeletionError, testCase.expected)
                XCTAssertEqual(SourceFileDeletionFailureReason.classify(error), testCase.reason)
                XCTAssertTrue(SongLocalRemovalPolicy.canResolveLocally(failureReasons: [testCase.reason]))
                XCTAssertFalse(SourceManager.isMissingFileError(error))
            }
            XCTAssertTrue(FnMusicSourceURLProtocol.trackDeletionBodies(host: sourceID).isEmpty)
        }
    }

    /// 服务端回业务错误（比如曲目不存在）不当成「已经不在了」：行留着，下次同步自然对上。
    func testTrackDeletionBusinessErrorKeepsTheRow() async throws {
        let source = makeSource()
        let sourceID = await source.sourceID
        FnMusicSourceURLProtocol.setTrackDeletion(folderView: true, role: "admin", code: 100005, host: sourceID)
        do {
            try await source.deleteFile(at: FnMusicAPIProtocol.trackPath(guid: "song", fileExtension: "flac"))
            XCTFail("a refused deletion must throw")
        } catch {
            XCTAssertFalse(SourceManager.isMissingFileError(error))
            XCTAssertFalse(SourceFileDeletionPolicy.shouldRemoveLibraryRecord(after: .failed))
        }
        XCTAssertEqual(FnMusicSourceURLProtocol.trackDeletionBodies(host: sourceID).count, 1)
    }

    /// 加歌只发还没在歌单里的,歌单与曲目 GUID 原样放进正文,加完按回读的明细确认。
    func testAppendToPlaylistPostsOnlyMissingTracksAndConfirmsByReadBack() async throws {
        let source = makeSource()
        let playlist = try await source.appendToServerPlaylist(
            id: "playlist",
            itemIDs: ["song", "song-2", "song-3", "song-2"]
        )
        XCTAssertEqual(playlist.trackIDs, ["song", "song-2", "song-3"])
        XCTAssertEqual(playlist.name, "Playlist")
        let sourceID = await source.sourceID
        let bodies = FnMusicSourceURLProtocol.addTrackBodies(host: sourceID)
        XCTAssertEqual(bodies.count, 1)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(bodies.first)) as? [String: Any])
        XCTAssertEqual(payload["guid"] as? String, "playlist")
        XCTAssertEqual(payload["trackGUIDs"] as? [String], ["song-2", "song-3"])

        // 全都已在歌单里就不再写。
        _ = try await source.appendToServerPlaylist(id: "playlist", itemIDs: ["song-3"])
        XCTAssertEqual(FnMusicSourceURLProtocol.addTrackBodies(host: sourceID).count, 1)
    }

    func testMirrorPreservesFailedDetailsAndPrunesOnlyDeletedPlaylistsFromTheSameSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FnMusicMirror-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: root)
        let source = MusicSource(id: "fn", name: "Feiniu", type: .fnMusic)
        library.addSongs([
            Song(id: "one", title: "One", fileFormat: .flac, filePath: "/fnmusic/tracks/one.flac", sourceID: source.id),
            Song(id: "two", title: "Two", fileFormat: .flac, filePath: "/fnmusic/tracks/two.flac", sourceID: source.id),
        ], affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        func id(_ name: String, sourceID: String = "fn") -> String {
            ServerPlaylistIdentity.playlistID(sourceID: sourceID, serverPlaylistID: name)
        }
        for playlistID in [id("failed"), id("deleted"), id("other", sourceID: "elsewhere")] {
            library.ensurePlaylist(id: playlistID, name: playlistID)
            library.replaceMirrorPlaylistSongs(playlistID: playlistID, songIDs: ["one"], coverArtPath: nil)
        }
        let result = ServerPlaylistMirror.apply(snapshot: ServerPlaylistSnapshot(playlists: [
            ServerPlaylist(id: "new", name: "New", trackIDs: ["two", "one", "two"], reportedTrackCount: 3),
            ServerPlaylist(id: "empty", name: "Empty", trackIDs: [], reportedTrackCount: 0),
            ServerPlaylist(id: "partial", name: "Partial", trackIDs: ["one"], reportedTrackCount: 4),
        ], failedPlaylistIDs: ["failed"]), source: source, library: library)
        XCTAssertEqual(result.syncedPlaylistCount, 3)
        XCTAssertEqual(library.songs(forPlaylist: id("new")).map(\.id), ["two", "one"])
        XCTAssertEqual(library.songs(forPlaylist: id("partial")).map(\.id), ["one"])
        XCTAssertEqual(library.songs(forPlaylist: id("failed")).map(\.id), ["one"])
        XCTAssertNotNil(library.playlist(id: id("empty")))
        XCTAssertNil(library.playlist(id: id("deleted")))
        XCTAssertNotNil(library.playlist(id: id("other", sourceID: "elsewhere")))
    }

    func testFeiniuRemoteDeletionThenNewPlaylistsSurvivesResyncAndReload() async throws {
        try await withPlaylistSyncFixture { library, source, manager, host in
            let first = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(first.syncedPlaylistCount, 1)
            let oldID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "playlist")
            XCTAssertNotNil(library.playlist(id: oldID))

            FnMusicSourceURLProtocol.setPlaylists([], host: host)
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertNil(library.playlist(id: oldID))
            XCTAssertTrue(library.hiddenMirrorPlaylists.isEmpty)

            FnMusicSourceURLProtocol.setPlaylists([
                ["guid": "new", "name": "New playlist", "trackCount": 1],
                ["guid": "same-name", "name": "Playlist", "trackCount": 1],
            ], host: host)
            let refreshed = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(refreshed.syncedPlaylistCount, 2)
            XCTAssertEqual(refreshed.unresolvedPlaylistCount, 0)
            XCTAssertEqual(FnMusicSourceURLProtocol.playlistRequestCount(host: host), 3)
            for remoteID in ["new", "same-name"] {
                let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: remoteID)
                XCTAssertTrue(library.playlists.contains { $0.id == id })
                XCTAssertEqual(library.songs(forPlaylist: id).map(\.id), ["song"])
            }
            XCTAssertTrue(library.hiddenMirrorPlaylists.isEmpty)
        }
    }

    func testFeiniuDeletedPlaylistDetailDoesNotBlockNewPlaylist() async throws {
        try await withPlaylistSyncFixture { library, source, manager, host in
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            FnMusicSourceURLProtocol.setPlaylists([
                ["guid": "playlist", "name": "Playlist", "trackCount": 1],
                ["guid": "new", "name": "New playlist", "trackCount": 1],
            ], deletedIDs: ["playlist"], host: host)

            let refreshed = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(refreshed.syncedPlaylistCount, 1)
            let newID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "new")
            XCTAssertTrue(library.playlists.contains { $0.id == newID })
            XCTAssertEqual(library.songs(forPlaylist: newID).map(\.id), ["song"])

            FnMusicSourceURLProtocol.setPlaylists([
                ["guid": "new", "name": "New playlist", "trackCount": 1],
            ], host: host)
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            let oldID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "playlist")
            XCTAssertNil(library.playlist(id: oldID))
            XCTAssertTrue(library.playlists.contains { $0.id == newID })
        }
    }

    func testFeiniuMalformedIndexKeepsExistingMirrorsAndImportsHealthyUnicodePlaylist() async throws {
        try await withPlaylistSyncFixture { library, source, manager, host in
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            let oldID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "playlist")
            let remoteID = " new/../+%2F?x=1&y=2#\u{200D} "
            let name = "\u{3055}\u{304F}\u{3089} 🎧 / Cafe\u{301} & Live"
            let newID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: remoteID)
            let healthy: [String: Any] = ["guid": remoteID, "name": name, "trackCount": 1]
            let malformed: [String: Any] = ["guid": NSNull(), "name": "Unusable identity"]
            FnMusicSourceURLProtocol.setPlaylists([malformed, healthy], host: host)
            let partial = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(partial.syncedPlaylistCount, 1)
            XCTAssertEqual(library.songs(forPlaylist: newID).map(\.id), ["song"])
            XCTAssertEqual(library.playlist(id: newID)?.name.utf8.map { $0 }, name.utf8.map { $0 })
            XCTAssertNotNil(library.playlist(id: oldID), "无法识别的索引条目不能作为删除已有歌单的依据")

            FnMusicSourceURLProtocol.setPlaylists([malformed], host: host)
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertNotNil(library.playlist(id: oldID))
            XCTAssertNotNil(library.playlist(id: newID))

            FnMusicSourceURLProtocol.setPlaylists([healthy], host: host)
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertNil(library.playlist(id: oldID), "完整索引恢复后仍须正常清理服务端已删除的歌单")
            XCTAssertNotNil(library.playlist(id: newID))
        }
    }

    func testFeiniuBlankPlaylistNamesRetainExistingNameOrUseLocalizedFallback() async throws {
        try await withPlaylistSyncFixture { library, source, manager, host in
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            let existingID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "playlist")
            let previousName = try XCTUnwrap(library.playlist(id: existingID)?.name)
            let newID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "blank")
            FnMusicSourceURLProtocol.setPlaylists([
                ["guid": "playlist", "name": NSNull(), "trackCount": 1],
                ["guid": "blank", "name": " \n　", "trackCount": 1],
            ], host: host)
            let refreshed = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(refreshed.syncedPlaylistCount, 2)
            XCTAssertEqual(library.playlist(id: existingID)?.name, previousName)
            XCTAssertEqual(library.playlist(id: newID)?.name, String(localized: "library_folder_apple_music_unnamed_playlist"))
            XCTAssertEqual(library.songs(forPlaylist: newID).map(\.id), ["song"])

            FnMusicSourceURLProtocol.setPlaylists([
                ["guid": "playlist", "name": "Restored title", "trackCount": 1],
                ["guid": "blank", "name": "Now named", "trackCount": 1],
            ], host: host)
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(library.playlist(id: existingID)?.name, "Restored title")
            XCTAssertEqual(library.playlist(id: newID)?.name, "Now named")
        }
    }

    func testFeiniuUnmatchedPlaylistsSyncMetadataAndPopulateAfterCatalogRefresh() async throws {
        try await withPlaylistSyncFixture(includeCatalogSong: false) { library, source, manager, host in
            library.addSongs((0..<20).map {
                Song(id: "local-\($0)", title: "Local \($0)", fileFormat: .flac,
                     filePath: "/fnmusic/tracks/local-\($0).flac", sourceID: source.id)
            })
            await library.waitForPendingIndex()
            let names = ["每日推荐 10-20", "αβ叫唤<通常盤>", "..."]
            FnMusicSourceURLProtocol.setPlaylists(names.enumerated().map { index, name in
                ["guid": "playlist-\(index)", "name": name, "coverId": "cover-\(index)", "trackCount": 1]
            }, host: host)
            let ids = names.indices.map {
                ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "playlist-\($0)")
            }

            let unresolved = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(unresolved.syncedPlaylistCount, names.count)
            XCTAssertEqual(unresolved.unresolvedPlaylistCount, names.count)
            XCTAssertEqual(unresolved.matchedTrackCount, 0)
            XCTAssertEqual(Set(library.playlists.map(\.id)), Set(ids))
            for index in names.indices {
                let playlist = try XCTUnwrap(library.playlist(id: ids[index]))
                XCTAssertEqual(playlist.name, names[index])
                XCTAssertEqual(playlist.coverArtPath, FnMusicAPIProtocol.coverReference(coverID: "cover-\(index)", revision: nil))
                XCTAssertTrue(playlist.hasDedicatedCoverArt)
                XCTAssertEqual(library.pendingEntryCount(forPlaylist: ids[index]), 1)
                XCTAssertTrue(library.songs(forPlaylist: ids[index]).isEmpty)
            }
            guard case .success = await library.persistNowAndWait() else {
                return XCTFail("Unresolved playlist metadata failed to persist")
            }
            library.reloadFromDisk(preferExternalSnapshot: false)
            XCTAssertEqual(Set(library.playlists.map(\.id)), Set(ids))
            for index in names.indices {
                XCTAssertEqual(library.playlist(id: ids[index])?.name, names[index])
                XCTAssertEqual(library.playlist(id: ids[index])?.coverArtPath, FnMusicAPIProtocol.coverReference(coverID: "cover-\(index)", revision: nil))
                XCTAssertEqual(library.pendingEntryCount(forPlaylist: ids[index]), 1)
            }

            library.addSongs([Song(id: "song", title: "Song", fileFormat: .flac,
                                   filePath: "/fnmusic/tracks/song.flac", sourceID: source.id)])
            await library.waitForPendingIndex()
            let matched = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(matched.syncedPlaylistCount, names.count)
            XCTAssertEqual(matched.unresolvedPlaylistCount, 0)
            XCTAssertEqual(matched.matchedTrackCount, names.count)
            XCTAssertEqual(Set(library.playlists.map(\.id)), Set(ids))
            for id in ids {
                XCTAssertEqual(library.rawSongIDs(forPlaylist: id), ["song"])
            }
        }
    }

    func testFeiniuMissingTracksKeepTheirOrderAndResolveAfterImportWithoutResync() async throws {
        try await withPlaylistSyncFixture { library, source, manager, host in
            let rows: [[String: Any]] = [
                ["guid": "missing", "title": "某首歌", "artists": [["name": "原唱"]],
                 "album": ["name": "专辑"], "duration": 180000],
                ["guid": "song", "title": "Song"],
                ["guid": "live", "title": "某首歌 (Live)", "artists": ["原唱"], "duration": 210000],
            ]
            FnMusicSourceURLProtocol.setPlaylistTracks(rows, playlistID: "playlist", host: host)
            let fetched = try await manager.fetchServerPlaylists(for: source)
            let snapshot = try XCTUnwrap(fetched)
            let serverPlaylist = try XCTUnwrap(snapshot.playlists.first)
            let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "playlist")
            ServerPlaylistMirror.ProgressiveApplier(source: source, library: library).apply(serverPlaylist)
            let originalIDs = library.rawSongIDs(forPlaylist: id)
            XCTAssertEqual(originalIDs.count, 3)
            XCTAssertEqual(originalIDs[1], "song")
            XCTAssertEqual(library.entries(forPlaylist: id).map(\.id), originalIDs)
            XCTAssertEqual(library.songs(forPlaylist: id).map(\.id), ["song"], "灰色条目不进入播放列表")
            let pending = try XCTUnwrap(library.pendingEntry(id: originalIDs[0]))
            XCTAssertEqual(pending.title, "某首歌")
            XCTAssertEqual(pending.artists, ["原唱"])
            XCTAssertEqual(pending.album, "专辑")
            XCTAssertEqual(pending.duration, 180)
            XCTAssertEqual(pending.serverSourceID, source.id)
            XCTAssertEqual(pending.externalID, "missing")

            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: id), originalIDs, "渐进和最终同步使用稳定占位 ID")
            guard case .success = await library.persistNowAndWait() else { return XCTFail("Persist failed") }
            library.reloadFromDisk(preferExternalSnapshot: false)
            let restored = try XCTUnwrap(library.pendingEntry(id: originalIDs[0]))
            XCTAssertEqual(restored.title, pending.title)
            XCTAssertEqual(restored.artists, pending.artists)
            XCTAssertEqual(restored.album, pending.album)
            XCTAssertEqual(restored.duration, pending.duration)
            XCTAssertEqual(restored.serverSourceID, pending.serverSourceID)
            XCTAssertEqual(restored.externalID, pending.externalID)
            XCTAssertEqual(library.entries(forPlaylist: id).map(\.id), originalIDs)

            library.addSongs([
                Song(id: "imported", title: "Retagged", artistName: "原唱", fileFormat: .flac,
                     filePath: "/fnmusic/tracks/missing.flac", sourceID: source.id),
                Song(id: "live-imported", title: "Live", fileFormat: .flac,
                     filePath: "/fnmusic/tracks/live.flac", sourceID: source.id),
            ], affectedSourceIDs: [source.id], notifyRemovals: false, pruneMissingSongs: false)
            await library.waitForPendingIndex()
            for _ in 0..<120 {
                if library.pendingEntryCount(forPlaylist: id) == 0 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(library.rawSongIDs(forPlaylist: id), ["imported", "song", "live-imported"])
            XCTAssertEqual(library.songs(forPlaylist: id).map(\.id), ["imported", "song", "live-imported"])
            XCTAssertNil(library.pendingEntry(id: originalIDs[0]))
        }
    }

    /// 飞牛音乐扩展把在线歌曲以官方曲目的形态放进歌单、曲库走查里没有: 按 guid 建成仅歌单的歌,
    /// 能播、不进歌曲列表; 歌单不再列出、也没被喜欢或排在播放队列里时移出曲库。
    func testFeiniuPlaylistOnlyTracksPlayFromThePlaylistAndLeaveWithIt() async throws {
        try await withPlaylistSyncFixture { library, source, manager, host in
            defer { CollectionOnlySongStore.shared.replace([], forSourceID: source.id) }
            let online = "0123456789abcdef0123456789abcdef"
            FnMusicSourceURLProtocol.setPlaylistTracks([Self.pluginTrackRow(guid: online), ["guid": "song"]],
                                                       playlistID: "playlist", host: host)
            let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "playlist")
            let onlinePath = FnMusicAPIProtocol.trackPath(guid: online, fileExtension: "mp3")

            let result = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            await library.waitForPendingIndex()
            let onlineSong = try XCTUnwrap(library.songs.first { $0.filePath == onlinePath })
            XCTAssertEqual(onlineSong.title, "在线歌曲")
            XCTAssertEqual(result.matchedTrackCount, 2)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: id), [onlineSong.id, "song"])
            XCTAssertEqual(library.pendingEntryCount(forPlaylist: id), 0)
            XCTAssertEqual(library.songs(forPlaylist: id).map(\.id), [onlineSong.id, "song"])
            XCTAssertEqual(CollectionOnlySongStore.shared.songIDs(forSourceID: source.id), [onlineSong.id])
            XCTAssertFalse(library.musicSongs.contains { $0.id == onlineSong.id }, "不进歌曲列表")
            XCTAssertTrue(library.musicSongs.contains { $0.id == "song" })

            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(library.songs.filter { $0.filePath == onlinePath }.count, 1)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: id), [onlineSong.id, "song"])

            FnMusicSourceURLProtocol.setPlaylistTracks([["guid": "song"]], playlistID: "playlist", host: host)
            library.playbackQueueSongIDsProvider = { [onlineSong.id] }
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertNotNil(library.storedSong(id: onlineSong.id), "还在播放队列里的先留着")
            library.playbackQueueSongIDsProvider = nil
            library.setLiked(songID: onlineSong.id, isLiked: true, propagatesServerMutation: false)
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertNotNil(library.storedSong(id: onlineSong.id), "喜欢过的留着")

            library.setLiked(songID: onlineSong.id, isLiked: false, propagatesServerMutation: false)
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            await library.waitForPendingIndex()
            XCTAssertNil(library.storedSong(id: onlineSong.id))
            XCTAssertTrue(CollectionOnlySongStore.shared.songIDs(forSourceID: source.id).isEmpty)
            XCTAssertNotNil(library.storedSong(id: "song"))
            XCTAssertEqual(library.rawSongIDs(forPlaylist: id), ["song"])
        }
    }

    /// 插件的在线收藏同样只在收藏清单里: 建成仅歌单的歌并标成喜欢, 歌单同步不会把它当成没人引用;
    /// 服务端取消收藏后移出曲库。
    func testFeiniuFavoritesOutsideTheCatalogBecomeLikedPlaylistOnlySongs() async throws {
        try await withPlaylistSyncFixture { library, source, manager, host in
            defer { CollectionOnlySongStore.shared.replace([], forSourceID: source.id) }
            let online = "fedcba9876543210fedcba9876543210"
            FnMusicSourceURLProtocol.setFavoriteRows([Self.pluginTrackRow(guid: online), ["guid": "song"]], host: host)
            let surfaces = FavoriteSourceStub(source)
            let favorites = ServerFavoriteSyncService(sourceManager: manager, sourcesStore: surfaces,
                                                      library: library, player: surfaces)
            await favorites.refresh(source: source)
            await library.waitForPendingIndex()
            let path = FnMusicAPIProtocol.trackPath(guid: online, fileExtension: "mp3")
            let onlineSong = try XCTUnwrap(library.songs.first { $0.filePath == path })
            XCTAssertTrue(library.isLiked(songID: onlineSong.id))
            XCTAssertTrue(library.isLiked(songID: "song"))
            XCTAssertEqual(CollectionOnlySongStore.shared.songIDs(forSourceID: source.id), [onlineSong.id])
            XCTAssertFalse(library.musicSongs.contains { $0.id == onlineSong.id })

            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertNotNil(library.storedSong(id: onlineSong.id))

            FnMusicSourceURLProtocol.setFavoriteRows([["guid": "song"]], host: host)
            await favorites.refresh(source: source)
            await library.waitForPendingIndex()
            XCTAssertNil(library.storedSong(id: onlineSong.id))
            XCTAssertTrue(library.isLiked(songID: "song"))
            XCTAssertTrue(CollectionOnlySongStore.shared.songIDs(forSourceID: source.id).isEmpty)
        }
    }

    /// 飞牛音乐扩展下发的在线曲目行：guid 伪装成 32 位十六进制，`audioSpec.path` 带真实后缀。
    private static func pluginTrackRow(guid: String) -> [String: Any] {
        ["guid": guid, "title": "在线歌曲", "artists": [["name": "歌手"]], "album": ["name": "专辑"],
         "audioSpec": ["path": "online/netease/\(guid).mp3", "format": "mp3", "duration": 200_000],
         "coverId": "track_\(guid)", "is_online": true, "source": "netease"]
    }

    func testServerPendingMatchingRejectsCoversVersionsMissingMetadataAndAmbiguity() {
        let entry = PlaylistPendingEntry(title: "Song", artists: ["Singer"], album: "Album", duration: 180,
                                         externalID: "track", serverSourceID: "fn")
        func song(_ id: String = "candidate", title: String = "Song", artists: [String] = ["Singer"],
                  album: String? = "Album", duration: Double = 180, source: String = "other") -> Song {
            Song(id: id, title: title, albumTitle: album, sourceArtistNames: artists, duration: duration,
                 fileFormat: .flac, filePath: "/fnmusic/tracks/track.flac", sourceID: source)
        }
        func resolved(_ songs: [Song], query: PlaylistPendingEntry? = nil) -> String? {
            let pending = query ?? entry
            return MusicLibrary.matchPendingEntries([pending.id: pending], against: songs, keyCache: nil).resolved[pending.id]
        }
        XCTAssertEqual(resolved([song(title: "Ｓｏｎｇ", duration: 182)]), "candidate")
        XCTAssertNil(resolved([song(artists: ["Cover singer"])]))
        XCTAssertNil(resolved([song(artists: ["Singer", "Guest"])]))
        XCTAssertNil(resolved([song(title: "Song (Live)")]))
        XCTAssertNil(resolved([song(title: "Song (Instrumental)")]))
        XCTAssertNil(resolved([song(title: "Song (2026 Remaster)")]))
        XCTAssertNil(resolved([song(album: "Another recording")]))
        XCTAssertNil(resolved([song(album: nil)]))
        XCTAssertNil(resolved([song(duration: 184)]))
        XCTAssertNil(resolved([song(duration: 0)]))
        XCTAssertNil(resolved([song(artists: [])]))
        XCTAssertNil(resolved([song("copy1"), song("copy2")]))
        var unknownDuration = entry
        unknownDuration.duration = nil
        XCTAssertNil(resolved([song()], query: unknownDuration))
        var unknownTitle = entry
        unknownTitle.title = "Unknown"
        XCTAssertNil(resolved([song(title: "Unknown")], query: unknownTitle))
        var differentID = song(source: "fn")
        differentID.filePath = "/fnmusic/tracks/another-id.flac"
        XCTAssertNil(resolved([differentID]))
        // 同一个 ID 在别的服务器上没有身份意义；同源 ID 才能越过标签变更。
        XCTAssertNil(resolved([song(title: "Different", source: "another-server")]))
        XCTAssertEqual(resolved([song("exact", title: "Retagged", artists: [], duration: 0, source: "fn")]), "exact")
    }

    func testMirrorCrossSourceMatchUsesVisibleUniqueSongsWithoutUnhidingPlaylist() async throws {
        try await withPlaylistSyncFixture(includeCatalogSong: false) { library, source, _, _ in
            let other = Song(id: "copy", title: "Song", albumTitle: "Album", artistName: "Singer", duration: 180,
                             fileFormat: .flac, filePath: "/copy.flac", sourceID: "local")
            library.addSongs([other], affectedSourceIDs: ["local"])
            await library.waitForPendingIndex()
            library.updateDisabledSourceIDs(["local"])
            let playlist = ServerPlaylist(id: "p", name: "Playlist", trackIDs: ["remote"], tracks: [
                ExternalPlaylistTrack(title: "Song", artists: ["Singer"], album: "Album", duration: 180, externalID: "remote")
            ])
            let snapshot = ServerPlaylistSnapshot(playlists: [playlist])
            let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "p")
            _ = ServerPlaylistMirror.apply(snapshot: snapshot, source: source, library: library)
            XCTAssertEqual(library.pendingEntryCount(forPlaylist: id), 1)
            library.hideMirrorPlaylist(id: id)
            library.updateDisabledSourceIDs([])
            let prepared = await ServerPlaylistMirror.prepareOffMain(snapshot: snapshot, source: source, library: library)
            _ = ServerPlaylistMirror.apply(prepared, snapshot: snapshot, source: source, library: library)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: id), [other.id])
            XCTAssertEqual(library.pendingEntryCount(forPlaylist: id), 0)
            XCTAssertFalse(library.playlists.contains { $0.id == id })
        }
    }

    func testMirrorUpdatesUnresolvedMetadataWithoutClearingSongsOrUnhidingPlaylists() async throws {
        try await withPlaylistSyncFixture { library, source, _, _ in
            let existingID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "existing")
            let newID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "new")
            library.ensurePlaylist(id: existingID, name: "Old name")
            library.replaceMirrorPlaylistSongs(playlistID: existingID, songIDs: ["song"], coverArtPath: "old-cover")
            library.hideMirrorPlaylist(id: existingID)

            let result = ServerPlaylistMirror.apply(snapshot: ServerPlaylistSnapshot(playlists: [
                ServerPlaylist(id: "existing", name: "热门推荐", coverArtReference: "new-cover",
                               trackIDs: ["missing"], reportedTrackCount: 0, isReadOnly: true),
                ServerPlaylist(id: "new", name: "biubiubiu", coverArtReference: "another-cover",
                               trackIDs: [], reportedTrackCount: 20),
            ]), source: source, library: library)
            XCTAssertEqual(result.syncedPlaylistCount, 2)
            XCTAssertEqual(result.unresolvedPlaylistCount, 2)
            XCTAssertEqual(result.matchedTrackCount, 0)
            XCTAssertEqual(library.playlist(id: existingID)?.name, "热门推荐")
            XCTAssertEqual(library.playlist(id: existingID)?.coverArtPath, "new-cover")
            XCTAssertEqual(library.songs(forPlaylist: existingID).map(\.id), ["song"])
            XCTAssertEqual(library.pendingEntryCount(forPlaylist: existingID), 1)
            XCTAssertFalse(library.playlists.contains { $0.id == existingID })
            XCTAssertEqual(library.hiddenMirrorPlaylists(forSourceID: source.id).map(\.playlistID), [existingID])
            XCTAssertTrue(ServerPlaylistMirror.readOnlyPlaylistIDs.contains(existingID))
            XCTAssertTrue(library.playlists.contains { $0.id == newID })
            XCTAssertEqual(library.playlist(id: newID)?.name, "biubiubiu")
            XCTAssertEqual(library.playlist(id: newID)?.coverArtPath, "another-cover")
            XCTAssertTrue(library.rawSongIDs(forPlaylist: newID).isEmpty)

            _ = ServerPlaylistMirror.apply(snapshot: ServerPlaylistSnapshot(playlists: [
                ServerPlaylist(id: "existing", name: "Empty", trackIDs: [], reportedTrackCount: 0),
                ServerPlaylist(id: "new", name: "biubiubiu", trackIDs: [], reportedTrackCount: 20),
            ]), source: source, library: library)
            XCTAssertTrue(library.rawSongIDs(forPlaylist: existingID).isEmpty, "服务端确认为空时仍应清空曲目")
            XCTAssertNil(library.playlist(id: existingID)?.coverArtPath)
            XCTAssertFalse(ServerPlaylistMirror.readOnlyPlaylistIDs.contains(existingID))
        }
    }

    private func withPlaylistSyncFixture(
        includeCatalogSong: Bool = true,
        _ verify: (MusicLibrary, MusicSource, SourceManager, String) async throws -> Void
    ) async throws {
        let sourceID = UUID().uuidString
        let host = sourceID.lowercased() + ".invalid"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FnMusicPlaylistSync-\(sourceID)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        FnMusicSourceURLProtocol.register(host: host, loginDelay: 0, discoveryDelay: 0)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FnMusicSourceURLProtocol.self]
        let connector = FnMusicSource(sourceID: sourceID, host: host, port: 5667, useSSL: true,
                                     basePath: nil, connectionMode: .address, accessCode: nil,
                                     username: "qa", password: "test", session: URLSession(configuration: configuration))
        let source = MusicSource(id: sourceID, name: "Feiniu", type: .fnMusic, host: host)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = makePlaylistFixtureLibrary(at: root)
        if includeCatalogSong {
            library.addSongs([Song(id: "song", title: "Song", fileFormat: .flac,
                                   filePath: "/fnmusic/tracks/song.flac", sourceID: source.id)])
        }
        await library.waitForPendingIndex()
        try await verify(library, source, manager, host)
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Playlist fixture failed to persist")
        }
        let reloaded = makePlaylistFixtureLibrary(at: root)
        XCTAssertEqual(Set(reloaded.playlists.map(\.id)), Set(library.playlists.map(\.id)))
        XCTAssertEqual(reloaded.hiddenMirrorPlaylists.map(\.key), library.hiddenMirrorPlaylists.map(\.key))
        for (restored, expected) in zip(reloaded.hiddenMirrorPlaylists, library.hiddenMirrorPlaylists) {
            XCTAssertEqual(restored.playlistID, expected.playlistID)
            XCTAssertEqual(restored.displayName, expected.displayName)
            XCTAssertEqual(restored.hiddenAt.ISO8601Format(), expected.hiddenAt.ISO8601Format())
        }
        for playlist in library.playlists {
            XCTAssertEqual(reloaded.rawSongIDs(forPlaylist: playlist.id), library.rawSongIDs(forPlaylist: playlist.id))
            XCTAssertEqual(reloaded.playlist(id: playlist.id)?.name.utf8.map { $0 }, playlist.name.utf8.map { $0 })
        }
    }

    func testProgressiveMirrorShowsMetadataWithoutPruningOrClearingUnresolvedSongs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FnMusicMirror-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = makePlaylistFixtureLibrary(at: root)
        let source = MusicSource(id: "fn", name: "Feiniu", type: .fnMusic)
        library.addSongs([
            Song(id: "one", title: "One", fileFormat: .flac, filePath: "/fnmusic/tracks/one.flac", sourceID: source.id),
            Song(id: "two", title: "Two", fileFormat: .flac, filePath: "/fnmusic/tracks/two.flac", sourceID: source.id),
        ], affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        func id(_ name: String) -> String {
            ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: name)
        }
        library.ensurePlaylist(id: id("stale"), name: "Stale")
        library.replaceMirrorPlaylistSongs(playlistID: id("stale"), songIDs: ["one"], coverArtPath: nil)

        let applier = ServerPlaylistMirror.ProgressiveApplier(source: source, library: library)
        await applier.prepareIndex()
        applier.apply(ServerPlaylist(id: "first", name: "First", trackIDs: ["two", "one"], reportedTrackCount: 2))
        applier.apply(ServerPlaylist(id: "unknown", name: "每日推荐 10-20", coverArtReference: "new-cover",
                                    trackIDs: ["missing"], reportedTrackCount: 1, isReadOnly: true))
        applier.apply(ServerPlaylist(id: "stale", name: "Renamed", coverArtReference: "updated-cover",
                                    trackIDs: ["missing"], reportedTrackCount: 1))
        applier.apply(ServerPlaylist(id: "truncated", name: "Truncated", trackIDs: ["one"], reportedTrackCount: 5))
        applier.apply(ServerPlaylist(id: "empty", name: "Empty", trackIDs: [], reportedTrackCount: 0))

        XCTAssertEqual(library.songs(forPlaylist: id("first")).map(\.id), ["two", "one"])
        XCTAssertNotNil(library.playlist(id: id("empty")))
        XCTAssertTrue(library.playlists.contains { $0.id == id("unknown") })
        XCTAssertEqual(library.playlist(id: id("unknown"))?.name, "每日推荐 10-20")
        XCTAssertEqual(library.playlist(id: id("unknown"))?.coverArtPath, "new-cover")
        XCTAssertEqual(library.pendingEntryCount(forPlaylist: id("unknown")), 1)
        XCTAssertTrue(ServerPlaylistMirror.readOnlyPlaylistIDs.contains(id("unknown")))
        // 自报 5 首、实际给出 1 首: 照样用读到的, 不再整张跳过。
        XCTAssertEqual(library.songs(forPlaylist: id("truncated")).map(\.id), ["one"])
        XCTAssertEqual(library.songs(forPlaylist: id("stale")).map(\.id), ["one"])
        XCTAssertEqual(library.playlist(id: id("stale"))?.name, "Renamed")
        XCTAssertEqual(library.playlist(id: id("stale"))?.coverArtPath, "updated-cover")
    }

    /// 探测失败发生在 connect() 之后时, 被探测的实例可能同时被扫描 / 播放
    /// 持有: 只能把它踢出连接缓存, 不能 disconnect —— 否则 WebDAV 会连带
    /// invalidate 正在拉 range 的 session, 让不相干的播放报错。
    func testPostConnectDiagnosticFailureDoesNotDisconnectSharedConnector() async {
        let source = MusicSource(
            id: UUID().uuidString, name: "Diag WebDAV", type: .webdav,
            host: "nas.invalid", authType: .none
        )
        let connector = DiagnosticProbeConnector(sourceID: source.id, failsConnect: false)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        // 模拟「扫描 / 播放正持有同一个共享实例」。
        let held = manager.connector(for: source)
        XCTAssertTrue(held is DiagnosticProbeConnector)

        let report = await manager.diagnose(source: source, directories: ["/music"])

        XCTAssertTrue(report.checks.contains { $0.status == .failed })
        let connects = await connector.connectCount
        XCTAssertEqual(connects, 1)
        // 退休是异步的; 给它足够时间真的跑一次才判定「没有断开」。
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(20))
            let disconnects = await connector.disconnectCount
            if disconnects > 0 { break }
        }
        let disconnects = await connector.disconnectCount
        XCTAssertEqual(disconnects, 0)
    }

    /// connect() 本身失败时没有别的持有者依赖这个传输, 保持原有的断开语义。
    func testConnectFailureStillRetiresDiagnosticConnector() async {
        let source = MusicSource(
            id: UUID().uuidString, name: "Diag WebDAV", type: .webdav,
            host: "nas.invalid", authType: .none
        )
        let connector = DiagnosticProbeConnector(sourceID: source.id, failsConnect: true)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })

        let report = await manager.diagnose(source: source, directories: ["/music"])

        XCTAssertTrue(report.checks.contains { $0.status == .failed })
        var disconnects = 0
        let deadline = Date().addingTimeInterval(5)
        while disconnects == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            disconnects = await connector.disconnectCount
        }
        XCTAssertEqual(disconnects, 1)
    }

    func makeSource(
        connectionMode: FnMusicConnectionMode = .address,
        loginDelay: TimeInterval = 0,
        discoveryDelay: TimeInterval = 0,
        loginTimeout: TimeInterval = FnMusicSource.connectionTimeout,
        sharingSourceID existingHost: String? = nil
    ) -> FnMusicSource {
        let host = existingHost ?? UUID().uuidString.lowercased() + (connectionMode == .address ? ".invalid" : "")
        if existingHost == nil {
            FnMusicSourceURLProtocol.register(host: host, loginDelay: loginDelay, discoveryDelay: discoveryDelay)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FnMusicSourceURLProtocol.self]
        return FnMusicSource(sourceID: host, host: host, port: 5667, useSSL: true,
                             basePath: nil, connectionMode: connectionMode, accessCode: nil,
                             username: "qa", password: "test", session: URLSession(configuration: configuration),
                             loginTimeout: loginTimeout)
    }
}

private final class FnMusicScanFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory,
                       in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
}

private actor FnMusicScanFixtureConnector: RefreshingMetadataSongConnector, CatalogDriftReportingConnector {
    let sourceID: String
    private var count: Int
    private var omitted: Set<Int> = []
    private var titles: [Int: String] = [:]
    private var drift = false
    let failAfterPage: Bool
    private(set) var isWaiting = false
    private(set) var scanCount = 0
    private var released = false

    init(sourceID: String, count: Int, failAfterPage: Bool) {
        self.sourceID = sourceID; self.count = count; self.failAfterPage = failAfterPage
    }
    func release() { released = true }
    func setCatalog(count: Int, omitted: Set<Int> = [], titles: [Int: String] = [:], drift: Bool = false) {
        self.count = count
        self.omitted = omitted
        self.titles = titles
        self.drift = drift
    }
    func takeCatalogDriftObservation() -> Bool {
        defer { drift = false }
        return drift
    }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        .init { $0.finish() }
    }
    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        scanCount += 1
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for index in 0..<count where !omitted.contains(index) {
                        try Task.checkCancellation()
                        var song = Song(id: "track-\(index)", title: titles[index] ?? "Track \(index)", fileFormat: .flac,
                                        filePath: "/fnmusic/tracks/\(index).flac", sourceID: sourceID)
                        song.dateAdded = Date(timeIntervalSince1970: 1_000)
                        continuation.yield(ConnectorScannedSong(song: song, displayName: song.title,
                                                               titleMetadataInspected: true))
                    }
                    if failAfterPage {
                        isWaiting = true
                        while !released { try await Task.sleep(for: .milliseconds(10)) }
                        throw SourceError.connectionFailed("Fixture page failed")
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}

@MainActor
private final class FavoriteSourceStub: ServerFavoriteSourcesProviding, ServerFavoriteSurfacePublishing {
    let source: MusicSource
    init(_ source: MusicSource) { self.source = source }
    func source(id: String) -> MusicSource? { id == source.id ? source : nil }
    func republishNowPlayingSurfaces() {}
}

final class FnMusicSourceURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private struct State {
        var logins = 0
        var logouts = 0
        var missingMedia = false
        var streamRequests = 0
        var favorite = false
        var loginDelay: TimeInterval
        var discoveryDelay: TimeInterval
        var playlists: [[String: Any]] = [["guid": "playlist", "name": "Playlist", "trackCount": 1]]
        var deletedPlaylistIDs: Set<String> = []
        var playlistRequests = 0
        var playlistTracks: [String: [String]] = [:]
        var playlistTrackRows: [String: [[String: Any]]] = [:]
        var favoriteRows: [[String: Any]]?
        var addTrackBodies: [Data] = []
        var folderViewEnabled = false
        var role = "member"
        var trackDeletionCode = 0
        var trackDeletionBodies: [Data] = []
        var catalogRows: [Int: [String: Any]] = [:]
        var albumTracks: [[String: Any]] = []
        var catalogCount = 0
        var rejectSecondPageOnce = false
        var maximumPageSize = 2_000
        var catalogPageSizes: [String: [Int]] = [:]
    }
    nonisolated(unsafe) private static var states: [String: State] = [:]
    private let responseLock = NSLock()
    private var stopped = false
    static func register(host: String, loginDelay: TimeInterval, discoveryDelay: TimeInterval) {
        lock.withLock { states[host] = State(loginDelay: loginDelay, discoveryDelay: discoveryDelay) }
    }
    static func setLoginDelay(_ delay: TimeInterval, host: String) {
        lock.withLock { states[host]?.loginDelay = delay }
    }
    static func setDiscoveryDelay(_ delay: TimeInterval, host: String) {
        lock.withLock { states[host]?.discoveryDelay = delay }
    }
    static func setMissingMedia(host: String) { lock.withLock { states[host]?.missingMedia = true } }
    static func streamRequestCount(host: String) -> Int { lock.withLock { states[host]?.streamRequests ?? 0 } }
    static func loginCount(host: String) -> Int { lock.withLock { states[host]?.logins ?? 0 } }
    static func logoutCount(host: String) -> Int { lock.withLock { states[host]?.logouts ?? 0 } }
    static func playlistRequestCount(host: String) -> Int { lock.withLock { states[host]?.playlistRequests ?? 0 } }
    static func addTrackBodies(host: String) -> [Data] { lock.withLock { states[host]?.addTrackBodies ?? [] } }
    static func setTrackDeletion(folderView: Bool, role: String, code: Int = 0, host: String) {
        lock.withLock {
            states[host]?.folderViewEnabled = folderView
            states[host]?.role = role
            states[host]?.trackDeletionCode = code
        }
    }
    static func trackDeletionBodies(host: String) -> [Data] {
        lock.withLock { states[host]?.trackDeletionBodies ?? [] }
    }
    static func setPlaylists(_ playlists: [[String: Any]], deletedIDs: Set<String> = [], host: String) {
        lock.withLock {
            states[host]?.playlists = playlists
            states[host]?.deletedPlaylistIDs = deletedIDs
        }
    }
    static func setPlaylistTracks(_ rows: [[String: Any]], playlistID: String, host: String) {
        lock.withLock { states[host]?.playlistTrackRows[playlistID] = rows }
    }
    static func setFavoriteRows(_ rows: [[String: Any]], host: String) {
        lock.withLock { states[host]?.favoriteRows = rows }
    }
    static func setCatalog(count: Int, maximumPageSize: Int, host: String, rejectSecondPageOnce: Bool = false) {
        lock.withLock {
            states[host]?.catalogCount = count
            states[host]?.maximumPageSize = maximumPageSize
            states[host]?.rejectSecondPageOnce = rejectSecondPageOnce
        }
    }
    static func setAlbumTracks(_ tracks: [[String: Any]], host: String) {
        lock.withLock { states[host]?.albumTracks = tracks }
    }
    static func setCatalogRow(_ row: [String: Any], at index: Int, host: String) {
        lock.withLock { states[host]?.catalogRows[index] = row }
    }
    static func pageSizes(path: String, host: String) -> [Int] {
        lock.withLock { states[host]?.catalogPageSizes[path] ?? [] }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let body: Data
        if let data = request.httpBody {
            body = data
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                result.append(buffer, count: count)
            }
            body = result
        } else { body = Data() }
        if url.path == "/api/v1/fn/con" {
            let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: String]
            guard let fnID = payload?["fnId"] else { return }
            let delay = Self.lock.withLock { Self.states[fnID]?.discoveryDelay ?? 0 }
            let data = try! JSONSerialization.data(withJSONObject: [
                "code": 0, "data": ["fn": ["\(fnID).fnos.net"]]
            ])
            respond(status: 200, headers: ["Content-Type": "application/json"], data: data, delay: delay)
            return
        }
        let host = url.host!.hasSuffix(".fnos.net") ? String(url.host!.dropLast(".fnos.net".count)) : url.host!
        let delay = Self.lock.withLock {
            url.lastPathComponent == "password-login" ? Self.states[host]?.loginDelay ?? 0 : 0
        }
        let (status, headers, data): (Int, [String: String], Data) = Self.lock.withLock {
            var state = Self.states[host]!
            defer { Self.states[host] = state }
            let jsonHeaders = ["Content-Type": "application/json"]
            func json(_ payload: Any) -> Data { try! JSONSerialization.data(withJSONObject: payload) }
            func page(_ items: [[String: Any]]) -> Data { json(["code": 0, "data": ["list": items, "total": items.count]]) }
            switch url.lastPathComponent {
            case "cover" where url.path.contains("/static/cover"):
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let size = Int(query.first { $0.name == "size" }?.value ?? "") ?? 0
                state.catalogPageSizes["/static/cover", default: []].append(size)
                return (200, ["Content-Type": "image/jpeg"], Data([0xFF, 0xD8, 0xFF, 0xD9]))
            case "access_code_verify":
                return (204, [:], Data())
            case "config":
                let capabilities: [String: Any] = state.folderViewEnabled ? ["folderView": true] : [:]
                return (200, jsonHeaders, json(["code": 0, "data": ["serverVersion": "1.1.19", "capabilities": capabilities]]))
            case "me" where url.path.contains("/user/"):
                return (200, jsonHeaders, json(["code": 0, "data": ["guid": "user", "role": state.role]]))
            case "delete" where url.path.contains("/folder-view/"):
                state.trackDeletionBodies.append(body)
                return (200, jsonHeaders, json(["code": state.trackDeletionCode, "msg": "", "data": NSNull()]))
            case "list" where url.path.contains("/track/album-detail/list"):
                return (200, jsonHeaders, json(["code": 0, "data": ["list": state.albumTracks, "total": state.albumTracks.count]]))
            case "list" where url.path.contains("/track/list") || url.path.contains("/album/list"):
                let isAlbum = url.path.contains("/album/list")
                let path = isAlbum ? "/album/list" : "/track/list"
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let requestedSize = Int(query.first { $0.name == "size" }?.value ?? "") ?? 50
                let pageNumber = Int(query.first { $0.name == "page" }?.value ?? "") ?? 1
                state.catalogPageSizes[path, default: []].append(requestedSize)
                if !isAlbum, pageNumber == 2, state.rejectSecondPageOnce {
                    state.rejectSecondPageOnce = false
                    return (401, jsonHeaders, Data())
                }
                let size = requestedSize > state.maximumPageSize ? 50 : requestedSize
                let start = min((pageNumber - 1) * size, state.catalogCount)
                let rows = (start..<min(start + size, state.catalogCount)).map { index -> [String: Any] in
                    if isAlbum {
                        return ["guid": "album-\(index)", "artists": [["name": "Album artist \(index)"]]]
                    }
                    if let row = state.catalogRows[index] { return row }
                    return ["guid": "s\(index)", "title": "Song \(index)", "extension": "flac",
                            "album": ["guid": "album-\(index)", "name": "Album \(index)"]]
                }
                return (200, jsonHeaders, json(["code": 0, "data": ["list": rows, "total": state.catalogCount]]))
            case "password-login":
                state.logins += 1
                return (200, jsonHeaders, json(["code": 200, "data": ["userToken": "token-\(state.logins)"]]))
            case "logout":
                state.logouts += 1
                return (200, jsonHeaders, json(["code": 0, "data": NSNull()]))
            case "stream":
                state.streamRequests += 1
                if state.missingMedia { return (200, jsonHeaders, json(["code": 100005, "msg": "resource not found"])) }
                if state.logins == 1 { return (200, jsonHeaders, json(["code": 120001, "msg": "INVALID TOKEN"])) }
                // 飞牛同一设备号只认最后一次登录发出的 token。
                let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
                if !cookie.components(separatedBy: "; ").contains("music-token=token-\(state.logins)") {
                    return (200, jsonHeaders, json(["code": 120001, "msg": "INVALID TOKEN"]))
                }
                return (206, ["Content-Type": "audio/flac", "Content-Range": "bytes 0-1/8", "Content-Length": "2"], Data([1, 2]))
            case "list" where url.path.contains("/playlist/list"):
                state.playlistRequests += 1
                return (200, jsonHeaders, page(state.playlists))
            case "list" where url.path.contains("/playlist-detail/"):
                let playlistID = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "playlistGUID" }?.value ?? ""
                if state.deletedPlaylistIDs.contains(playlistID) {
                    return (404, jsonHeaders, json(["code": 404, "msg": "Playlist deleted"]))
                }
                let rows = state.playlistTrackRows[playlistID]
                    ?? (state.playlistTracks[playlistID] ?? ["song"]).map { ["guid": $0] }
                return (200, jsonHeaders, page(rows))
            case "add-track":
                state.addTrackBodies.append(body)
                let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                let playlistID = payload?["guid"] as? String ?? ""
                let added = payload?["trackGUIDs"] as? [String] ?? []
                state.playlistTracks[playlistID, default: ["song"]].append(contentsOf: added)
                let count = state.playlistTracks[playlistID]?.count ?? 0
                state.playlists = state.playlists.map { entry in
                    guard entry["guid"] as? String == playlistID else { return entry }
                    return entry.merging(["trackCount": count]) { _, new in new }
                }
                return (200, jsonHeaders, json(["code": 0, "data": NSNull()]))
            case "list" where url.path.contains("/favorite-track/"):
                return (200, jsonHeaders, page(state.favoriteRows ?? (state.favorite ? [["guid": "song"]] : [])))
            case "create", "delete":
                state.favorite = url.lastPathComponent == "create"
                return (200, jsonHeaders, json(["code": 0, "data": NSNull()]))
            default:
                return (404, jsonHeaders, Data())
            }
        }
        respond(status: status, headers: headers, data: data, delay: delay)
    }
    private func respond(status: Int, headers: [String: String], data: Data, delay: TimeInterval) {
        let deliver: @Sendable () -> Void = { [self] in
            responseLock.withLock {
                guard !stopped else { return }
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: deliver)
        } else {
            deliver()
        }
    }
    override func stopLoading() {
        responseLock.withLock { stopped = true }
    }
}

/// connect() 成功、目录探测失败的假 connector, 记录 connect/disconnect 次数。
private actor InteractiveDiagnosticConnector: SourceDiagnosticConnectionPreparing {
    nonisolated let sourceID: String
    let failsConnect: Bool
    let failedPath: String?
    let waitsForCancellation: Bool
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var readPaths: [String] = []

    init(sourceID: String, failsConnect: Bool = false, failedPath: String? = nil, waitsForCancellation: Bool = false) {
        self.sourceID = sourceID
        self.failsConnect = failsConnect
        self.failedPath = failedPath
        self.waitsForCancellation = waitsForCancellation
    }

    func prepareDiagnosticConnection() async throws {}

    func connect() async throws {
        connectCount += 1
        if failsConnect { throw URLError(.cannotConnectToHost) }
        if waitsForCancellation { try await Task.sleep(for: .seconds(30)) }
    }
    func disconnect() async { disconnectCount += 1 }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        readPaths.append(path)
        if path == failedPath { throw SourceError.pathNotFound(path) }
        return [RemoteFileItem(name: "Music", path: path, isDirectory: true, size: 0, modifiedDate: nil)]
    }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor DiagnosticProbeConnector: MusicSourceConnector {
    nonisolated let sourceID: String
    private let failsConnect: Bool
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0

    init(sourceID: String, failsConnect: Bool) {
        self.sourceID = sourceID
        self.failsConnect = failsConnect
    }

    func connect() async throws {
        connectCount += 1
        if failsConnect { throw SourceError.connectionFailed("probe") }
    }
    func disconnect() async { disconnectCount += 1 }
    func listFiles(at path: String) async throws -> [RemoteFileItem] { throw SourceError.timeout }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        throw URLError(.unsupportedURL)
    }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor DuplicateDeletionFixtureConnector: MusicSourceConnector {
    let sourceID: String
    nonisolated let root: URL
    nonisolated let preferredDeleteBatchSize: Int
    private var deniedPaths: Set<String> = []
    private var deleteAttempts: [String: Int] = [:]
    private var nfsExportConstraint: String?

    init(sourceID: String, root: URL, paths: [String], batchSize: Int = 1) throws {
        self.sourceID = sourceID
        self.root = root
        self.preferredDeleteBatchSize = batchSize
        for path in paths {
            let file = root.appendingPathComponent(String(path.dropFirst()))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: file)
        }
    }
    nonisolated func fileURL(_ path: String) -> URL { root.appendingPathComponent(String(path.dropFirst())) }
    func setDeniedPaths(_ paths: Set<String>) { deniedPaths = paths }
    func setNFSExportConstraint(_ path: String) { nfsExportConstraint = path }
    func attempts(for path: String) -> Int { deleteAttempts[path, default: 0] }
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { fileURL(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func deleteFile(at path: String) async throws {
        deleteAttempts[path, default: 0] += 1
        if deniedPaths.contains(path) { throw SourceFileMutationError.permissionDenied }
        if let nfsExportConstraint {
            _ = try NFSSelectionPathCodec.parse(path, constrainedToExport: nfsExportConstraint)
        }
        try FileManager.default.removeItem(at: fileURL(path))
    }
    func deleteFiles(at paths: [String]) async throws {
        for path in paths { try await deleteFile(at: path) }
    }
}

final class FnMusicMetadataWritebackTests: XCTestCase {
    @MainActor
    func testSourceManagerEnablesScrapingAndRetainsWriterWithTwoAddresses() async {
        let fixture = FnMusicTagHTTPFixture()
        let connector = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        var source = MusicSource(id: fixture.host, name: "Music", type: .fnMusic)
        source.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: .init(host: "local.invalid", port: 443, useSsl: true),
            publicEndpoint: .init(host: "public.invalid", port: 443, useSsl: true)
        )
        let snapshot = source
        let manager = SourceManager(sourcesProvider: { [snapshot] }, connectorFactory: { _ in connector })
        let supportsScraping = await manager.supportsMediaServerWriteback(for: song(fixture))
        XCTAssertTrue(supportsScraping)
        let routed = manager.connector(for: source)
        XCTAssertFalse(routed is FnMusicSource)
        XCTAssertTrue(routed is any MediaServerWritebackConnector)
    }

    @MainActor
    func testScrapingWritesMetadataAndCoverAndInvalidatesOldAudio() async throws {
        for routed in [false, true] {
            let fixture = FnMusicTagHTTPFixture()
            let manager = makeManager(fixture, routed: routed)
            defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
            let original = song(fixture)
            var updated = original
            updated.title = "雨后的灯塔"
            updated.albumTitle = "New album"
            let cover = Data([0xFF, 0xD8, 0xFF, 0xE0, 1])
            _ = try await manager.connectorForSong(original)
            _ = await manager.cachedURLForBackgroundRead(for: original)
            let cache = manager.cacheURL(for: original)
            try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("old audio tags".utf8).write(to: cache)
            defer { try? FileManager.default.removeItem(at: cache) }

            let result = await manager.writeScrapedMetadataToMediaServer(
                original: original, updated: updated, coverData: cover, lyricsLines: nil
            )
            XCTAssertTrue(result.metadataWritten, result.errors.description)
            XCTAssertTrue(result.coverWritten, result.errors.description)
            XCTAssertEqual(fixture.written["title"] as? String, updated.title)
            XCTAssertEqual(fixture.written["album"] as? String, updated.albumTitle)
            XCTAssertEqual(fixture.uploadedCover, cover)
            XCTAssertEqual(fixture.writeCount, 1)
            XCTAssertEqual(fixture.readCount, 2)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
            XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
        }
    }

    @MainActor
    func testRoutedManualTagSaveUsesNativeWriter() async throws {
        let fixture = FnMusicTagHTTPFixture()
        let manager = makeManager(fixture, routed: true)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "窗边的星光"
        let report = try await manager.writeTagMetadata(original: original, updated: updated, coverData: nil)
        XCTAssertEqual(report.fields.first { $0.field == .title }?.disposition, .written)
        XCTAssertEqual(fixture.written["title"] as? String, updated.title)
        XCTAssertEqual(fixture.writeCount, 1)
    }

    @MainActor
    func testRoutedScrapeDoesNotReplayLostWriteResponseOrKeepStaleAudio() async throws {
        let fixture = FnMusicTagHTTPFixture(mode: .lostWriteResponse)
        let manager = makeManager(fixture, routed: true)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "雨后的灯塔"
        _ = try await manager.connectorForSong(original)
        _ = await manager.cachedURLForBackgroundRead(for: original)
        let cache = manager.cacheURL(for: original)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old audio tags".utf8).write(to: cache)
        defer { try? FileManager.default.removeItem(at: cache) }

        let result = await manager.writeScrapedMetadataToMediaServer(
            original: original, updated: updated, coverData: nil, lyricsLines: nil
        )
        XCTAssertFalse(result.errors.isEmpty)
        XCTAssertFalse(result.metadataWritten)
        XCTAssertEqual(fixture.writeCount, 1, "A failed response must not replay the write on the other route")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    @MainActor
    func testUnsupportedLyricsAndAlbumArtistDoNotWriteOrInvalidateAudio() async throws {
        let fixture = FnMusicTagHTTPFixture()
        let manager = makeManager(fixture, routed: true)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.albumArtistName = "纸船乐队"
        _ = try await manager.connectorForSong(original)
        _ = await manager.cachedURLForBackgroundRead(for: original)
        let cache = manager.cacheURL(for: original)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("unchanged audio".utf8).write(to: cache)
        defer { try? FileManager.default.removeItem(at: cache) }

        let result = await manager.writeScrapedMetadataToMediaServer(
            original: original, updated: updated, coverData: nil, lyricsLines: nil,
            lyricsContent: "[00:01.00]晚风托起纸船"
        )
        let removal = await manager.removeLyricsFromMediaServer(for: original)
        XCTAssertFalse(result.unsupported.isEmpty)
        XCTAssertFalse(removal.unsupported.isEmpty)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertFalse(result.metadataWritten)
        XCTAssertFalse(result.lyricsWritten)
        XCTAssertEqual(fixture.writeCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
    }

    @MainActor
    private func makeManager(_ fixture: FnMusicTagHTTPFixture, routed: Bool) -> SourceManager {
        let native = makeSource(fixture)
        let source = MusicSource(id: fixture.host, name: "Music", type: .fnMusic, host: fixture.host, useSsl: true)
        let connector: any MusicSourceConnector
        if routed {
            let router = SourceConnectionRouter(sourceID: source.id, candidates: [
                .init(kind: .localAddress, endpoint: nil, connector: native),
                .init(kind: .publicAddress, endpoint: nil, connector: native)
            ], runtime: SourceConnectionRuntime(), endpointProbe: { _ in }) { _ in }
            connector = RoutedFnMusicConnector(sourceID: source.id, routing: router,
                routedSupportsSidecarWriting: false, routedPreferredDeleteBatchSize: 1)
        } else {
            connector = native
        }
        return SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
    }

    func testNativeMetadataWritePreservesRemoteArraysAlbumAndCover() async {
        XCTAssertEqual(AudioMetadataWritebackPolicy.capability(sourceType: .fnMusic, format: .mp3), .serverAPI)
        let fixture = FnMusicTagHTTPFixture()
        let source = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        var original = song(fixture)
        original.albumTitle = "Stale local album"
        var updated = original
        updated.title = "正确歌名"
        updated.year = nil
        updated.trackNumber = 4
        updated.discNumber = 2
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(result.errors.isEmpty, result.errors.description)
        XCTAssertEqual(result.fieldResults.filter { $0.disposition == .written }.count, 4)
        let body = fixture.written
        XCTAssertEqual(body["title"] as? String, "正确歌名")
        XCTAssertEqual(body["album"] as? String, "Remote album")
        XCTAssertNil(body["albumGUID"], "网页端的保存请求没有 albumGUID")
        XCTAssertEqual(body["artistGUIDs"] as? [String], ["artist-a", "artist-b"])
        XCTAssertEqual(body["genreGUIDs"] as? [String], ["rock"])
        XCTAssertEqual(body["coverId"] as? String, "track_original-cover")
        XCTAssertEqual(body["coverGUID"] as? String, "original-cover")
        XCTAssertTrue(body["year"] is NSNull)
        XCTAssertEqual(fixture.readCount, 2)
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    func testArtistMergeRetainsSeparateCollaboratorEntities() async {
        let fixture = FnMusicTagHTTPFixture(mode: .existingEntities)
        let source = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        var original = song(fixture)
        original.artistName = "Artist A; Artist B"
        original.sourceArtistNames = ["Artist A", "Artist B"]
        let updated = ArtistMergePolicy.applying(to: original, names: ["Artist A"], canonicalName: "New artist")
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(result.errors.isEmpty, result.errors.description)
        XCTAssertEqual(fixture.written["artistGUIDs"] as? [String], ["new-artist", "artist-b"])
        XCTAssertEqual(fixture.artistCreations, 0)
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    func testArtistAndAlbumNamesResolveWithoutReusingOldAlbumIdentity() async {
        for existing in [false, true] {
            let fixture = FnMusicTagHTTPFixture(mode: existing ? .existingEntities : .success)
            let source = makeSource(fixture)
            defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
            let original = song(fixture)
            var updated = original
            updated.artistName = "New artist"
            updated.albumTitle = "New album"
            updated.genre = "Jazz"
            let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
            XCTAssertTrue(result.errors.isEmpty, result.errors.description)
            XCTAssertEqual(result.fieldResults.filter { $0.disposition == .written }.count, 3)
            XCTAssertEqual(fixture.written["artistGUIDs"] as? [String], ["new-artist"])
            XCTAssertEqual(fixture.written["genreGUIDs"] as? [String], ["jazz"])
            XCTAssertNil(fixture.written["albumGUID"])
            XCTAssertEqual(fixture.written["album"] as? String, "New album")
            XCTAssertEqual(fixture.artistCreations, existing ? 0 : 1)
            XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
        }
    }

    func testNewGenreIsCreatedAndCoverIsUploadedWithTheSameSave() async {
        let fixture = FnMusicTagHTTPFixture()
        let source = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "New title"
        updated.genre = "Uncatalogued genre"
        let cover = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: cover, lyricsLines: nil, lyricsContent: "[00:01.00]x")
        XCTAssertTrue(result.metadataWritten)
        XCTAssertTrue(result.coverWritten)
        XCTAssertTrue(result.errors.isEmpty, result.errors.description)
        XCTAssertEqual(fixture.written["genreGUIDs"] as? [String], ["new-genre"])
        XCTAssertEqual(fixture.genreCreations, 1)
        XCTAssertEqual(fixture.written["coverId"] as? String, "track_new-cover")
        XCTAssertEqual(fixture.written["coverGUID"] as? String, "new-cover")
        XCTAssertEqual(fixture.uploadedCover, cover)
        XCTAssertEqual(fixture.writeCount, 1)
        XCTAssertEqual(result.fieldResults.filter { $0.disposition == .written }.map(\.field).sorted { $0.rawValue < $1.rawValue }, [.cover, .genre, .title])
        // 歌词文本仍然没有服务端写接口。
        XCTAssertEqual(result.unsupported.count, 1)
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    func testSeveralGenresWriteBackAsSeparateGenreEntries() async {
        let fixture = FnMusicTagHTTPFixture()
        let source = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.genre = "Jazz; Uncatalogued genre; Rock"
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(result.errors.isEmpty, result.errors.description)
        XCTAssertEqual(fixture.written["genreGUIDs"] as? [String], ["jazz", "new-genre", "rock"])
        XCTAssertEqual(fixture.genreCreations, 1)
        XCTAssertEqual(result.fieldResults.first { $0.field == .genre }?.disposition, .written)
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    func testCoverOnlyChangeAndClearedAlbumRoundTrip() async {
        let fixture = FnMusicTagHTTPFixture()
        let source = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        let coverOnly = await source.writeScrapedMetadata(original: original, updated: original, coverData: Data([0x89, 0x50, 0x4E, 0x47, 1]), lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(coverOnly.coverWritten)
        XCTAssertFalse(coverOnly.metadataWritten)
        XCTAssertTrue(coverOnly.errors.isEmpty, coverOnly.errors.description)
        XCTAssertEqual(fixture.writeCount, 1)
        XCTAssertEqual(fixture.uploadedFilename, "cover.png")
        XCTAssertEqual(fixture.written["title"] as? String, "Old title")

        var cleared = original
        cleared.albumTitle = nil
        let result = await source.writeScrapedMetadata(original: original, updated: cleared, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(result.metadataWritten, result.errors.description)
        XCTAssertTrue(fixture.written["album"] is NSNull, "清空专辑照网页端传 null")
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    func testCoverUploadFailureStillSavesVerifiedFieldsAndReportsCover() async {
        let fixture = FnMusicTagHTTPFixture(mode: .coverUploadFails)
        let source = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "New title"
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: Data([1, 2, 3]), lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(result.metadataWritten)
        XCTAssertFalse(result.coverWritten)
        XCTAssertFalse(result.errors.isEmpty)
        XCTAssertEqual(fixture.written["coverId"] as? String, "track_original-cover", "上传失败时保留原封面引用")
        XCTAssertEqual(result.fieldResults.first { $0.field == .cover }.map { if case .failed = $0.disposition { return true }; return false }, true)
    }

    func testInvalidMetadataPermissionAndReadbackCannotReportSuccess() async {
        for mode in [FnMusicTagHTTPFixture.Mode.missingIDs, .wrongTrack, .permissionDenied, .businessError, .mismatchedReadback] {
            let fixture = FnMusicTagHTTPFixture(mode: mode)
            let source = makeSource(fixture)
            defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
            let original = song(fixture)
            var updated = original
            updated.title = "New title"
            let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
            XCTAssertFalse(result.metadataWritten, "\(mode)")
            XCTAssertFalse(result.errors.isEmpty, "\(mode)")
            if mode == .missingIDs || mode == .wrongTrack { XCTAssertEqual(fixture.writeCount, 0) }
        }
    }

    func testAmbiguousEntityNamesStopBeforeMutation() async {
        let fixture = FnMusicTagHTTPFixture(mode: .ambiguousEntities)
        let source = makeSource(fixture)
        defer { FnMusicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.artistName = "New artist"
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertFalse(result.errors.isEmpty)
        XCTAssertEqual(fixture.writeCount, 0)
        XCTAssertEqual(fixture.artistCreations, 0)
    }

    private func song(_ fixture: FnMusicTagHTTPFixture) -> Song {
        Song(id: "song", title: "Old title", albumTitle: "Remote album", artistName: "Artist A, Artist B",
            trackNumber: 1, discNumber: 1, fileFormat: .mp3, filePath: FnMusicAPIProtocol.trackPath(guid: "track-guid", fileExtension: "mp3"),
            sourceID: fixture.host, fileSize: 100, genre: "Rock", year: 2020)
    }

    private func makeSource(_ fixture: FnMusicTagHTTPFixture) -> FnMusicSource {
        FnMusicTagHTTPProtocol.register(fixture)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FnMusicTagHTTPProtocol.self]
        return FnMusicSource(sourceID: fixture.host, host: fixture.host, port: nil, useSSL: true,
            basePath: "/music", connectionMode: .address, accessCode: nil, username: "editor", password: "password",
            session: URLSession(configuration: config))
    }
}

private final class FnMusicTagHTTPFixture: @unchecked Sendable {
    enum Mode { case success, existingEntities, missingIDs, wrongTrack, permissionDenied, businessError, mismatchedReadback, ambiguousEntities, coverUploadFails, lostWriteResponse }
    let host = "fnmusic-tags-\(UUID().uuidString.lowercased()).invalid"
    let mode: Mode
    private let lock = NSLock()
    private var body: [String: Any] = [:]
    private var reads = 0
    private var writes = 0
    private var creations = 0
    private var genreCreated = 0
    private var cover: Data?
    private var coverFilename: String?
    private var failures: [String] = []
    var written: [String: Any] { lock.withLock { body } }
    var readCount: Int { lock.withLock { reads } }
    var writeCount: Int { lock.withLock { writes } }
    var artistCreations: Int { lock.withLock { creations } }
    var genreCreations: Int { lock.withLock { genreCreated } }
    var uploadedCover: Data? { lock.withLock { cover } }
    var uploadedFilename: String? { lock.withLock { coverFilename } }
    var problems: [String] { lock.withLock { failures } }
    init(mode: Mode = .success) { self.mode = mode }

    func response(_ request: URLRequest) throws -> (Int, Data) {
        try lock.withLock {
            let path = request.url!.path
            func response(_ payload: Any, code: Int = 0, status: Int = 200) throws -> (Int, Data) {
                (status, try JSONSerialization.data(withJSONObject: ["code": code, "data": payload]))
            }
            if path.hasSuffix("/user/password-login") { return try response(["userToken": "editor-token"]) }
            if path.hasSuffix("/config") { return try response([String: String]()) }
            if request.value(forHTTPHeaderField: "Cookie")?.contains("music-token=editor-token") != true { failures.append("Missing native auth cookie") }
            if request.value(forHTTPHeaderField: "authx") == nil { failures.append("Missing Authx signature") }
            switch path {
            case "/music/api/v1/artist/list-all":
                let artists = mode == .existingEntities ? [["guid": "new-artist", "name": "New artist"]] :
                    (mode == .ambiguousEntities ? [["guid": "one", "name": "New artist"], ["guid": "two", "name": "New artist"]] : [])
                return try response(["list": artists])
            case "/music/api/v1/genre/list": return try response(["list": [["guid": "rock", "name": "Rock"], ["guid": "jazz", "name": "Jazz"]], "total": 2])
            case "/music/api/v1/genre/create":
                genreCreated += 1
                let value = try JSONSerialization.jsonObject(with: Self.requestBody(request)) as! [String: Any]
                guard let name = value["name"] as? String, value.count == 1 else { failures.append("Genre creation payload"); return try response(NSNull()) }
                return try response(["guid": "new-genre", "name": name])
            case "/music/api/v1/static/cover/track":
                if mode == .coverUploadFails { return try response([String: String](), code: 50001) }
                guard request.httpMethod == "POST",
                      let contentType = request.value(forHTTPHeaderField: "Content-Type"),
                      let boundary = contentType.components(separatedBy: "boundary=").last, contentType.hasPrefix("multipart/form-data;") else {
                    failures.append("Cover upload is not multipart"); return try response(NSNull())
                }
                let raw = Self.requestBody(request)
                guard let upload = Self.multipartFile(raw, boundary: boundary, field: "file") else {
                    failures.append("Cover upload has no file field"); return try response(NSNull())
                }
                cover = upload.data
                coverFilename = upload.filename
                if let authx = request.value(forHTTPHeaderField: "authx"), !Self.signatureMatches(authx, request: request, signed: Data("{}".utf8)) {
                    failures.append("Cover upload signature is not over {}")
                }
                return try response(["coverId": "track_new-cover"])
            case "/music/api/v1/artist/create":
                creations += 1
                let value = try JSONSerialization.jsonObject(with: Self.requestBody(request)) as! [String: Any]
                if value["name"] as? String != "New artist" || !(value["coverId"] is NSNull) { failures.append("Artist creation payload") }
                return try response(["guid": "new-artist", "name": "New artist"])
            case "/music/api/v1/track/metadata":
                if request.httpMethod == "POST" {
                    writes += 1
                    if mode == .permissionDenied { return try response([String: String](), code: 403, status: 403) }
                    if mode == .businessError { return try response([String: String](), code: 50001) }
                    body = try JSONSerialization.jsonObject(with: Self.requestBody(request)) as! [String: Any]
                    if body["guid"] as? String != "track-guid" { failures.append("Wrong mutation identity") }
                    if mode == .lostWriteResponse { throw URLError(.networkConnectionLost) }
                    return try response(NSNull())
                }
                reads += 1
                var track: [String: Any] = ["guid": mode == .wrongTrack ? "wrong" : "track-guid", "title": "Old title", "coverId": "track_original-cover",
                    "album": ["guid": "old-album", "name": "Remote album"], "artists": [["guid": "artist-a", "name": "Artist A"], ["guid": "artist-b", "name": "Artist B"]],
                    "genres": [["guid": "rock", "name": "Rock"]], "year": 2020, "trackNo": 1, "discNo": 1]
                if mode == .missingIDs { track["artists"] = [["name": "Artist A"]] }
                if !body.isEmpty && mode != .mismatchedReadback {
                    for key in ["title", "year", "trackNo", "discNo"] { track[key] = body[key] }
                    track["album"] = ["guid": "created-album", "name": body["album"] as? String ?? ""]
                    track["artists"] = (body["artistGUIDs"] as? [String] ?? []).map { ["guid": $0, "name": ["new-artist": "New artist", "artist-a": "Artist A", "artist-b": "Artist B"][$0] ?? $0] }
                    track["genres"] = (body["genreGUIDs"] as? [String] ?? []).map { ["guid": $0, "name": ["rock": "Rock", "jazz": "Jazz", "new-genre": "Uncatalogued genre"][$0] ?? $0] }
                    if let coverID = body["coverId"] as? String { track["coverId"] = coverID }
                }
                return try response(["track": track, "audioSpec": [:]])
            default: throw URLError(.badURL)
            }
        }
    }

    /// 只认最简单的单文件 multipart：一个 part、`name="file"`、带 filename。
    private static func multipartFile(_ body: Data, boundary: String, field: String) -> (filename: String, data: Data)? {
        let head = Data("--\(boundary)\r\n".utf8)
        let tail = Data("\r\n--\(boundary)--\r\n".utf8)
        guard body.starts(with: head), body.suffix(tail.count).elementsEqual(tail) else { return nil }
        let inner = body.dropFirst(head.count).dropLast(tail.count)
        guard let separator = inner.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headers = String(decoding: inner[inner.startIndex..<separator.lowerBound], as: UTF8.self)
        guard headers.contains("Content-Disposition: form-data; name=\"\(field)\"; filename=\""),
              let filenameStart = headers.range(of: "filename=\""),
              let filenameEnd = headers[filenameStart.upperBound...].firstIndex(of: "\"") else { return nil }
        return (String(headers[filenameStart.upperBound..<filenameEnd]), Data(inner[separator.upperBound...]))
    }

    private static func signatureMatches(_ header: String, request: URLRequest, signed: Data) -> Bool {
        let fields = Dictionary(uniqueKeysWithValues: header.components(separatedBy: "&").compactMap { pair -> (String, String)? in
            let parts = pair.components(separatedBy: "=")
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        })
        guard let nonce = fields["nonce"], let timestamp = fields["timestamp"].flatMap(Int64.init), let url = request.url else { return false }
        let expected = FnMusicAPIProtocol.authxHeader(
            method: request.httpMethod ?? "POST", path: FnMusicAPIProtocol.authxPath(for: url),
            queryItems: [], bodyData: signed, nonce: nonce, timestampMilliseconds: timestamp)
        return expected == header
    }

    private static func requestBody(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            result.append(buffer, count: count)
        }
        return result
    }
}

private final class FnMusicTagHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: FnMusicTagHTTPFixture] = [:]
    static func register(_ fixture: FnMusicTagHTTPFixture) { lock.withLock { fixtures[fixture.host] = fixture } }
    static func remove(host: String) { _ = lock.withLock { fixtures.removeValue(forKey: host) } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasPrefix("fnmusic-tags-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let fixture = Self.lock.withLock({ Self.fixtures[url.host ?? ""] }) else { return }
        do {
            let (status, data) = try fixture.response(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private actor DeliveredServerPlaylists {
    private(set) var ids: [String] = []

    func append(_ playlist: ServerPlaylist) {
        ids.append(playlist.id)
    }
}
