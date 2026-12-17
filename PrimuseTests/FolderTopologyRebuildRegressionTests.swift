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

    // MARK: - Fixture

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
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(
            storageDirectoryURL: root.appendingPathComponent("sources"),
            publishesKeychainOptOuts: false
        )
        store.add(source)
        let scan = ScanService(
            fileManager: TopologyTestFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { diagnosedSource, _ in
                SourceDiagnosticReport(source: diagnosedSource, startedAt: Date(), checks: [])
            }
        )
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
    private var observedDrift = false
    private(set) var scanInvocationCount = 0

    init(sourceID: String, reportsDrift: Bool, failsScan: Bool) {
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
