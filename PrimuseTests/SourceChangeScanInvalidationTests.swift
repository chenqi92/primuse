import CloudKit
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 改完目录后的深度重扫要活到收尾, 删除对账才做得成。iCloud 拉回来的那份
/// 一模一样的源记录以前会让 ScanService 把它半路取消, 被取消勾选的目录里的歌
/// 也就一直留在资料库里。
@MainActor
final class SourceChangeScanInvalidationTests: XCTestCase {
    func testDeferredStartupPublishesPersistedFoldersWithoutAnEmptyWrite() async throws {
        let fixture = try deferredStartupFixture()
        var readyWhenAnnounced = [Bool]()
        fixture.scan.folderHierarchyChangeHandler = { [weak scan = fixture.scan] in readyWhenAnnounced.append(scan?.isStartupStateReady == true) }
        XCTAssertFalse(fixture.scan.isStartupStateReady)
        XCTAssertTrue(fixture.scan.libraryFolderSyncIndex(for: "source").isEmpty)

        await fixture.scan.whenStartupStateReady()
        XCTAssertTrue(fixture.scan.isStartupStateReady)
        XCTAssertEqual(fixture.scan.libraryFolderSyncIndex(for: "source")["/Music/song.flac"]?.songIDs, ["song"])
        XCTAssertGreaterThan(fixture.scan.folderHierarchyRevision, 0)
        XCTAssertTrue(readyWhenAnnounced.last == true, "folders skipped while the state was loading are published once it is ready")
        // 旧的整份文件迁成了每个源各自的文件,两个源都在、内容不变,没有被空状态盖掉。
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.path))
        let directory = SourceSyncStateDirectory.directory(forLegacySnapshot: fixture.url)
        let persisted = SourceSyncStateDirectory.loadDirectory(directory, removesOrphans: false).states
        XCTAssertEqual(Set(persisted.keys), ["source", "untouched"])
        XCTAssertEqual(persisted["source"]?.index["/Music/song.flac"]?.songIDs, ["song"])
        XCTAssertEqual(persisted["untouched"]?.scopeFingerprint, "saved")
    }

    func testSourceEditBeforeStartupPublicationCannotResurrectOldFolders() async throws {
        let fixture = try deferredStartupFixture()
        var edited = MusicSource(id: "source", name: "NAS", type: .webdav)
        edited.extraConfig = "[\"/Other\"]"
        post(edited, origin: "local")
        await fixture.scan.whenStartupStateReady()
        XCTAssertTrue(fixture.scan.libraryFolderSyncIndex(for: "source").isEmpty)
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: "untouched").isEmpty)
        // 旧的整份文件启动时已迁成每个源各自的文件,作废只删掉那一个源的。
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.path))
        let directory = SourceSyncStateDirectory.directory(forLegacySnapshot: fixture.url)
        try await waitUntil {
            let states = SourceSyncStateDirectory.loadDirectory(directory, removesOrphans: false).states
            return states["source"] == nil && states["untouched"] != nil
        }
    }

    private func deferredStartupFixture() throws -> (scan: ScanService, url: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("Primuse")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let item = SourceSyncIndexedItem(
            stableKey: "/Music/song.flac", path: "/Music/song.flac", parentPath: "/Music",
            isDirectory: false, songIDs: ["song"], size: 100, modifiedDate: nil, revision: nil
        )
        let states = Dictionary(uniqueKeysWithValues: ["source", "untouched"].map {
            ($0, SourceSyncState(sourceID: $0, scopeFingerprint: "saved", index: [item.stableKey: item]))
        })
        let url = directory.appendingPathComponent("source-sync-states.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(states).write(to: url)
        let scan = ScanService(fileManager: ScanFixtureFileManager(root: root), defersSyncStateLoading: true)
        return (scan, url)
    }

    func testUserCancelledScanWaitsForManualResume() async throws {
        let fixture = try makeFixture(pausedPaths: ["/Music"])
        XCTAssertTrue(fixture.start())
        try await fixture.waitUntilConnectorIsWaiting()
        fixture.scan.cancelScan(for: fixture.source.id, automaticallyResumes: false)
        XCTAssertEqual(fixture.scan.scanStates[fixture.source.id]?.canResume, true)
        XCTAssertFalse(fixture.scan.hasResumableScanWork)
        fixture.scan.resumePendingScans(
            sourceManager: fixture.manager, library: fixture.library, sourceStore: fixture.store, scraperService: nil
        )
        XCTAssertNotEqual(fixture.scan.scanStates[fixture.source.id]?.isScanning, true)
        XCTAssertFalse(fixture.scan.scanSource(
            fixture.source, snapshotExecutionContext: .foregroundResume,
            sourceManager: fixture.manager, library: fixture.library, sourceStore: fixture.store
        ))
        XCTAssertTrue(fixture.start())
        XCTAssertEqual(fixture.scan.scanStates[fixture.source.id]?.isScanning, true)
        fixture.scan.cancelScan(for: fixture.source.id)
        XCTAssertTrue(fixture.scan.hasResumableScanWork)
        await fixture.connector.release()
    }

    func testRecoveryLaunchKeepsInterruptedScanUntilAutomaticScanningIsAllowed() async throws {
        let fixture = try makeFixture(pausedPaths: ["/Music"])
        XCTAssertTrue(fixture.start())
        try await fixture.waitUntilConnectorIsWaiting()
        fixture.scan.cancelScan(for: fixture.source.id)
        XCTAssertTrue(fixture.scan.hasResumableScanWork)
        fixture.scan.automaticScansAllowed = { false }
        for context: BaiduSnapshotExecutionContext in [.foregroundResume, .background] {
            fixture.scan.resumePendingScans(context: context, sourceManager: fixture.manager,
                library: fixture.library, sourceStore: fixture.store, scraperService: nil)
            XCTAssertFalse(fixture.scan.scanSource(fixture.source, snapshotExecutionContext: context,
                sourceManager: fixture.manager, library: fixture.library, sourceStore: fixture.store))
        }
        XCTAssertFalse(fixture.scan.hasActiveScans)
        XCTAssertFalse(fixture.scan.hasResumableScanWork)
        XCTAssertEqual(fixture.scan.scanStates[fixture.source.id]?.canResume, true)
        fixture.scan.automaticScansAllowed = { true }
        fixture.scan.resumePendingScans(sourceManager: fixture.manager, library: fixture.library,
            sourceStore: fixture.store, scraperService: nil)
        XCTAssertTrue(fixture.scan.hasActiveScans)
        await fixture.connector.release()
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertFalse(fixture.scan.hasResumableScanWork)
    }

    func testUnchangedSourceRowKeepsRunningScanAndItsCheckpoint() async throws {
        let fixture = try makeFixture(pausedPaths: ["/Music"])
        XCTAssertTrue(fixture.start())
        try await fixture.waitUntilConnectorIsWaiting()
        let row = try XCTUnwrap(fixture.store.source(id: fixture.source.id))

        // 与本机行一字不差的记录从云端回来: 扫描与检查点都要留着。
        post(row, origin: "remote")
        try await settle()
        XCTAssertEqual(fixture.scan.scanStates[row.id]?.isScanning, true)
        // 取消后能续扫, 说明检查点没有被那条通知清掉。
        fixture.scan.cancelScan(for: row.id)
        XCTAssertEqual(fixture.scan.scanStates[row.id]?.canResume, true)
        await fixture.connector.release()
    }

    func testChangedDirectoryScopeStillCancelsRunningScan() async throws {
        let fixture = try makeFixture(pausedPaths: ["/Music"])
        XCTAssertTrue(fixture.start())
        try await fixture.waitUntilConnectorIsWaiting()
        var edited = try XCTUnwrap(fixture.store.source(id: fixture.source.id))
        edited.extraConfig = MusicSource.encodeScannedDirectories(["/Other"], into: edited.extraConfig, type: edited.type)

        post(edited, origin: "remote")
        try await waitUntil { fixture.scan.scanStates[edited.id]?.isScanning != true }
        XCTAssertFalse(fixture.scan.hasResumableScanWork)
        await fixture.connector.release()
    }

    func testRenameKeepsTheCheckpointButAnAddressEditDropsIt() async throws {
        let fixture = try makeFixture(pausedPaths: ["/Music"])
        var resumedSourceIDs: [String] = []
        fixture.scan.contentNeutralEditResumeHandler = { resumedSourceIDs.append($0) }
        XCTAssertTrue(fixture.start())
        try await fixture.waitUntilConnectorIsWaiting()

        // 改名: 正在跑的扫描照旧取消, 检查点换到新作用域下留着并请求续扫。
        fixture.store.update(fixture.source.id) { $0.name = "Renamed" }
        try await waitUntil { fixture.scan.scanStates[fixture.source.id]?.isScanning != true }
        let renamed = try XCTUnwrap(fixture.store.source(id: fixture.source.id))
        XCTAssertEqual(fixture.scan.checkpoints[renamed.id]?.scopeFingerprint,
                       ScanService.scopeFingerprint(for: renamed, directories: ["/Music"]))
        try await waitUntil { resumedSourceIDs == [renamed.id] }

        // 改了地址可能是换了一台服务器: 半截进度不能拼到另一份曲库上。
        fixture.store.update(fixture.source.id) { $0.host = "nas.example.com" }
        try await waitUntil { !fixture.scan.hasResumableScanWork }
        await fixture.connector.release()
    }

    func testUnchangedSourceRowKeepsCommittedFolderTopology() async throws {
        let fixture = try makeFixture(pausedPaths: [])
        XCTAssertTrue(fixture.start())
        try await waitUntil { fixture.store.source(id: fixture.source.id)?.lastScannedAt != nil }
        let row = try XCTUnwrap(fixture.store.source(id: fixture.source.id))
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: row.id).isEmpty)

        post(row, origin: "remote")
        try await settle()
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: row.id).isEmpty)

        var edited = row
        edited.extraConfig = MusicSource.encodeScannedDirectories(["/Other"], into: edited.extraConfig, type: edited.type)
        post(edited, origin: "remote")
        try await settle()
        XCTAssertTrue(fixture.scan.libraryFolderSyncIndex(for: row.id).isEmpty)
    }

    func testRouteOnlyLocalEditKeepsFolderTopologyUnderTheNewScope() async throws {
        let fixture = try makeFixture(pausedPaths: [])
        XCTAssertTrue(fixture.start())
        try await waitUntil { fixture.store.source(id: fixture.source.id)?.lastScannedAt != nil }
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: fixture.source.id).isEmpty)

        // 给 NAS 换一个访问地址：内容没变，目录层级不能空到下次扫描。
        fixture.store.update(fixture.source.id) { $0.host = "nas.example.com" }
        try await settle()
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: fixture.source.id).isEmpty)

        // 同步状态已经换成新行的作用域：这一行从云端回来时不再被当成作用域变了。
        let edited = try XCTUnwrap(fixture.store.source(id: fixture.source.id))
        post(edited, origin: "remote")
        try await settle()
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: fixture.source.id).isEmpty)
    }

    /// 换地址后紧接着改扫描目录，中间不让出主线程：换地址排队的那次保存不能在作废之后把旧层级写回内存或磁盘。
    func testDirectoryEditRightAfterRouteEditIsNotUndoneByTheQueuedSave() async throws {
        let fixture = try makeFixture(pausedPaths: [])
        let id = fixture.source.id
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        let kept = Song(id: "kept", title: "Kept", fileFormat: .flac, filePath: "/Music/Sub/kept.flac", sourceID: id)
        fixture.library.addSongs([kept], affectedSourceIDs: [id])
        let legacy = fixture.root.appendingPathComponent("Primuse/source-sync-states.json")
        let directory = SourceSyncStateDirectory.directory(forLegacySnapshot: legacy)
        func persisted() -> SourceSyncState? { SourceSyncStateDirectory.loadDirectory(directory, removesOrphans: false).states[id] }

        // 只换地址：层级留着，磁盘上也换到新地址的作用域。
        fixture.store.update(id) { $0.host = "nas.example.com" }
        let scope = ScanService.scopeFingerprint(for: try XCTUnwrap(fixture.store.source(id: id)), directories: ["/Music"])
        try await waitUntil { persisted()?.scopeFingerprint == scope }
        XCTAssertEqual(persisted()?.index.isEmpty, false)

        fixture.store.update(id) { $0.host = "nas2.example.com" }
        fixture.store.update(id) {
            $0.extraConfig = MusicSource.encodeScannedDirectories(["/Other"], into: $0.extraConfig, type: $0.type)
        }
        try await waitUntil { persisted() == nil }
        try await settle()
        XCTAssertNil(persisted())
        XCTAssertTrue(fixture.scan.libraryFolderSyncIndex(for: id).isEmpty)
        XCTAssertEqual(fixture.library.songs.map(\.id), ["kept"])
    }

    func testLocalDirectoryEditStillDropsFolderTopology() async throws {
        let fixture = try makeFixture(pausedPaths: [])
        XCTAssertTrue(fixture.start())
        try await waitUntil { fixture.store.source(id: fixture.source.id)?.lastScannedAt != nil }
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: fixture.source.id).isEmpty)

        fixture.store.update(fixture.source.id) {
            $0.extraConfig = MusicSource.encodeScannedDirectories(["/Other"], into: $0.extraConfig, type: $0.type)
        }
        try await settle()
        XCTAssertTrue(fixture.scan.libraryFolderSyncIndex(for: fixture.source.id).isEmpty)
    }

    func testRemoteEchoOfLocalRowNeitherNotifiesNorRewritesIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SourceEcho-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = SourcesStore(storageDirectoryURL: root)
        store.add(MusicSource(id: "source", name: "NAS", type: .webdav, extraConfig: "[\"/Music\"]"))
        let stored = try XCTUnwrap(store.source(id: "source"))

        var notifications = 0
        let token = NotificationCenter.default.addObserver(forName: .primuseSourcesDidChange, object: nil, queue: nil) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        // CloudKit 载荷去掉了设备本地字段; 拉回来时会用本地值补回, 结果与本地行相等。
        var echo = stored
        echo.lastScannedAt = nil
        echo.songCount = 0
        echo.deviceId = nil
        store.upsertFromRemote(echo)
        XCTAssertEqual(notifications, 0)
        XCTAssertEqual(store.source(id: "source"), stored)

        // 别的设备真改过的记录照常落地并广播。
        var edited = echo
        edited.name = "NAS on the Mac"
        edited.modifiedAt = stored.modifiedAt.addingTimeInterval(1)
        store.upsertFromRemote(edited)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(store.source(id: "source")?.name, "NAS on the Mac")
    }

    /// 只有本机新建的源记为「本机建的」:首扫靠它决定要不要先等别的设备的结果。
    func testOnlySourcesAddedOnThisDeviceCountAsCreatedHere() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SourceCreated-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = SourcesStore(storageDirectoryURL: root)

        store.add(MusicSource(id: "added", name: "NAS", type: .webdav))
        try store.addDurably(MusicSource(id: "durable", name: "SMB", type: .smb))
        store.upsertFromRemote(MusicSource(id: "remote", name: "From the Mac", type: .webdav))
        XCTAssertEqual(store.sourceIDsCreatedThisRun, ["added", "durable"])
        XCTAssertEqual(store.sourceIDsCreatedOnThisDevice, ["added", "durable"])

        // 别的设备先同步过来的源,本机再走 add 保存也不算新建。
        var edited = try XCTUnwrap(store.source(id: "remote"))
        edited.name = "Renamed"
        store.add(edited)
        XCTAssertEqual(store.sourceIDsCreatedOnThisDevice, ["added", "durable"])

        // 首扫前被关掉的下次启动还认得,但不算那次运行建的;扫完过一次的不再记。
        store.updateLocal("added") { $0.lastScannedAt = Date() }
        let relaunched = SourcesStore(storageDirectoryURL: root)
        XCTAssertEqual(relaunched.sourceIDsCreatedOnThisDevice, ["durable"])
        XCTAssertTrue(relaunched.sourceIDsCreatedThisRun.isEmpty)
    }

    // MARK: - Helpers

    private func post(_ source: MusicSource, origin: String) {
        NotificationCenter.default.post(name: .primuseSourcesDidChange, object: nil, userInfo: ["ids": [source.id], "sources": [source.id: source], "origin": origin])
    }

    /// 给挂在主队列上的观察者一个运行的机会。
    private func settle() async throws {
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private struct Fixture {
        let root: URL
        let source: MusicSource
        let connector: PausableScanConnector
        let scan: ScanService
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager

        @MainActor func start() -> Bool {
            scan.scanSource(source, sourceManager: manager, library: library, sourceStore: store)
        }

        func waitUntilConnectorIsWaiting() async throws {
            let deadline = Date().addingTimeInterval(5)
            while await !connector.isWaiting, Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let isWaiting = await connector.isWaiting
            XCTAssertTrue(isWaiting)
        }
    }

    private func makeFixture(
        pausedPaths: Set<String>, sourceType: MusicSourceType = .webdav,
        directories: [String] = ["/Music"], listings: [String: [RemoteFileItem]]? = nil
    ) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SourceChangeScan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(
            id: "source", name: "NAS", type: sourceType, host: "192.168.0.50",
            extraConfig: MusicSource.encodeScannedDirectories(directories, into: nil, type: sourceType)
        )
        let connector = PausableScanConnector(pausedPaths: pausedPaths, listings: listings)
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        addTeardownBlock { @MainActor in
            await library.waitForCatalogMirror()
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
            await withCheckedContinuation { finished in SourceCacheReclamationQueue.enqueue { finished.resume() } }
        }
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        let scan = ScanService(
            fileManager: ScanFixtureFileManager(root: root), connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        )
        // This fixture starts in normal mode even when its XCTest host previously entered recovery.
        scan.automaticScansAllowed = { true }
        return Fixture(
            root: root, source: source, connector: connector, scan: scan, library: library, store: store,
            manager: SourceManager(sourcesProvider: { [] })
        )
    }

    func testScopeEditingDraftToggleRoundTripDoesNotInvalidateSyncState() async throws {
        let fixture = try makeFixture(pausedPaths: [], sourceType: .baiduPan, directories: ["/15.音频"], listings: [
            "/15.音频": [RemoteFileItem(name: "故宫", path: "/15.音频/故宫", isDirectory: true, size: 0, modifiedDate: nil)],
            "/15.音频/故宫": [RemoteFileItem(name: "01.ape", path: "/15.音频/故宫/01.ape", isDirectory: false, size: 100, modifiedDate: nil)],
        ])
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        let revisionBefore = fixture.scan.folderHierarchyRevision
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: fixture.source.id).isEmpty)

        let model = SourceFilesModel(sourceID: fixture.source.id)
        model.beginScopeEditing(directories: fixture.source.scannedDirectories)
        model.updateScopeEditingDraft([])
        model.updateScopeEditingDraft(["/15.音频"])
        let edit = try XCTUnwrap(model.endScopeEditing())
        XCTAssertTrue(SourceDirectorySelectionPolicy.selectionsEqual(edit.baseline, edit.draft, for: .baiduPan))
        XCTAssertEqual(fixture.scan.folderHierarchyRevision, revisionBefore)
        XCTAssertFalse(fixture.scan.libraryFolderSyncIndex(for: fixture.source.id).isEmpty)
    }

    func testFolderRescanWithoutPriorSyncStatePreservesSiblingFolderNamesAndLinksNewSubfolder() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BaiduFolderRescan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(
            id: "baidu", name: "百度网盘", type: .baiduPan,
            extraConfig: MusicSource.encodeScannedDirectories(["/15.音频"], into: nil, type: .baiduPan)
        )
        let connector = SnapshotFolderRescanConnector(listings: [
            "/15.音频/故宫": [RemoteFileItem(name: "CD1", path: "/15.音频/故宫/CD1", isDirectory: true, size: 0, modifiedDate: nil)],
            "/15.音频/故宫/CD1": [RemoteFileItem(name: "01.ape", path: "/15.音频/故宫/CD1/01.ape", isDirectory: false, size: 100, modifiedDate: nil)],
        ])
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        let scan = ScanService(
            fileManager: ScanFixtureFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        let manager = SourceManager(sourcesProvider: { [] })
        let sibling = Song(id: "sib", title: "Sib", fileFormat: .flac, filePath: "/15.音频/古典/track.flac", sourceID: source.id)
        let oldSong = Song(id: "old", title: "Old", fileFormat: .ape, filePath: "/15.音频/故宫/01.ape", sourceID: source.id)
        library.addSongs([sibling, oldSong], affectedSourceIDs: [source.id])
        XCTAssertTrue(scan.libraryFolderSyncIndex(for: source.id).isEmpty)

        XCTAssertTrue(scan.rescanFolder(
            of: source,
            request: SourceFolderRescanRequest(directoryCandidates: ["/15.音频/故宫", "/15.音频", "/"]),
            sourceManager: manager, library: library, sourceStore: store
        ))
        await scan.waitForActiveScansToComplete()

        let syncIndex = scan.libraryFolderSyncIndex(for: source.id)
        let dirNames = Dictionary(uniqueKeysWithValues: syncIndex.values.filter(\.isDirectory).map { ($0.path, $0.displayName) })
        XCTAssertEqual(dirNames["/15.音频/古典"] ?? nil, "古典")
        XCTAssertEqual(dirNames["/15.音频/故宫"] ?? nil, "故宫")
        XCTAssertEqual(dirNames["/15.音频/故宫/CD1"] ?? nil, "CD1")

        let descriptor = LibraryFolderSourceDescriptor(
            sourceID: source.id, displayName: "百度网盘", scanRoots: ["/15.音频"], pathSemantics: .hierarchical
        ).attachingProviderHierarchy(syncIndex: syncIndex, rootDisplayNames: [:], usesIndexedRoots: false)
        let folderIndex = LibraryFolderIndexBuilder.build(sources: [descriptor], songs: library.songs)
        let rootID = LibraryFolderNodeID(sourceID: source.id, kind: .scanRoot, normalizedRelativePath: "/15.音频")
        let topNames = Set(folderIndex.children(of: rootID).compactMap(\.displayName))
        XCTAssertEqual(topNames, ["古典", "故宫"])
        XCTAssertTrue(folderIndex.children(of: rootID).allSatisfy { $0.displayName != nil })
    }
}

