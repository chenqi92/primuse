#if os(macOS)
import AppKit
import Darwin
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LocalVolumeBackupAndExportTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []
    private var bookmarkSourceIDsToCleanUp: [String] = []

    override func tearDown() async throws {
        for library in librariesToCleanUp {
            await library.stopCatalogMirror()
        }
        librariesToCleanUp.removeAll()
        for sourceID in bookmarkSourceIDsToCleanUp {
            LocalBookmarkStore.remove(sourceID: sourceID)
        }
        bookmarkSourceIDsToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directoriesToCleanUp.append(dir)
        return dir
    }

    private func makeTestLibrary(
        in directory: URL,
        startsPreparing: Bool = false
    ) -> MusicLibrary {
        let library = MusicLibrary(
            storageDirectory: directory,
            startsPreparing: startsPreparing,
            catalogMirroring: .enabled(startDelay: .zero)
        )
        librariesToCleanUp.append(library)
        return library
    }

    // MARK: - SRC-P1-3: Atomic overwrite & $TMPDIR cleanup

    func testDeliverExportedFileAtomicallyOverwritesAndPreservesOriginalOnFailure() throws {
        let dir = try makeTempDirectory("wave3-export")
        let tempExport = dir.appendingPathComponent("temp-export.json")
        let destination = dir.appendingPathComponent("backup.json")

        try Data("old-backup".utf8).write(to: destination)
        try Data("new-backup".utf8).write(to: tempExport)

        try PlaylistExporter.deliverExportedFile(from: tempExport, to: destination, removeSource: true)
        XCTAssertEqual(try Data(contentsOf: destination), Data("new-backup".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempExport.path), "Temporary export file must be removed")

        // When copy fails (missing temp export), existing destination must remain completely untouched.
        let missingExport = dir.appendingPathComponent("does-not-exist.json")
        XCTAssertThrowsError(
            try PlaylistExporter.deliverExportedFile(from: missingExport, to: destination, removeSource: true)
        )
        XCTAssertEqual(
            try Data(contentsOf: destination),
            Data("new-backup".utf8),
            "Failed overwrite must never delete the existing destination file"
        )
    }

    // MARK: - SRC-P1-4: Backup isReady guard & catalog error propagation

    func testBackupExportAndConfirmRestoreEnforceLibraryIsReadyGuard() async throws {
        let dir = try makeTempDirectory("wave3-backup-ready")
        let sources = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("sources"))

        let unready = makeTestLibrary(in: dir.appendingPathComponent("unready"), startsPreparing: true)
        XCTAssertFalse(unready.isReady)

        do {
            _ = try await LibraryBackupService.exportFile(library: unready, sourcesStore: sources)
            XCTFail("Expected exportFile to reject unready library")
        } catch LibraryBackupService.BackupError.libraryNotReady {
            // Expected
        }

        // Build a valid backup from a ready library to test restore guards against the unready one.
        let ready = makeTestLibrary(in: dir.appendingPathComponent("ready"), startsPreparing: false)
        await ready.whenReady()
        let testSong = Song(
            id: "s-1", title: "Ready Song", albumTitle: "Album", artistName: "Artist",
            duration: 210, fileFormat: .flac, filePath: "/Ready.flac", sourceID: "src-1", fileSize: 2048
        )
        ready.addSongs([testSong], affectedSourceIDs: ["src-1"])
        await ready.waitForCatalogMirror()
        ready.updateLibraryReview(for: .song("s-1"), rating: 5, comment: "great")
        ready.likeSongs(["s-1"])
        let backup = try await LibraryBackupService.makeBackup(library: ready, sourcesStore: sources)
        let encoded = try backup.encoded()
        XCTAssertEqual(backup.ratings.count, 1)
        XCTAssertEqual(backup.liked.count, 1)

        do {
            _ = try await LibraryBackupService.prepareRestore(data: encoded, library: unready)
            XCTFail("Expected prepareRestore to reject unready library")
        } catch LibraryBackupService.BackupError.libraryNotReady {
            // Expected
        }

        let flow = LibraryBackupFlow()
        flow.export(library: unready, sourcesStore: sources)
        XCTAssertEqual(flow.notice?.message, String(localized: "library_preparing"))
        XCTAssertFalse(flow.isWorking)

        // Confirm restore on an unready library must refuse to mutate it and surface library_preparing.
        let restorePlan = try await LibraryBackupService.prepareRestore(data: encoded, library: ready)
        flow.pendingRestore = restorePlan
        flow.notice = nil
        flow.confirmRestore(overwritingConflicts: true, library: unready)
        XCTAssertNil(flow.pendingRestore)
        XCTAssertEqual(flow.notice?.message, String(localized: "library_preparing"))
        XCTAssertNil(unready.libraryReview(for: .song("s-1")))
    }

    func testPrepareRestorePropagatesCatalogQueryErrorsInsteadOfCreatingPlaceholders() async throws {
        let dir = try makeTempDirectory("wave3-backup-catalog-err")
        let sources = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("sources"))
        let original = makeTestLibrary(in: dir.appendingPathComponent("orig"), startsPreparing: false)
        await original.whenReady()
        let songA = Song(
            id: "orig-1", title: "Shared Title", albumTitle: "Album", artistName: "Artist",
            duration: 195, fileFormat: .flac, filePath: "/Shared.flac", sourceID: "src-1", fileSize: 4096
        )
        original.addSongs([songA], affectedSourceIDs: ["src-1"])
        await original.waitForCatalogMirror()
        original.updateLibraryReview(for: .song("orig-1"), rating: 4, comment: "keep")
        original.likeSongs(["orig-1"])
        let data = try await LibraryBackupService.makeBackup(library: original, sourcesStore: sources).encoded()

        let rebuilt = makeTestLibrary(in: dir.appendingPathComponent("rebuilt"), startsPreparing: false)
        await rebuilt.whenReady()
        let songB = Song(
            id: "rebuilt-1", title: "Shared Title", albumTitle: "Album", artistName: "Artist",
            duration: 195, fileFormat: .flac, filePath: "/Shared.flac", sourceID: "src-2", fileSize: 4096
        )
        rebuilt.addSongs([songB], affectedSourceIDs: ["src-2"])
        await rebuilt.waitForCatalogMirror()

        struct SimulatedCatalogError: Error, Equatable {}

        do {
            _ = try await LibraryBackupService.prepareRestore(
                data: data,
                library: rebuilt,
                catalogQueries: .init(
                    existingSongIDs: { _ in [] },
                    matchingCoreTitles: { _ in throw SimulatedCatalogError() }
                )
            )
            XCTFail("Expected catalog matchingCoreTitles error to propagate")
        } catch is SimulatedCatalogError {
            // Expected: did NOT fall back to candidates = [] and misclassify existing songs as placeholders
        }

        do {
            _ = try await LibraryBackupService.prepareRestore(
                data: data,
                library: rebuilt,
                catalogQueries: .init(
                    existingSongIDs: { _ in throw SimulatedCatalogError() },
                    matchingCoreTitles: { _ in [songB] }
                )
            )
            XCTFail("Expected catalog existingSongIDs error to propagate")
        } catch is SimulatedCatalogError {
            // Expected
        }

        let healthy = try await LibraryBackupService.prepareRestore(data: data, library: rebuilt)
        XCTAssertEqual(healthy.plan.unmatchedTrackCount, 0)
        XCTAssertEqual(healthy.plan.restoresRatingCount, 1)
    }

    // MARK: - SRC-P1-5: exclusiveRename ENOTSUP & EXDEV fallback

    func testExclusiveRenameENOTSUPAndEXDEVFallbacksAndConflictProtection() throws {
        let dir = try makeTempDirectory("wave3-exclusive-rename")

        // 1. File rename on ENOTSUP uses link+unlink fallback.
        let src1 = dir.appendingPathComponent("a.flac")
        let dst1 = dir.appendingPathComponent("a-renamed.flac")
        try Data("track-1".utf8).write(to: src1)
        try LocalFileSource.exclusiveRename(
            from: src1,
            to: dst1,
            renameImpl: { _, _ in errno = ENOTSUP; return -1 }
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: src1.path))
        XCTAssertEqual(try Data(contentsOf: dst1), Data("track-1".utf8))

        // 2. File rename when both renameatx_np and link return ENOTSUP (exFAT/SMB) falls back to moveItem.
        let src2 = dir.appendingPathComponent("b.flac")
        let dst2 = dir.appendingPathComponent("b-renamed.flac")
        try Data("track-2".utf8).write(to: src2)
        try LocalFileSource.exclusiveRename(
            from: src2,
            to: dst2,
            renameImpl: { _, _ in errno = ENOTSUP; return -1 },
            linkImpl: { _, _ in errno = ENOTSUP; return -1 }
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: src2.path))
        XCTAssertEqual(try Data(contentsOf: dst2), Data("track-2".utf8))

        // 3. Directory rename on ENOTSUP falls back to moveItem.
        let srcDir = dir.appendingPathComponent("AlbumA", isDirectory: true)
        let dstDir = dir.appendingPathComponent("AlbumB", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: srcDir.appendingPathComponent("01.flac"))
        try LocalFileSource.exclusiveRename(
            from: srcDir,
            to: dstDir,
            isDirectory: true,
            renameImpl: { _, _ in errno = ENOTSUP; return -1 }
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: srcDir.path))
        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("01.flac")), Data("nested".utf8))

        // 4. EXDEV cross-device fallback moves cleanly.
        let src3 = dir.appendingPathComponent("c.flac")
        let dst3 = dir.appendingPathComponent("c-moved.flac")
        try Data("track-3".utf8).write(to: src3)
        try LocalFileSource.exclusiveRename(
            from: src3,
            to: dst3,
            renameImpl: { _, _ in errno = EXDEV; return -1 }
        )
        XCTAssertEqual(try Data(contentsOf: dst3), Data("track-3".utf8))

        // 5. ENOTSUP when destination already exists throws EEXIST without overwriting.
        let srcConflict = dir.appendingPathComponent("conflict-src.flac")
        let dstExisting = dir.appendingPathComponent("conflict-dst.flac")
        try Data("new".utf8).write(to: srcConflict)
        try Data("existing".utf8).write(to: dstExisting)
        XCTAssertThrowsError(
            try LocalFileSource.exclusiveRename(
                from: srcConflict,
                to: dstExisting,
                renameImpl: { _, _ in errno = ENOTSUP; return -1 },
                linkImpl: { _, _ in errno = ENOTSUP; return -1 }
            )
        ) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EEXIST)
        }
        XCTAssertEqual(try Data(contentsOf: dstExisting), Data("existing".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: srcConflict.path))
    }

    // MARK: - SRC-P1-6: LocalBookmarkStore save, reauthorize, saveReferences, recovery

    func testLocalBookmarkStoreSaveClearsV1ReferencesAndSaveReferencesWorksOnMacOS() throws {
        let dir = try makeTempDirectory("wave3-bookmarks-save")
        let folderA = dir.appendingPathComponent("FolderA", isDirectory: true)
        let folderB = dir.appendingPathComponent("FolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        let sourceID = "wave3-save-clear-\(UUID().uuidString)"
        bookmarkSourceIDsToCleanUp.append(sourceID)

        // On macOS, freshly created / NSOpenPanel URLs return false from startAccessingSecurityScopedResource().
        try LocalBookmarkStore.saveReferences(sourceID: sourceID, selection: try LocalFileSelection([folderA]))
        let refsBefore = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: sourceID))
        XCTAssertEqual(refsBefore.count, 1)
        XCTAssertEqual(
            LocalBookmarkStore.comparablePath(refsBefore[0].url),
            LocalBookmarkStore.comparablePath(folderA)
        )

        // Saving via legacy one-folder save() must clear superseded v1 referencesKey.
        try LocalBookmarkStore.save(sourceID: sourceID, url: folderB)
        XCTAssertNil(UserDefaults.standard.data(forKey: LocalBookmarkStore.referencesKey(for: sourceID)))
        let refsAfter = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: sourceID))
        XCTAssertEqual(refsAfter.count, 1)
        XCTAssertEqual(
            LocalBookmarkStore.comparablePath(refsAfter[0].url),
            LocalBookmarkStore.comparablePath(folderB)
        )
    }

    func testMultiRootReauthorizeSucceedsWhenOneRootBookmarkIsInvalid() throws {
        let dir = try makeTempDirectory("wave3-bookmarks-reauth")
        let rootA = dir.appendingPathComponent("CaféRoot", isDirectory: true)
        let rootB = dir.appendingPathComponent("SecondRoot", isDirectory: true)
        let unrelated = dir.appendingPathComponent("WrongRoot", isDirectory: true)
        for url in [rootA, rootB, unrelated] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        let sourceID = "wave3-multi-reauth-\(UUID().uuidString)"
        bookmarkSourceIDsToCleanUp.append(sourceID)
        try LocalBookmarkStore.saveReferences(sourceID: sourceID, selection: try LocalFileSelection([rootA, rootB]))

        // Corrupt rootA's bookmarkData while retaining stored lastKnownPath.
        let key = LocalBookmarkStore.referencesKey(for: sourceID)
        let encoded = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
        var stored = try JSONDecoder().decode([LocalBookmarkStore.StoredReference].self, from: encoded)
        XCTAssertEqual(stored.count, 2)
        XCTAssertNotNil(stored[0].lastKnownPath)
        stored[0] = LocalBookmarkStore.StoredReference(
            virtualPathComponent: stored[0].virtualPathComponent,
            bookmarkData: Data("corrupted-bookmark".utf8),
            isDirectory: true,
            lastKnownPath: stored[0].lastKnownPath
        )
        UserDefaults.standard.set(try JSONEncoder().encode(stored), forKey: key)
        XCTAssertEqual(LocalBookmarkStore.resolveReferences(sourceID: sourceID)?.isEmpty, true)

        let source = MusicSource(id: sourceID, name: "Multi", type: .local, basePath: nil)
        // Reauthorize with decomposed Unicode path spelling: must match via comparablePath + lastKnownPath.
        let decomposedRootA = URL(
            fileURLWithPath: dir.appendingPathComponent("Cafe\u{0301}Root").path,
            isDirectory: true
        )
        XCTAssertThrowsError(try LocalBookmarkStore.reauthorize(source: source, urls: [unrelated]))
        try LocalBookmarkStore.reauthorize(source: source, urls: [decomposedRootA])

        let recovered = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: sourceID))
        XCTAssertEqual(recovered.count, 2)
        XCTAssertEqual(
            Set(recovered.map { LocalBookmarkStore.comparablePath($0.url) }),
            Set([LocalBookmarkStore.comparablePath(rootA), LocalBookmarkStore.comparablePath(rootB)])
        )
    }

    func testRecoveredFileReferenceRefreshesBookmarkWhileParentFolderScopeIsActive() throws {
        let dir = try makeTempDirectory("wave3-bookmarks-file-recover")
        let folder = dir.appendingPathComponent("Singles", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Track.mp3")
        try Data("audio-bytes".utf8).write(to: file)

        let sourceID = "wave3-file-recover-\(UUID().uuidString)"
        bookmarkSourceIDsToCleanUp.append(sourceID)
        try LocalBookmarkStore.saveReferences(sourceID: sourceID, selection: try LocalFileSelection([file]))
        XCTAssertEqual(try LocalBookmarkStore.grantFolderAccess(sourceID: sourceID, folderURL: folder), 1)

        // Corrupt the individual file's bookmark so resolution must recover via its granted folder.
        let key = LocalBookmarkStore.referencesKey(for: sourceID)
        let encoded = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
        var stored = try JSONDecoder().decode([LocalBookmarkStore.StoredReference].self, from: encoded)
        stored[0] = LocalBookmarkStore.StoredReference(
            virtualPathComponent: stored[0].virtualPathComponent,
            bookmarkData: Data("broken-file-bookmark".utf8),
            isDirectory: false,
            folderBookmarkData: stored[0].folderBookmarkData,
            fileName: stored[0].fileName,
            lastKnownPath: stored[0].lastKnownPath
        )
        UserDefaults.standard.set(try JSONEncoder().encode(stored), forKey: key)

        let resolved = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: sourceID, refreshStaleBookmarks: true))
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(LocalBookmarkStore.comparablePath(resolved[0].url), LocalBookmarkStore.comparablePath(file))

        // Verify the refreshed file bookmark itself is now valid even without folder fallback.
        let refreshedData = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
        let refreshedStored = try JSONDecoder().decode([LocalBookmarkStore.StoredReference].self, from: refreshedData)
        XCTAssertNotEqual(refreshedStored[0].bookmarkData, Data("broken-file-bookmark".utf8))
        XCTAssertNotNil(LocalBookmarkStore.resolve(refreshedStored[0].bookmarkData))
    }

    // MARK: - SRC-P1-7: LocalVolumeLifecycle willUnmount & didWake

    func testWillUnmountStopsWatchersAndReleasesLocalFileSourceRootsWhileDidWakeRecovers() async throws {
        let dir = try makeTempDirectory("wave3-volume-lifecycle")
        let healthyDir = dir.appendingPathComponent("HealthyDrive", isDirectory: true)
        let externalDir = dir.appendingPathComponent("ExternalDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: healthyDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: healthyDir.appendingPathComponent("Keep.mp3"))
        try Data("b".utf8).write(to: externalDir.appendingPathComponent("External.mp3"))

        let healthySource = MusicSource(
            id: "wave3-healthy-\(UUID().uuidString)", name: "Healthy", type: .local,
            basePath: healthyDir.path,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
        )
        let externalSource = MusicSource(
            id: "wave3-external-\(UUID().uuidString)", name: "External", type: .local,
            basePath: externalDir.path,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
        )
        bookmarkSourceIDsToCleanUp.append(contentsOf: [healthySource.id, externalSource.id])
        try LocalBookmarkStore.save(sourceID: healthySource.id, url: healthyDir)
        try LocalBookmarkStore.save(sourceID: externalSource.id, url: externalDir)

        let healthyLocal = LocalFileSource(sourceID: healthySource.id, basePath: healthyDir)
        let externalLocal = LocalFileSource(sourceID: externalSource.id, basePath: externalDir)
        try await healthyLocal.connect()
        try await externalLocal.connect()
        let initialHealthyRoots = await healthyLocal.activeReferenceRootCountForTesting
        let initialExternalRoots = await externalLocal.activeReferenceRootCountForTesting
        XCTAssertEqual(initialHealthyRoots, 1)
        XCTAssertEqual(initialExternalRoots, 1)

        let manager = SourceManager(
            sourcesProvider: { [healthySource, externalSource] },
            connectorFactory: { $0.id == healthySource.id ? healthyLocal : externalLocal }
        )
        let library = makeTestLibrary(in: dir.appendingPathComponent("Library"))
        await library.whenReady()
        let store = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("Sources"))
        store.add(healthySource)
        store.add(externalSource)
        let scan = ScanService(
            fileManager: Wave3TempFileManager(root: dir),
            connectorProvider: { $0.id == healthySource.id ? healthyLocal : externalLocal },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        let service = LocalReferenceRefreshService(
            sourcesStore: store,
            sourceManager: manager,
            library: library,
            scanService: scan,
            scraperService: MusicScraperService(sourceManager: manager, checkpointDirectory: dir),
            automaticRefreshEnabled: { _ in true },
            automaticWorkAllowed: { true }
        )
        service.start()
        defer { service.stop() }

        for _ in 0..<100 where service.presentersBySourceID[healthySource.id] == nil
            || service.presentersBySourceID[externalSource.id] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(service.presentersBySourceID[healthySource.id])
        XCTAssertNotNil(service.eventStreams[healthySource.id])
        XCTAssertNotNil(service.presentersBySourceID[externalSource.id])
        XCTAssertNotNil(service.eventStreams[externalSource.id])

        let healthyPresenterID = try XCTUnwrap(
            service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init)
        )
        let healthyStreamID = try XCTUnwrap(service.eventStreams[healthySource.id].map(ObjectIdentifier.init))

        // Trigger willUnmount while externalDir still exists on disk (as Finder eject does):
        // watcher, FSEventStream, and LocalFileSource.referenceRoots must all release proactively.
        service.handleVolumeChange(kind: .willUnmount, volumeURL: externalDir)
        for _ in 0..<50 where await externalLocal.activeReferenceRootCountForTesting > 0 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertNil(service.presentersBySourceID[externalSource.id])
        XCTAssertNil(service.eventStreams[externalSource.id])
        let externalRootsAfterWillUnmount = await externalLocal.activeReferenceRootCountForTesting
        XCTAssertEqual(externalRootsAfterWillUnmount, 0)
        // Healthy drive remains completely untouched.
        XCTAssertEqual(
            service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init),
            healthyPresenterID
        )
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)
        let healthyRootsAfterWillUnmount = await healthyLocal.activeReferenceRootCountForTesting
        XCTAssertEqual(healthyRootsAfterWillUnmount, 1)

        // Trigger didWake: bumps journal generation and re-probes missing presenters so external recovers.
        let generationBeforeWake = LocalVolumeEventLog.shared.currentGeneration
        service.handleVolumeChange(kind: .woke, volumeURL: nil)
        XCTAssertGreaterThan(LocalVolumeEventLog.shared.currentGeneration, generationBeforeWake)
        for _ in 0..<100 where service.presentersBySourceID[externalSource.id] == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(service.presentersBySourceID[externalSource.id])
        XCTAssertNotNil(service.eventStreams[externalSource.id])
        XCTAssertEqual(
            service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init),
            healthyPresenterID
        )
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)

        // Real NSWorkspace.didWakeNotification and willUnmountNotification wiring.
        let genBeforeNotification = LocalVolumeEventLog.shared.currentGeneration
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertGreaterThan(LocalVolumeEventLog.shared.currentGeneration, genBeforeNotification)

        try await externalLocal.connect()
        let reconnectedRoots = await externalLocal.activeReferenceRootCountForTesting
        XCTAssertEqual(reconnectedRoots, 1)
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.willUnmountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: externalDir]
        )
        for _ in 0..<50 where await externalLocal.activeReferenceRootCountForTesting > 0 {
            try await Task.sleep(for: .milliseconds(15))
        }
        let releasedByNotification = await externalLocal.activeReferenceRootCountForTesting
        XCTAssertEqual(releasedByNotification, 0)
    }

    /// 推出被拒绝(还有 App 开着盘上的文件)时系统不再发通知:盘还在,监听要自己接回来。
    func testRefusedEjectStartsWatchingAgainWithoutARemount() async throws {
        let drive = try await makeWatchedDrive("refused-eject")
        defer { drive.service.stop() }
        drive.service.refusedUnmountCheckDelay = .milliseconds(600)
        drive.service.handleVolumeChange(kind: .willUnmount, volumeURL: drive.folder)
        XCTAssertNil(drive.service.presentersBySourceID[drive.sourceID])
        XCTAssertNil(drive.service.eventStreams[drive.sourceID])
        var released = await drive.local.isReleasedForUnmount
        for _ in 0..<50 where !released {
            try await Task.sleep(for: .milliseconds(2))
            released = await drive.local.isReleasedForUnmount
        }
        XCTAssertTrue(released, "推出期间不能又去占着盘上的文件夹")

        try await waitUntil { drive.service.presentersBySourceID[drive.sourceID] != nil }
        XCTAssertNotNil(drive.service.eventStreams[drive.sourceID])
        XCTAssertTrue(drive.service.unmountPauses.isEmpty)
        try await drive.local.connect()
        let url = try await drive.local.localURL(for: "/01.flac")
        XCTAssertEqual(url.lastPathComponent, "01.flac")
    }

    /// 真的推出了:不去接,等它插回来再接。
    func testEjectedDriveIsWatchedAgainOnlyAfterItReturns() async throws {
        let drive = try await makeWatchedDrive("ejected")
        defer { drive.service.stop() }
        drive.service.refusedUnmountCheckDelay = .milliseconds(100)
        drive.service.handleVolumeChange(kind: .willUnmount, volumeURL: drive.folder)
        let parked = drive.folder.deletingLastPathComponent().appendingPathComponent("Parked", isDirectory: true)
        try FileManager.default.moveItem(at: drive.folder, to: parked)
        drive.service.handleVolumeChange(kind: .unmounted, volumeURL: drive.folder)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(drive.service.presentersBySourceID[drive.sourceID])

        try FileManager.default.moveItem(at: parked, to: drive.folder)
        drive.service.handleVolumeChange(kind: .mounted, volumeURL: drive.folder)
        try await waitUntil { drive.service.presentersBySourceID[drive.sourceID] != nil }
        XCTAssertNotNil(drive.service.eventStreams[drive.sourceID])
        XCTAssertTrue(drive.service.unmountPauses.isEmpty)
    }

    private struct WatchedDrive {
        let sourceID: String
        let folder: URL
        let local: LocalFileSource
        let service: LocalReferenceRefreshService
    }

    /// 一个文件夹当作外置硬盘,已经在监听。
    private func makeWatchedDrive(_ name: String) async throws -> WatchedDrive {
        let root = try makeTempDirectory(name)
        let folder = root.appendingPathComponent("Drive", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: folder.appendingPathComponent("01.flac"))
        let source = MusicSource(
            id: "\(name)-\(UUID().uuidString)", name: "Drive", type: .local, basePath: folder.path,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
        )
        bookmarkSourceIDsToCleanUp.append(source.id)
        try LocalBookmarkStore.save(sourceID: source.id, url: folder)
        let local = LocalFileSource(sourceID: source.id, basePath: folder)
        try await local.connect()
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let library = makeTestLibrary(in: root.appendingPathComponent("Library"))
        await library.whenReady()
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        store.add(source)
        let service = LocalReferenceRefreshService(
            sourcesStore: store,
            sourceManager: manager,
            library: library,
            scanService: ScanService(
                fileManager: Wave3TempFileManager(root: root),
                connectorProvider: { _ in local },
                diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
            ),
            scraperService: MusicScraperService(sourceManager: manager, checkpointDirectory: root),
            automaticRefreshEnabled: { _ in true },
            automaticWorkAllowed: { true }
        )
        service.start()
        try await waitUntil { service.presentersBySourceID[source.id] != nil }
        return WatchedDrive(sourceID: source.id, folder: folder, local: local, service: service)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
}

private final class Wave3TempFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(
        for directory: FileManager.SearchPathDirectory,
        in domainMask: FileManager.SearchPathDomainMask
    ) -> [URL] { [root] }
}
#endif
