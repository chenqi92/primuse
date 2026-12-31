import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class FolderTopologyRebuildRegressionTests: XCTestCase {
    /// 用户场景复现:
    /// 1. 有声书源(Audiobookshelf)配置 3 条线路,关闭「自动刷新」;
    /// 2. 手动选中一条反代线路扫描入库,且扫描中某本书详情展开超时被跳过(`catalogDriftObserved == true`);
    /// 3. 随后重新开启「自动切换线路」(`selectedRoute = nil`);
    /// 4. 之后模拟打开 App 触发 `resumePendingScans` + `startFolderTopologyRebuildsIfNeeded`,
    ///    验证目录拓扑已在首轮落盘并随线路切换迁移作用域,启动时不再莫名反复自动刷新库。
    func testAudiobookshelfDriftedManualProxyScanThenAutoRouteSwitchDoesNotRescanOnAppOpen() async throws {
        let proxyRouteID = UUID()
        let backupProxyRouteID = UUID()
        let source = MusicSource(
            id: "abs-three-routes",
            name: "有声书库",
            type: .audiobookshelf,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.20", port: 13_378, useSsl: false),
                additionalEndpoints: [
                    SourceConnectionAlternative(
                        id: proxyRouteID,
                        endpoint: SourceConnectionEndpoint(host: "abs-proxy-a.example.com", port: 443, useSsl: true)
                    ),
                    SourceConnectionAlternative(
                        id: backupProxyRouteID,
                        endpoint: SourceConnectionEndpoint(host: "abs-proxy-b.example.com", port: 8_443, useSsl: true)
                    ),
                ],
                selectedRoute: .alternative(proxyRouteID)
            ),
            username: "listener",
            authType: .apiKey
        ).projectingPreferredConnectionForLegacy()

        let fixture = try makeAudiobookshelfFixture(source: source, reportsDrift: true)

        // 手动在反代线路上刷新库(未开自动刷新)
        XCTAssertTrue(fixture.scan.scanSource(
            fixture.currentSource(),
            sourceManager: fixture.manager,
            library: fixture.library,
            sourceStore: fixture.store
        ))
        await fixture.scan.waitForActiveScansToComplete()
        let scanCountAfterManual = await fixture.connector.scanInvocationCount
        XCTAssertEqual(scanCountAfterManual, 1)
        XCTAssertNotNil(fixture.currentSource().lastScannedAt)
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: source.id).isEmpty)
        XCTAssertFalse(SourceSyncFolderTopologyPolicy.requiresRebuild(
            sourceType: .audiobookshelf,
            state: fixture.scan.syncStates[source.id]
        ))

        // 切回「自动切换路线」(selectedRoute = nil)
        SourceRouteNaming.select(
            nil,
            sourceID: source.id,
            sourceStore: fixture.store,
            sourceManager: fixture.manager,
            scanService: fixture.scan
        )
        try await settleMainQueue()
        XCTAssertNil(fixture.currentSource().effectiveConnectionConfiguration?.effectiveSelectedRoute)
        XCTAssertFalse(SourceSyncFolderTopologyPolicy.requiresRebuild(
            sourceType: .audiobookshelf,
            state: fixture.scan.syncStates[source.id]
        ))

        // 模拟多次重新打开 App / 回到前台:既不该有断点续扫,也不该触发拓扑重建深扫
        for _ in 0..<3 {
            fixture.scan.resumePendingScans(
                context: .foregroundResume,
                sourceManager: fixture.manager,
                library: fixture.library,
                sourceStore: fixture.store,
                scraperService: nil
            )
            fixture.scan.startFolderTopologyRebuildsIfNeeded(
                sourceManager: fixture.manager,
                library: fixture.library,
                sourceStore: fixture.store,
                scraperService: nil
            )
            try await settleMainQueue()
            XCTAssertFalse(fixture.scan.hasActiveScans)
        }

        let finalScanCount = await fixture.connector.scanInvocationCount
        XCTAssertEqual(finalScanCount, 1)
    }

    /// 自动选路或网络瞬态失败留下退避中的检查点时,`startFolderTopologyRebuildsIfNeeded`
    /// 必须遵守 `canAutomaticallyResume` 退避窗口,不能用 `.deep` 抹掉退避计数器并在每次打开 App 时重扫。
    func testTopologyRebuildHonorsCheckpointBackoffAndEscalatesNonPagedServerRetryDelay() async throws {
        let source = MusicSource(
            id: "abs-backoff",
            name: "有声书库",
            type: .audiobookshelf,
            host: "abs.example.com",
            port: 443,
            useSsl: true,
            username: "listener",
            authType: .apiKey
        )
        let fixture = try makeAudiobookshelfFixture(source: source, reportsDrift: false, failsScan: true)
        // 先放入一章已有曲目且不写 syncState,模拟升级或历史缺失目录拓扑
        fixture.library.addSongs(
            [
                Song(
                    id: "abs-ch-1",
                    title: "第一章",
                    albumTitle: "远湾纪事",
                    artistName: "刘试文",
                    fileFormat: .m4a,
                    filePath: "/items/book-1/tracks/0.m4b",
                    sourceID: source.id
                ),
            ],
            affectedSourceIDs: [source.id]
        )

        // 首次前台拓扑重建启动并因线路不可达失败 → 记第 1 次失败退避
        fixture.scan.startFolderTopologyRebuildsIfNeeded(
            sourceManager: fixture.manager,
            library: fixture.library,
            sourceStore: fixture.store,
            scraperService: nil
        )
        try await waitUntil { fixture.scan.checkpoints[source.id]?.automaticResumeFailureCount == 1 }
        await fixture.scan.waitForActiveScansToComplete()
        let firstCheckpoint = try XCTUnwrap(fixture.scan.checkpoints[source.id])
        XCTAssertEqual(firstCheckpoint.automaticResumeFailureCount, 1)
        XCTAssertFalse(firstCheckpoint.canAutomaticallyResume(at: Date()))
        let attemptsAfterFirstFailure = await fixture.connector.scanInvocationCount
        XCTAssertEqual(attemptsAfterFirstFailure, 1)

        // 退避窗口内再次打开 App:resumePendingScans 与 startFolderTopologyRebuildsIfNeeded 都不得重扫或清零退避计数
        fixture.scan.resumePendingScans(
            context: .foregroundResume,
            sourceManager: fixture.manager,
            library: fixture.library,
            sourceStore: fixture.store,
            scraperService: nil
        )
        fixture.scan.startFolderTopologyRebuildsIfNeeded(
            sourceManager: fixture.manager,
            library: fixture.library,
            sourceStore: fixture.store,
            scraperService: nil
        )
        try await settleMainQueue()
        XCTAssertFalse(fixture.scan.hasActiveScans)
        XCTAssertEqual(fixture.scan.checkpoints[source.id]?.automaticResumeFailureCount, 1)
        let attemptsDuringBackoff = await fixture.connector.scanInvocationCount
        XCTAssertEqual(attemptsDuringBackoff, 1)

        // 模拟退避到期后的下一次自动重试仍失败:非分页整库源(Audiobookshelf)失败计数必须递增到 2,而不是被重置回 1
        fixture.scan.checkpoints[source.id]?.automaticResumeAfter = Date.distantPast
        fixture.scan.resumePendingScans(
            context: .foregroundResume,
            sourceManager: fixture.manager,
            library: fixture.library,
            sourceStore: fixture.store,
            scraperService: nil
        )
        try await waitUntil { fixture.scan.checkpoints[source.id]?.automaticResumeFailureCount == 2 }
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertEqual(fixture.scan.checkpoints[source.id]?.automaticResumeFailureCount, 2)
    }

    /// 前台自动开始的扫描切到后台时，场景代码因为在放歌把它留着；翻到下一页「新开扫描」的条件不满足也要接着扫完。
    func testRunningAutomaticScanFinishesAfterTheStartConditionsLapse() async throws {
        let fixture = try makeAudiobookshelfFixture(
            source: MusicSource(id: "running", name: "Shelf", type: .audiobookshelf, host: "abs.invalid"), reportsDrift: false)
        var startChecks = 0
        fixture.scan.automaticServerCatalogWorkAllowedHandler = { _ in startChecks += 1; return startChecks == 1 }
        var continued: [Bool] = []
        fixture.scan.automaticScanContinuationHandler = { startedByUser, isRunning in
            continued.append(isRunning)
            return isRunning && !startedByUser
        }
        XCTAssertTrue(fixture.scan.scanSource(
            fixture.currentSource(), snapshotExecutionContext: .foregroundResume, sourceManager: fixture.manager,
            library: fixture.library, sourceStore: fixture.store, requestsContinuedProcessing: false))
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertNotNil(fixture.currentSource().lastScannedAt)
        XCTAssertEqual(fixture.scan.scanStates[fixture.sourceID]?.canResume ?? false, false)
        XCTAssertFalse(continued.isEmpty)
        XCTAssertTrue(continued.allSatisfy { $0 })
    }

    /// 资源条件不允许时照旧停下，留着断点，并在前台排好下一次再看。
    func testRunningAutomaticScanStillStopsWhenResourcesRunOut() async throws {
        let fixture = try makeAudiobookshelfFixture(
            source: MusicSource(id: "limited", name: "Shelf", type: .audiobookshelf, host: "abs.invalid"), reportsDrift: false)
        var startChecks = 0
        fixture.scan.automaticServerCatalogWorkAllowedHandler = { _ in startChecks += 1; return startChecks == 1 }
        fixture.scan.automaticScanContinuationHandler = { _, _ in false }
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.scan.scanSource(
            fixture.currentSource(), snapshotExecutionContext: .foregroundResume, sourceManager: fixture.manager,
            library: fixture.library, sourceStore: fixture.store, requestsContinuedProcessing: false))
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertNil(fixture.currentSource().lastScannedAt)
        XCTAssertEqual(fixture.scan.scanStates[fixture.sourceID]?.canResume, true)
        fixture.scan.scheduleForegroundRevisit(at: Date(), targets: ScanResumeTargets(
            sourceManager: fixture.manager, library: fixture.library, sourceStore: fixture.store))
        XCTAssertNotNil(fixture.scan.deferredForegroundResumeTask)
    }

    /// 一个源等着人重新登录、另一个可以续：续扫、后台唤醒、目录重建和「过一会儿再看」都不许顺手带上前一个；
    /// 定时那次重新排上之后也一样。用户自己点「继续扫描」照常。
    func testUnattendedResumesNeverPickUpASourceWaitingForThePerson() async throws {
        let now = Date()
        let fixture = try await makeResumeFixture([
            "signin": now.addingTimeInterval(-200), "ready": nil, "backoff": now.addingTimeInterval(900),
        ])
        defer { fixture.scan.cancelAllActiveScans() }
        fixture.scan.sceneHistory.scanNeedsPerson("signin")
        XCTAssertEqual(fixture.scan.checkpoints["signin"]?.canAutomaticallyResume(at: now), true, "its backoff already ran out")

        fixture.scan.checkpoints["backoff"]?.automaticResumeAfter = Date().addingTimeInterval(1)
        fixture.resume()
        XCTAssertNotNil(fixture.scan.deferredForegroundResumeTask, "the source in backoff is looked at again")
        try await waitUntil { fixture.lastScanned("ready") && fixture.lastScanned("backoff") }
        await fixture.scan.waitForActiveScansToComplete()
        fixture.resume()
        fixture.resume(context: .background)
        fixture.scan.rearmForegroundRevisit()
        XCTAssertNil(fixture.scan.deferredForegroundResumeTask, "nothing is left that may run by itself")
        fixture.library.addSongs([Song(id: "kept", title: "雾港", fileFormat: .mp3, filePath: "/kept", sourceID: "signin")],
                                 affectedSourceIDs: ["signin"])
        fixture.scan.startFolderTopologyRebuildsIfNeeded(sourceManager: fixture.manager, library: fixture.library,
                                                         sourceStore: fixture.store, scraperService: nil)
        await fixture.scan.folderTopologyRebuildTask?.value
        try await settleMainQueue()
        XCTAssertFalse(fixture.scan.hasActiveScans)
        XCTAssertFalse(fixture.scan.hasResumableScanWork)
        let counts = await fixture.counts()
        XCTAssertEqual(counts, ["signin": 0, "ready": 1, "backoff": 1])
        XCTAssertEqual(fixture.scan.scanStates["signin"]?.canResume, true, "its progress is kept for the person")

        XCTAssertTrue(fixture.scan.scanSource(try XCTUnwrap(fixture.store.source(id: "signin")), sourceManager: fixture.manager,
                                              library: fixture.library, sourceStore: fixture.store))
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertTrue(fixture.lastScanned("signin"))
        XCTAssertFalse(fixture.scan.sceneHistory.needsPerson.contains("signin"))
    }

    func testAWaitingSourceIsLeftOutOfTheNextWakeDate() async throws {
        let now = Date()
        let fixture = try await makeResumeFixture([
            "signin": now.addingTimeInterval(300), "backoff": now.addingTimeInterval(900),
        ])
        fixture.scan.sceneHistory.scanNeedsPerson("signin")
        let wake = try XCTUnwrap(fixture.scan.nextAutomaticResumeDate(at: now, sourceStore: fixture.store))
        XCTAssertEqual(wake.timeIntervalSince(now), 900, accuracy: 2)
        fixture.scan.sceneHistory.scanNeedsPerson("backoff")
        XCTAssertNil(fixture.scan.nextAutomaticResumeDate(at: now, sourceStore: fixture.store))
    }

    /// 真的被拒绝登录：退避过了也不再拿旧密码去试；新凭据落盘后照旧自己续。
    func testRejectedSignInWaitsUntilNewCredentialsAreSaved() async throws {
        let fixture = try await makeResumeFixture(["signin": nil], failure: SourceError.authenticationFailed)
        defer { fixture.scan.cancelAllActiveScans() }
        fixture.resume()
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertTrue(fixture.scan.sceneHistory.needsPerson.contains("signin"))
        fixture.scan.checkpoints["signin"]?.automaticResumeAfter = .distantPast
        fixture.resume()
        await fixture.scan.waitForActiveScansToComplete()
        var counts = await fixture.counts()
        XCTAssertEqual(counts, ["signin": 1])

        NotificationCenter.default.post(name: .primuseSourceCredentialsDidCommit, object: nil, userInfo: ["sourceID": "signin"])
        XCTAssertTrue(fixture.scan.hasResumableScanWork)
        fixture.resume()
        await fixture.scan.waitForActiveScansToComplete()
        counts = await fixture.counts()
        XCTAssertEqual(counts, ["signin": 2])
        let saved = await fixture.scan.persistCheckpoints(force: true)?.value
        XCTAssertEqual(saved, true)
    }

    func testFailedCatalogStaysStoppedAfterRelaunchUntilManualScanOrRepair() async throws {
        let fixture = try await makeResumeFixture(["signin": nil], failure: .authenticationFailed)
        fixture.resume()
        await fixture.scan.waitForActiveScansToComplete()
        fixture.scan.checkpoints["signin"]?.automaticResumeAfter = .distantPast
        let saved = await fixture.scan.persistCheckpoints(force: true)?.value
        XCTAssertEqual(saved, true)

        let connector = StubAudiobookshelfConnector(sourceID: "signin", reportsDrift: false, failsScan: false)
        let relaunched = finishingAtTeardown(ScanService(
            fileManager: TopologyTestFileManager(root: fixture.root), connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        ))
        relaunched.automaticScansAllowed = { true }
        await relaunched.whenStartupStateReady()
        XCTAssertTrue(relaunched.scanStates["signin"]?.canResume == true)
        XCTAssertFalse(relaunched.hasResumableScanWork)
        let source = try XCTUnwrap(fixture.store.source(id: "signin"))
        for context in [BaiduSnapshotExecutionContext.foregroundResume, .background] {
            relaunched.resumePendingScans(context: context, sourceManager: fixture.manager, library: fixture.library,
                                         sourceStore: fixture.store, scraperService: nil)
            await relaunched.waitForActiveScansToComplete()
        }
        let automatic = await connector.scanInvocationCount
        XCTAssertEqual(automatic, 0)
        XCTAssertTrue(relaunched.scanSource(source, sourceManager: fixture.manager, library: fixture.library,
                                            sourceStore: fixture.store, requestsContinuedProcessing: false))
        await relaunched.waitForActiveScansToComplete()
        let manual = await connector.scanInvocationCount
        XCTAssertEqual(manual, 1)
        XCTAssertNil(relaunched.checkpoints["signin"])
        XCTAssertTrue(fixture.lastScanned("signin"))
    }

    // MARK: - Fixture

    private struct ResumeFixture {
        let root: URL
        let connectors: [String: StubAudiobookshelfConnector]
        let scan: ScanService
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager

        @MainActor func resume(context: BaiduSnapshotExecutionContext = .foregroundResume) {
            scan.resumePendingScans(context: context, sourceManager: manager, library: library,
                                    sourceStore: store, scraperService: nil)
        }

        @MainActor func lastScanned(_ id: String) -> Bool { store.source(id: id)?.lastScannedAt != nil }

        @MainActor func counts() async -> [String: Int] {
            var result: [String: Int] = [:]
            for (id, connector) in connectors { result[id] = await connector.scanInvocationCount }
            return result
        }
    }

    /// 每个源都有一份停在半路的自动扫描断点，存在盘上由 `ScanService` 自己读回来；值是退避到什么时候，nil 是没在退避。
    private func makeResumeFixture(_ backoffs: [String: Date?], failure: SourceError? = nil) async throws -> ResumeFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanResume-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("Primuse")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"), publishesKeychainOptOuts: false)
        var connectors: [String: StubAudiobookshelfConnector] = [:]
        var checkpoints: [String: ScanCheckpoint] = [:]
        for (id, resumeAfter) in backoffs {
            let source = MusicSource(id: id, name: id, type: .audiobookshelf, host: "\(id).invalid")
            store.add(source)
            connectors[id] = StubAudiobookshelfConnector(sourceID: id, reportsDrift: false,
                                                         failsScan: failure != nil, failure: failure)
            var checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(
                existing: nil, directories: ["/"], mode: .automatic,
                scopeFingerprint: ScanService.scopeFingerprint(for: source, directories: ["/"]))
            if let resumeAfter {
                checkpoint = checkpoint.recordingAutomaticResumeFailure(at: Date().addingTimeInterval(-500))
                checkpoint.automaticResumeAfter = resumeAfter
            }
            checkpoints[id] = checkpoint
        }
        try ScanCheckpointFileStore.writeSnapshot(checkpoints, to: directory.appendingPathComponent("scan-checkpoints.json"))
        let stubs = connectors
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let scan = finishingAtTeardown(ScanService(
            fileManager: TopologyTestFileManager(root: root),
            connectorProvider: { source in stubs[source.id]! },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        ))
        scan.automaticScansAllowed = { true }
        await scan.whenStartupStateReady()
        let manager = SourceManager(sourcesProvider: { [] })
        scan.sceneHistory.resumeTargets = ScanResumeTargets(sourceManager: manager, library: library, sourceStore: store)
        return ResumeFixture(root: root, connectors: stubs, scan: scan, library: library, store: store, manager: manager)
    }

    private struct AudiobookshelfFixture {
        let sourceID: String
        let connector: StubAudiobookshelfConnector
        let scan: ScanService
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager

        @MainActor func currentSource() -> MusicSource {
            store.source(id: sourceID)!
        }
    }

    private func makeAudiobookshelfFixture(
        source: MusicSource,
        reportsDrift: Bool,
        failsScan: Bool = false
    ) throws -> AudiobookshelfFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TopologyRebuild-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let connector = StubAudiobookshelfConnector(
            sourceID: source.id,
            reportsDrift: reportsDrift,
            failsScan: failsScan
        )
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let store = SourcesStore(
            storageDirectoryURL: root.appendingPathComponent("sources"),
            publishesKeychainOptOuts: false
        )
        store.add(source)
        let scan = finishingAtTeardown(ScanService(
            fileManager: TopologyTestFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { diagnosedSource, _ in
                SourceDiagnosticReport(source: diagnosedSource, startedAt: Date(), checks: [])
            },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        ))
        scan.automaticScansAllowed = { true }
        let manager = SourceManager(sourcesProvider: { [source] })
        return AudiobookshelfFixture(
            sourceID: source.id,
            connector: connector,
            scan: scan,
            library: library,
            store: store,
            manager: manager
        )
    }

    private func settleMainQueue() async throws {
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(condition())
    }
}