private actor SnapshotFolderRescanConnector: ResumableSnapshotMusicSourceConnector {
    let sourceID = "baidu"
    let listings: [String: [RemoteFileItem]]
    init(listings: [String: [RemoteFileItem]]) { self.listings = listings }
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] { listings[path] ?? [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func initialSnapshotMarker(for roots: [String]) async throws -> [String: String] { ["snapshot": "v1"] }
    func snapshotChanges(
        from state: SourceSyncState, roots: [String], rootIdentities: [SourceSyncRootIdentity],
        resumeState: BaiduSnapshotResumeState?, budget: BaiduSnapshotRefreshBudget,
        progress: @escaping @Sendable (BaiduSnapshotResumeState, SourceSyncTelemetry) async -> Void
    ) async throws -> IncrementalSourceChanges {
        IncrementalSourceChanges(cursors: state.cursors, changedParentPaths: [], deletedStableKeys: [], requiresDeepScan: true)
    }
}

/// 一棵两层的目录树: 选中的根下有一个子目录, 扫完之后同步状态里才有目录行。
private actor PausableScanConnector: MusicSourceConnector {
    let sourceID = "source"
    let pausedPaths: Set<String>
    let listings: [String: [RemoteFileItem]]?
    private(set) var isWaiting = false
    private var released = false

    init(pausedPaths: Set<String>, listings: [String: [RemoteFileItem]]? = nil) {
        self.pausedPaths = pausedPaths
        self.listings = listings
    }
    func release() { released = true }
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        if pausedPaths.contains(path) {
            isWaiting = true
            while !released { try await Task.sleep(for: .milliseconds(10)) }
        }
        if let listings { return listings[path] ?? [] }
        guard path == "/Music" else { return [] }
        return [RemoteFileItem(name: "Sub", path: "/Music/Sub", isDirectory: true, size: 0, modifiedDate: nil)]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

/// #155：Navidrome 上删了文件、服务端扫过一次之后 `getScanStatus.lastScan` 就停住了。以前
/// 删除证词按它去重，之后每次完整走查都算同一份证词，提示「下一次扫描再次确认」却永远确认不了。
@MainActor
final class ServerCatalogDeletionScanTests: XCTestCase {
    func testInterruptedCatalogResumesInBackgroundThroughAllPages() async throws {
        let fixture = try makeFixture(songCount: 2_501)
        await fixture.connector.configurePaging(preferred: 2_000, cap: nil)
        XCTAssertTrue(fixture.scan.scanSource(fixture.source, sourceManager: fixture.manager,
                                             library: fixture.library, sourceStore: fixture.store))
        fixture.scan.cancelScan(for: fixture.source.id, automaticallyResumes: true)
        await fixture.scan.waitForActiveScansToComplete()

        var resourcesAllowWork = false
        var contexts: [BaiduSnapshotExecutionContext] = []
        fixture.scan.automaticServerCatalogWorkAllowedHandler = { context in
            contexts.append(context)
            return resourcesAllowWork && context == .background
        }
        fixture.scan.resumePendingScans(context: .background, sourceManager: fixture.manager,
                                        library: fixture.library, sourceStore: fixture.store,
                                        scraperService: nil)
        XCTAssertFalse(fixture.scan.hasActiveScans)
        XCTAssertTrue(fixture.scan.scanStates[fixture.source.id]?.canResume == true)

        resourcesAllowWork = true
        fixture.scan.resumePendingScans(context: .background, sourceManager: fixture.manager,
                                        library: fixture.library, sourceStore: fixture.store,
                                        scraperService: nil)
        await fixture.scan.waitForActiveScansToComplete()
        await fixture.library.waitForPendingIndex()
        XCTAssertEqual(fixture.songIDs().count, 2_501)
        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.failureMessage)
        XCTAssertGreaterThan(contexts.count, 3)
        XCTAssertTrue(contexts.allSatisfy { $0 == .background })
    }

    func testLargeAndCappedPagesCommitTheCompleteCatalog() async throws {
        for cap in [nil, 500] as [Int?] {
            let fixture = try makeFixture(songCount: 2_501)
            await fixture.connector.configurePaging(preferred: 2_000, cap: cap)
            try await fixture.scanOnce()
            XCTAssertEqual(fixture.songIDs().count, 2_501)
            let requests = await fixture.connector.pageRequests
            XCTAssertTrue(requests.allSatisfy { $0.size == 2_000 })
            XCTAssertTrue(requests.contains { $0.offset == 2_501 })
            XCTAssertEqual(requests.filter { $0.offset == 0 }.count, 2)
        }
    }

    func testLaterCompleteWalkUnderTheSameScanMarkerRemovesTheDeletedSong() async throws {
        let fixture = try makeFixture(songCount: 3)
        try await fixture.scanOnce()
        XCTAssertEqual(fixture.songIDs(), ["song-000", "song-001", "song-002"])

        await fixture.connector.remove(["song-002"])
        try await fixture.scanOnce()
        // 标记不变，小量缺席仍由一次完整、未漂移的走查确认。
        XCTAssertEqual(fixture.songIDs(), ["song-000", "song-001"])
        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.reconciliationMessage)

        try await fixture.scanOnce()
        XCTAssertEqual(fixture.songIDs(), ["song-000", "song-001"])
    }

    /// 提交那一步赶上目录一时答不了(为配置变更冻结着读取或替换写入未追平使 `songLookup()` 暂时为 nil):
    /// 等它,不把整轮扫描报成「音乐源响应异常」。
    func testCommitWaitsOutAMomentInWhichTheCatalogCannotAnswer() async throws {
        let fixture = try makeFixture(songCount: 3)
        XCTAssertEqual(LibraryCatalogReaderError.unavailable.errorDescription, String(localized: "library_preparing"))
        let pendingWrites = try XCTUnwrap(fixture.library.catalogHost?.pendingWrites)
        let barrierRev: Int64 = 999_999
        pendingWrites.bindReplacement(throughSequence: pendingWrites.lastSequence, storeRevision: barrierRev)
        XCTAssertNil(fixture.scan.scanCatalogLookup(fixture.library))
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        defer {
            pendingWrites.catalogMirrored(storeRevision: barrierRev)
            MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            pendingWrites.catalogMirrored(storeRevision: barrierRev)
            MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        }
        try await fixture.scanOnce()
        XCTAssertEqual(fixture.songIDs(), ["song-000", "song-001", "song-002"])
    }

    func testMassDisappearanceIsHeldThenRemovedByLaterCompleteWalks() async throws {
        let fixture = try makeFixture(songCount: 100)
        try await fixture.scanOnce()
        await fixture.connector.remove(Set((40..<100).map(Self.songID)))

        try await fixture.scanOnce()
        XCTAssertEqual(fixture.songIDs().count, 100)
        XCTAssertNotNil(fixture.scan.scanStates[fixture.source.id]?.reconciliationMessage)

        try await fixture.scanOnce()
        XCTAssertEqual(fixture.songIDs().count, 100)
        XCTAssertNotNil(fixture.scan.scanStates[fixture.source.id]?.reconciliationMessage)

        try await fixture.scanOnce()
        XCTAssertEqual(fixture.songIDs().count, 40)
        // 删完了，卡片上不能再挂「少了 0 首」。
        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.reconciliationMessage)
    }

    func testImmediateRemovalDeletesOnTheFirstCompleteWalk() async throws {
        let fixture = try makeFixture(songCount: 100)
        fixture.scan.serverCatalogRemovalModeHandler = { _ in .immediate }
        try await fixture.scanOnce()
        await fixture.connector.remove(Set((40..<100).map(Self.songID)))

        try await fixture.scanOnce()
        XCTAssertEqual(fixture.songIDs().count, 40)
        XCTAssertNil(fixture.scan.scanStates[fixture.source.id]?.reconciliationMessage)
    }

    func testCatalogCompletionDoesNotWaitForServerExtras() async throws {
        let fixture = try makeFixture(songCount: 3)
        var lifecyclePublished = false
        var extraStarted = false
        var extraFinished = false
        var release: CheckedContinuation<Void, Never>?
        fixture.scan.successfulSourceScanHandler = { _, _ in lifecyclePublished = true }
        fixture.scan.serverFavoriteSyncHandler = { _, fence in
            extraStarted = true
            await withCheckedContinuation { release = $0 }
            if fence() { extraFinished = true }
        }
        try await fixture.scanOnce()
        XCTAssertTrue(lifecyclePublished)
        XCTAssertFalse(fixture.scan.hasActiveScans)
        XCTAssertEqual(fixture.songIDs().count, 3)
        for _ in 0..<400 where !extraStarted { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(extraStarted)
        XCTAssertFalse(extraFinished)
        release?.resume()
        for _ in 0..<400 where !extraFinished { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(extraFinished)
    }

    func testPagedScanCommitsAlbumEnrichmentBeforePublishingCompletion() async throws {
        let fixture = try makeFixture(songCount: 3)
        await fixture.connector.enableAlbumEnrichment()
        try await fixture.scanOnce()
        XCTAssertEqual(fixture.library.songs.count, 3)
        for song in fixture.library.songs {
            XCTAssertEqual(song.albumArtistName, "Various Artists")
            XCTAssertEqual(song.serverAlbumDateAdded, Date(timeIntervalSince1970: 100))
            XCTAssertEqual(song.serverLibraryID, "books")
        }
    }

    func testUnchangedPagedRescanDoesNotInvalidateSearchOrRepublishSongs() async throws {
        let fixture = try makeFixture(songCount: 1_200)
        try await fixture.scanOnce()
        let searchRevision = fixture.library.searchRevision
        let collectionRevision = fixture.library.visibleSongCollectionRevision
        let songs = fixture.library.songs

        try await fixture.scanOnce()

        XCTAssertEqual(fixture.library.songs, songs)
        XCTAssertEqual(fixture.library.searchRevision, searchRevision)
        XCTAssertEqual(fixture.library.visibleSongCollectionRevision, collectionRevision)
        XCTAssertEqual(fixture.store.source(id: fixture.source.id)?.songCount, 1_200)
    }

    private static func songID(_ index: Int) -> String {
        String(format: "song-%03d", index)
    }

    private struct Fixture {
        let source: MusicSource
        let connector: StillScanMarkerCatalogConnector
        let scan: ScanService
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager

        @MainActor func scanOnce() async throws {
            XCTAssertTrue(scan.scanSource(source, sourceManager: manager, library: library, sourceStore: store))
            await scan.waitForActiveScansToComplete()
            await library.waitForPendingIndex()
            XCTAssertNil(scan.scanStates[source.id]?.failureMessage)
        }

        @MainActor func songIDs() -> [String] {
            library.songs.filter { $0.sourceID == source.id }.map(\.id).sorted()
        }
    }

    private func makeFixture(songCount: Int) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerCatalogDeletion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: "navidrome", name: "Navidrome", type: .navidrome, host: "192.168.0.60")
        let connector = StillScanMarkerCatalogConnector(
            sourceID: source.id,
            songIDs: (0..<songCount).map(Self.songID)
        )
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        let scan = ScanService(
            fileManager: ScanFixtureFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in
                SourceDiagnosticReport(source: source, startedAt: Date(), checks: [])
            }
        )
        // 收尾的歌单/收藏同步也走这个假连接器：它没有歌单能力，不会去连真的地址。
        return Fixture(
            source: source, connector: connector, scan: scan, library: library, store: store,
            manager: SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        )
    }
}

/// Navidrome 式的 `search3` 分页目录。扫描标记照 `lastScan|count` 拼：删歌之后服务端扫过
/// 一次，数目变了一回，此后一直不动。
private actor StillScanMarkerCatalogConnector: ResumablePagedSongCatalogConnector, ServerCatalogEnrichingConnector {
    private var enrichAlbums = false
    private var enrichmentID: UUID?
    func enableAlbumEnrichment() { enrichAlbums = true }
    func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws { enrichmentID = scanID }
    func finishCatalogEnrichment(scanID: UUID, progress: (@Sendable (Int) async -> Void)?) async throws -> ServerCatalogEnrichment? {
        guard enrichAlbums, enrichmentID == scanID else { return nil }
        await progress?(1)
        return ServerCatalogEnrichment(albums: ["album": .init(id: "album", artist: "Various Artists", created: Date(timeIntervalSince1970: 100), libraryID: "books")])
    }
    func endCatalogEnrichment(scanID: UUID) async { if enrichmentID == scanID { enrichmentID = nil } }
    let sourceID: String
    private var songIDs: [String]
    private var preferredWidth = 500
    private var responseCap: Int?
    private(set) var pageRequests: [(offset: Int, size: Int)] = []

    func configurePaging(preferred: Int, cap: Int?) {
        preferredWidth = preferred
        responseCap = cap
    }
    func preferredSongCatalogPageSize() async throws -> Int { preferredWidth }

    init(sourceID: String, songIDs: [String]) {
        self.sourceID = sourceID
        self.songIDs = songIDs
    }

    func remove(_ removed: Set<String>) { songIDs.removeAll { removed.contains($0) } }
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func stableSongCatalogRevision() async throws -> String? { "2026-10-01T08:00:00Z|\(songIDs.count)" }

    func expectedSongCatalogCount() async throws -> Int? { songIDs.count }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage { try await songCatalogPage(from: path, offset: offset, pageSize: preferredWidth) }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        pageRequests.append((offset, pageSize))
        guard offset < songIDs.count else {
            return PagedSongCatalogPage(songs: [], itemIDs: [], nextOffset: nil)
        }
        let window = Array(songIDs[offset..<min(offset + min(pageSize, responseCap ?? pageSize), songIDs.count)])
        let songs = window.map { id -> ConnectorScannedSong in
            let song = Song(id: id, title: "Song \(id)", fileFormat: .flac,
                            filePath: "/fixture/\(id).flac", sourceID: sourceID,
                            serverCatalogAlbum: enrichAlbums ? .init(id: "album", taggedArtist: nil) : nil)
            return ConnectorScannedSong(song: song, displayName: song.title, titleMetadataInspected: true)
        }
        return PagedSongCatalogPage(
            songs: songs,
            itemIDs: window,
            nextOffset: SubsonicCatalogPagingPolicy.nextOffset(
                currentOffset: offset, receivedCount: window.count, pageSize: pageSize,
                continuesAfterShortPage: preferredWidth > 500
            )
        )
    }
}