private final class TopologyTestFileManager: FileManager, @unchecked Sendable {
    let root: URL

    init(root: URL) {
        self.root = root
        super.init()
    }

    override func urls(
        for directory: FileManager.SearchPathDirectory,
        in domainMask: FileManager.SearchPathDomainMask
    ) -> [URL] {
        [root]
    }
}

private actor StubAudiobookshelfConnector: SongScanningConnector, CatalogDriftReportingConnector {
    let sourceID: String
    private let reportsDrift: Bool
    private let failsScan: Bool
    private let failure: SourceError?
    private var observedDrift = false
    private(set) var scanInvocationCount = 0

    init(sourceID: String, reportsDrift: Bool, failsScan: Bool, failure: SourceError? = nil) {
        self.failure = failure
        self.sourceID = sourceID
        self.reportsDrift = reportsDrift
        self.failsScan = failsScan
    }

    func connect() async throws {}
    func disconnect() async {}

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        [
            RemoteFileItem(
                name: "有声书",
                path: "/libraries/lib-1/有声书",
                isDirectory: true,
                size: 0,
                modifiedDate: nil
            ),
        ]
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        scanInvocationCount += 1
        if failsScan {
            if let failure { throw failure }
            throw URLError(.cannotConnectToHost)
        }
        observedDrift = reportsDrift
        let song = Song(
            id: "\(sourceID)-book-1-ch-1",
            title: "第一章 雾港初晴",
            albumTitle: "远湾纪事",
            artistName: "刘试文",
            duration: 1_800,
            fileFormat: .m4a,
            filePath: "/items/book-1/tracks/0.m4b",
            sourceID: sourceID,
            fileSize: 32_000_000
        )
        let location = ConnectorLibraryFolderHierarchy.location(
            rootStableID: "audiobookshelf:library:lib-1",
            rootDisplayName: "有声书",
            providerFilePath: nil,
            fallbackComponents: [
                ConnectorLibraryFolderComponent(stableID: "author:liushiwen", displayName: "刘试文"),
                ConnectorLibraryFolderComponent(stableID: "item:book-1", displayName: "远湾纪事"),
            ]
        )
        return AsyncThrowingStream { continuation in
            continuation.yield(
                ConnectorScannedSong(
                    song: song,
                    displayName: "第一章 雾港初晴.m4b",
                    titleMetadataInspected: true,
                    folderLocation: location
                )
            )
            continuation.finish()
        }
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        .init { $0.finish() }
    }

    func takeCatalogDriftObservation() -> Bool {
        defer { observedDrift = false }
        return observedDrift
    }

    func localURL(for path: String) async throws -> URL {
        throw SourceError.fileNotFound(path)
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        .init { $0.finish() }
    }
}