private final class ScanFixtureFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory,
                       in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
}

@MainActor
final class LargeLibraryBackfillCursorTests: XCTestCase {
    private func input(_ songs: [Song], limit: Int, spoken: Set<String> = []) -> MetadataBackfillService.BatchSelectionInput {
        .init(songs: songs, limit: limit, scopedSourceID: nil, allowedSourceIDs: nil,
            sourceIDs: ["files"], bareOnlySourceIDs: ["files"], disabledSourceIDs: [],
            manuallyReadingSongIDs: [], pendingFlushSongIDs: [], failedSongIDs: [],
            sourceIssueSongIDs: [], sessionGivenUpIDs: [], transientFailureCounts: [:],
            sourceTransientFailureCounts: [:], artworkGivenUpIDs: [], titleCheckedIDs: [],
            albumArtistCheckedIDs: [], albumArtistUnconfirmedIDs: [], artistCheckedIDs: [],
            incompleteSongIDs: [], spokenWordSongIDs: spoken)
    }

    func testHundredThousandRowsAdvanceWithoutReselectingTheCompletedPrefix() {
        let songs = (0..<100_000).map {
            Song(id: String($0), title: "Track", fileFormat: .flac, filePath: "/Music/\($0).flac", sourceID: "files")
        }
        var cursor = MetadataBackfillService.BatchSelectionCursor()
        var visited: Set<String> = []
        let snapshot = input(songs, limit: 128)
        while cursor.priority < 3 {
            let batch = MetadataBackfillService.selectBatch(snapshot, cursor: &cursor)
            for song in batch { XCTAssertTrue(visited.insert(song.id).inserted) }
        }
        XCTAssertEqual(visited.count, songs.count)
    }

    func testCursorPreservesMusicBeforeBooksAndRestartsAfterReorder() {
        let songs = (0..<6).map {
            Song(id: String($0), title: "Track", fileFormat: .flac, filePath: "/\($0).flac", sourceID: "files")
        }
        var cursor = MetadataBackfillService.BatchSelectionCursor()
        let snapshot = input(songs, limit: 2, spoken: ["0", "1"])
        XCTAssertEqual(MetadataBackfillService.selectBatch(snapshot, cursor: &cursor).map(\.id), ["2", "3"])
        XCTAssertEqual(MetadataBackfillService.selectBatch(snapshot, cursor: &cursor).map(\.id), ["4", "5"])
        XCTAssertEqual(MetadataBackfillService.selectBatch(snapshot, cursor: &cursor).map(\.id), ["0", "1"])
        cursor = MetadataBackfillService.BatchSelectionCursor()
        _ = MetadataBackfillService.selectBatch(input(songs, limit: 2), cursor: &cursor)
        XCTAssertEqual(MetadataBackfillService.selectBatch(input(Array(songs.reversed()), limit: 2), cursor: &cursor).map(\.id), ["5", "4"])
    }
}

/// 音乐源按设备启用、按源关闭 iCloud 同步:SourcesStore 与快照合并这两处接线。
@MainActor
final class SourceDeviceSettingsTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourceDeviceSettings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func uniqueID(_ name: String) -> String {
        "device-settings-\(name)-\(UUID().uuidString)"
    }

    func testUpgradeKeepsEveryEnableChoiceAndRemoteEditsNeverFlipIt() throws {
        let root = try makeDirectory()
        let onID = uniqueID("on")
        let offID = uniqueID("off")
        let store = SourcesStore(storageDirectoryURL: root)
        store.add(MusicSource(id: onID, name: "On", type: .webdav))
        store.add(MusicSource(id: offID, name: "Off", type: .webdav, isEnabled: false))
        // 升级前的安装没有设备设置文件。
        let settingsURL = root.appendingPathComponent(MusicSourceDeviceSettings.fileName)
        try FileManager.default.removeItem(at: settingsURL)

        let upgraded = SourcesStore(storageDirectoryURL: root)
        XCTAssertEqual(upgraded.source(id: onID)?.isEnabled, true)
        XCTAssertEqual(upgraded.source(id: offID)?.isEnabled, false)
        XCTAssertEqual(upgraded.deviceSettings.entries[offID]?.syncedIsEnabled, false)
        XCTAssertTrue(upgraded.syncsViaICloud(onID))
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsURL.path))

        // 本机停用:不改修改时间,通知标成只在这台设备上。
        let before = try XCTUnwrap(upgraded.source(id: onID))
        var origins: [String] = []
        let token = NotificationCenter.default.addObserver(forName: .primuseSourcesDidChange, object: nil, queue: nil) { note in
            origins.append((note.userInfo?["origin"] as? String) ?? "")
        }
        defer { NotificationCenter.default.removeObserver(token) }
        upgraded.setEnabledOnThisDevice(onID, false)
        XCTAssertEqual(origins, [SourcesStore.deviceOnlyChangeOrigin])
        XCTAssertEqual(upgraded.source(id: onID)?.isEnabled, false)
        XCTAssertEqual(upgraded.source(id: onID)?.modifiedAt, before.modifiedAt)
        // 往 iCloud 写的仍是同步值。
        let disabledRow = try XCTUnwrap(upgraded.source(id: onID))
        XCTAssertTrue(upgraded.cloudPayload(for: disabledRow).isEnabled)

        // 别的设备改名并启用:名字跟着变,这台设备的停用不变。
        var remote = before
        remote.name = "Renamed elsewhere"
        remote.isEnabled = true
        remote.modifiedAt = before.modifiedAt.addingTimeInterval(60)
        upgraded.upsertFromRemote(remote)
        XCTAssertEqual(upgraded.source(id: onID)?.name, "Renamed elsewhere")
        XCTAssertEqual(upgraded.source(id: onID)?.isEnabled, false)

        // 还没升级的设备把它停用了:同步值跟着变,本机的选择不变;本机再启用,往外写的仍是同步值。
        var remoteDisabled = remote
        remoteDisabled.isEnabled = false
        remoteDisabled.modifiedAt = remote.modifiedAt.addingTimeInterval(60)
        upgraded.upsertFromRemote(remoteDisabled)
        XCTAssertEqual(upgraded.deviceSettings.entries[onID]?.syncedIsEnabled, false)
        upgraded.setEnabledOnThisDevice(onID, true)
        let enabledRow = try XCTUnwrap(upgraded.source(id: onID))
        XCTAssertTrue(enabledRow.isEnabled)
        XCTAssertFalse(upgraded.cloudPayload(for: enabledRow).isEnabled)

        // 重启后仍是这台设备的选择。
        let relaunched = SourcesStore(storageDirectoryURL: root)
        XCTAssertEqual(relaunched.source(id: onID)?.isEnabled, true)
        XCTAssertEqual(relaunched.source(id: offID)?.isEnabled, false)
    }

    func testOptedOutSourceSetsRemoteChangesAsideUntilSyncIsBackOn() throws {
        let root = try makeDirectory()
        let id = uniqueID("nas")
        let store = SourcesStore(storageDirectoryURL: root, publishesKeychainOptOuts: true)
        store.add(MusicSource(id: id, name: "NAS", type: .webdav))
        let original = try XCTUnwrap(store.source(id: id))

        store.setSyncsViaICloud(false, for: id)
        XCTAssertFalse(store.isCloudSyncEligible(original))
        XCTAssertTrue(SourceCloudSyncOptOutRegistry.isOptedOut(account: id))
        XCTAssertTrue(SourceCloudSyncOptOutRegistry.isOptedOut(
            account: FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: id)
        ))

        var renamed = original
        renamed.name = "Renamed elsewhere"
        renamed.modifiedAt = original.modifiedAt.addingTimeInterval(60)
        store.upsertFromRemote(renamed)
        var deleted = renamed
        deleted.isDeleted = true
        deleted.deletedAt = renamed.modifiedAt.addingTimeInterval(60)
        deleted.modifiedAt = renamed.modifiedAt.addingTimeInterval(60)
        store.upsertFromRemote(deleted)
        // 关着时本机这行一点不动,重启后也还关着。
        XCTAssertEqual(store.source(id: id)?.name, "NAS")
        XCTAssertEqual(store.source(id: id)?.isDeleted, false)
        XCTAssertFalse(SourcesStore(storageDirectoryURL: root).syncsViaICloud(id))

        var uploads: [Bool] = []
        let token = NotificationCenter.default.addObserver(forName: .primuseSourceCloudSyncPreferenceDidChange, object: nil, queue: nil) { note in
            uploads.append((note.userInfo?["uploadsLocal"] as? Bool) ?? false)
        }
        defer { NotificationCenter.default.removeObserver(token) }
        store.setSyncsViaICloud(true, for: id)
        // 关着期间别的设备删了它:按原有规则落到本机「最近删除」,本机不再传回去。
        XCTAssertTrue(store.syncsViaICloud(id))
        XCTAssertEqual(store.source(id: id)?.isDeleted, true)
        XCTAssertEqual(uploads, [false])
        XCTAssertFalse(SourceCloudSyncOptOutRegistry.isOptedOut(account: id))
    }

    func testRejoinUploadsEditsMadeWhileSyncWasOff() async throws {
        let root = try makeDirectory()
        let id = uniqueID("edited")
        let store = SourcesStore(storageDirectoryURL: root)
        store.add(MusicSource(id: id, name: "NAS", type: .webdav))
        store.setSyncsViaICloud(false, for: id)
        try await Task.sleep(for: .milliseconds(20))
        store.update(id) { $0.name = "Edited while off" }

        var uploads: [Bool] = []
        let token = NotificationCenter.default.addObserver(forName: .primuseSourceCloudSyncPreferenceDidChange, object: nil, queue: nil) { note in
            uploads.append((note.userInfo?["uploadsLocal"] as? Bool) ?? false)
        }
        defer { NotificationCenter.default.removeObserver(token) }
        store.setSyncsViaICloud(true, for: id)
        XCTAssertEqual(uploads, [true])
        XCTAssertEqual(store.source(id: id)?.name, "Edited while off")
        let row = try XCTUnwrap(store.source(id: id))
        XCTAssertTrue(store.isCloudSyncEligible(row))
    }

    func testSnapshotRestoreKeepsThisDevicesEnableChoiceAndOptedOutRows() throws {
        let root = try makeDirectory()
        let sharedID = uniqueID("shared")
        let privateID = uniqueID("private")
        let store = SourcesStore(storageDirectoryURL: root)
        store.add(MusicSource(id: sharedID, name: "Shared", type: .webdav))
        store.add(MusicSource(id: privateID, name: "Private", type: .webdav))
        store.setEnabledOnThisDevice(sharedID, false)
        store.setSyncsViaICloud(false, for: privateID)

        var incomingShared = try XCTUnwrap(store.source(id: sharedID))
        incomingShared.isEnabled = true
        incomingShared.name = "Shared renamed"
        incomingShared.modifiedAt = incomingShared.modifiedAt.addingTimeInterval(60)
        var incomingPrivate = try XCTUnwrap(store.source(id: privateID))
        incomingPrivate.name = "Private renamed"
        incomingPrivate.modifiedAt = incomingPrivate.modifiedAt.addingTimeInterval(60)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let record = CKRecord(recordType: "LibrarySnapshot")
        record["sourcesGz"] = (try (encoder.encode([incomingShared, incomingPrivate]) as NSData)
            .compressed(using: .zlib)) as CKRecordValue

        let sync = LibrarySnapshotSync(storageDirectoryURL: root)
        XCTAssertTrue(sync.extractSourcesSnapshot(
            record, to: root.appendingPathComponent("sources.json"), fm: .default
        ))
        let restored = SourcesStore(storageDirectoryURL: root)
        XCTAssertEqual(restored.source(id: sharedID)?.name, "Shared renamed")
        XCTAssertEqual(restored.source(id: sharedID)?.isEnabled, false)
        XCTAssertEqual(restored.source(id: privateID)?.name, "Private")
        XCTAssertFalse(restored.syncsViaICloud(privateID))
    }
}
