#if os(macOS)
import AppKit
import Foundation
import Network
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class SourcesSSLAndStatsTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []
    private var bookmarkSourceIDsToCleanUp: [String] = []
    private var windowsToClose: [NSWindow] = []

    override func tearDown() async throws {
        for window in windowsToClose {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
            window.orderOut(nil)
            window.close()
        }
        windowsToClose.removeAll()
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

    private func makeTestHostWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -3000, y: -3000, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        windowsToClose.append(window)
        return window
    }

    // MARK: - SRC-P2-1: MacTransportPromptPresenter sheet dismissal & zero runModal fallback

    func testMacTransportPromptPresenterAttachesSheetAndEndsSheetOnCancellation() async throws {
        let presenter = MacTransportPromptPresenter()
        let promptID = UUID()
        let prompt = SSLTrustStore.TransportPrompt.insecureHTTP(id: promptID, endpoint: "http://example.com:8080")

        let host = makeTestHostWindow()
        var resolvedDecision: (UUID, Bool)?
        let presented = presenter.present(
            prompt,
            title: "Insecure HTTP",
            message: "Allow cleartext connection?",
            confirmTitle: "Continue",
            cancelTitle: "Cancel",
            hostWindow: host
        ) { id, approved in
            resolvedDecision = (id, approved)
        }

        XCTAssertTrue(presented)
        XCTAssertEqual(presenter.promptID, promptID)
        XCTAssertTrue(presenter.isPresentingSheet)
        XCTAssertNotNil(host.attachedSheet)

        // Cancelling / clearing activePromptID ends the NSAlert sheet immediately.
        presenter.dismissIfStale(activePromptID: nil)
        for _ in 0..<20 where resolvedDecision == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(presenter.promptID)
        XCTAssertFalse(presenter.isPresentingSheet)
        XCTAssertNil(host.attachedSheet)
        XCTAssertEqual(resolvedDecision?.0, promptID)
        XCTAssertEqual(resolvedDecision?.1, false)
    }

    // MARK: - SRC-P2-2: Dynamic LocalFileSource.supportsSidecarWriting after granting folder access

    func testLocalFileSourceDynamicallyUpdatesSidecarWritingWhenParentFolderIsGranted() async throws {
        let folder = try makeTempDirectory("local-sidecar-dynamic")
        let audioFile = folder.appendingPathComponent("track.flac")
        try Data(repeating: 0x42, count: 2048).write(to: audioFile)

        let sourceID = "local-dynamic-\(UUID().uuidString)"
        bookmarkSourceIDsToCleanUp.append(sourceID)
        let selection = try LocalFileSelection([audioFile])
        try LocalBookmarkStore.saveReferences(sourceID: sourceID, selection: selection)
        XCTAssertFalse(LocalBookmarkStore.supportsSidecarWriting(sourceID: sourceID))

        let source = MusicSource(id: sourceID, name: "Single File", type: .local, basePath: folder.path)
        let song = Song(
            id: "song-\(sourceID)",
            title: "Track",
            fileFormat: .flac,
            filePath: "/track.flac",
            sourceID: sourceID
        )
        let manager = SourceManager(sourcesProvider: { [source] })
        let connector = manager.connector(for: source)

        XCTAssertFalse(connector.supportsSidecarWriting)
        let beforeGrant = await manager.supportsSidecarWriting(for: song)
        XCTAssertFalse(beforeGrant)

        // Granting parent folder access must take effect immediately on the existing cached connector.
        let granted = try LocalBookmarkStore.grantFolderAccess(sourceID: sourceID, folderURL: folder)
        XCTAssertEqual(granted, 1)
        XCTAssertTrue(LocalBookmarkStore.supportsSidecarWriting(sourceID: sourceID))
        XCTAssertTrue(connector.supportsSidecarWriting)
        let afterGrant = await manager.supportsSidecarWriting(for: song)
        XCTAssertTrue(afterGrant)
    }

    // MARK: - SRC-P2-3: Async OpenListCredentialPrompt sheet cancellation

    func testOpenListCredentialPromptCancelsSheetAsynchronouslyWithoutBlockingMainThread() async throws {
        let host = makeTestHostWindow()
        let prompt = OpenListCredentialPrompt(
            sourceID: "openlist-\(UUID().uuidString)",
            kind: .folderPassword(path: "/Private/Lossless")
        )

        let task = Task<String?, Never> { @MainActor in
            await prompt.askWithAlert(for: host)
        }
        for _ in 0..<30 where host.attachedSheet == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(host.attachedSheet)

        task.cancel()
        let answer = await task.value
        XCTAssertNil(answer)
        for _ in 0..<30 where host.attachedSheet != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(host.attachedSheet)
    }

    // MARK: - SRC-P2-4: MacSourcesView offline cache helpers & SourceMetadataStatusView inline footer policy

    func testSourceMetadataStatusViewDefaultsInlineShowsModalFooterFalseAndDetectsHTTPTrustTargets() {
        let publicWebDAV = MusicSource(
            id: "pub-webdav",
            name: "Public WebDAV",
            type: .webdav,
            host: "music.example.com",
            port: 8080,
            useSsl: false
        )
        let inlineMetadata = SourceMetadataStatusView(source: publicWebDAV)
        XCTAssertFalse(inlineMetadata.showsModalFooter)
        let modalMetadata = SourceMetadataStatusView(source: publicWebDAV, showsModalFooter: true)
        XCTAssertTrue(modalMetadata.showsModalFooter)

        XCTAssertEqual(
            MacSourcesView.explicitHTTPTrustTarget(for: publicWebDAV),
            "http://music.example.com:8080"
        )

        let lanWebDAV = MusicSource(
            id: "lan-webdav",
            name: "LAN WebDAV",
            type: .webdav,
            host: "192.168.1.20",
            port: 5005,
            useSsl: false
        )
        XCTAssertNil(MacSourcesView.explicitHTTPTrustTarget(for: lanWebDAV))

        let estimate = SourceManager.OfflineSourceCacheEstimate(
            totalCount: 10,
            alreadyCachedCount: 4,
            failedCount: 1,
            knownBytes: 50_000_000,
            unknownCount: 0
        )
        let initialProgress = MacSourceCacheProgressState(estimate: estimate)
        XCTAssertEqual(initialProgress.completedCount, 4)
        XCTAssertEqual(initialProgress.failedCount, 1)
        XCTAssertEqual(initialProgress.totalCount, 10)
        XCTAssertEqual(initialProgress.remainingKnownBytes, 50_000_000)
        XCTAssertEqual(initialProgress.fraction, 0)
    }

    // MARK: - SRC-P2-5: Radio case-insensitive folder matching & off-main OPML parsing

    func testMacRadioStationsCaseInsensitiveFolderMatchAndOffMainOPMLRead() async throws {
        let s1 = RadioStation(name: "Blue Note FM", streamURL: "https://example.com/1.mp3", folderName: "Jazz")
        let s2 = RadioStation(name: "Midnight Bebop", streamURL: "https://example.com/2.mp3", folderName: "jazz")
        let s3 = RadioStation(name: "Ambient Lab", streamURL: "https://example.com/3.mp3", folderName: "Ambient")

        let matched = MacRadioStationsView.stationsInFolder(named: "JAZZ", within: [s1, s2, s3])
        XCTAssertEqual(matched.map(\.name), ["Blue Note FM", "Midnight Bebop"])

        let dir = try makeTempDirectory("podcast-opml-offmain")
        let validOPML = dir.appendingPathComponent("subs.opml")
        let opmlXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <body>
            <outline text="Tech Talk" title="Tech Talk" type="rss" xmlUrl="https://feeds.example.com/tech.xml" />
          </body>
        </opml>
        """
        try Data(opmlXML.utf8).write(to: validOPML)
        let entries = try await Task.detached {
            try PodcastOPMLFile.readEntries(at: validOPML)
        }.value
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.feedURL.absoluteString, "https://feeds.example.com/tech.xml")

        let invalidOPML = dir.appendingPathComponent("corrupt.opml")
        try Data("<<<not-xml".utf8).write(to: invalidOPML)
        let invalidMessage = await PodcastOPMLFile.importFile(at: invalidOPML)
        XCTAssertEqual(invalidMessage, String(localized: "podcast_opml_invalid"))
    }

    // MARK: - SRC-P2-6: MergedListeningStatsModel readFailed retry & library readiness ranking opacity

    func testListeningStatsReadinessOpacityGuardAndReadFailedRetryReset() {
        // Unready library must never gray out ranking rows (ARCHITECTURE.md §4.1).
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: false, isPlayable: nil), 1.0)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: false, isPlayable: false), 1.0)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: true, isPlayable: true), 1.0)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: true, isPlayable: false), 0.5)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: true, isPlayable: nil), 0.5)

        let model = MergedListeningStatsModel()
        XCTAssertFalse(model.readFailed)
        model.setReadFailedForTesting(true)
        XCTAssertTrue(model.readFailed)
        model.prepareRetry()
        XCTAssertFalse(model.readFailed)
    }

    // MARK: - SRC-P2-7: MacTransferSleepAssertion idle-sleep activity lifecycle

    func testMacTransferSleepAssertionAcquiresIdempotentlyAndReleasesCleanly() {
        let assertion = MacTransferSleepAssertion()
        XCTAssertFalse(assertion.isHolding)

        assertion.update(holds: true, reason: "Unit test LAN transfer")
        XCTAssertTrue(assertion.isHolding)
        assertion.update(holds: true, reason: "Unit test LAN transfer repeat")
        XCTAssertTrue(assertion.isHolding)

        assertion.update(holds: false, reason: "Unit test LAN transfer")
        XCTAssertFalse(assertion.isHolding)
        assertion.release()
        XCTAssertFalse(assertion.isHolding)
    }

    // MARK: - SRC-P2-8: SendToTVSheet source creation policy alignment

    func testSendToTVSheetCommitsPreflightAndLocalSourcesDurably() throws {
        let dir = try makeTempDirectory("send-to-tv-sources")
        let store = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("store"))
        let library = MusicLibrary(
            storageDirectory: dir.appendingPathComponent("library"),
            startsPreparing: false,
            catalogMirroring: .disabled
        )
        librariesToCleanUp.append(library)
        let manager = SourceManager(sourcesProvider: { await MainActor.run { store.sources } })
        let scanService = ScanService()
        let scraper = MusicScraperService(sourceManager: manager)

        let navidrome = MusicSource(
            id: "tv-navidrome-\(UUID().uuidString)",
            name: "Home Navidrome",
            type: .navidrome,
            host: "192.168.1.50",
            port: 4533
        )
        try SendToTVSheet.commitAddedSource(
            navidrome,
            sourcesStore: store,
            scanService: scanService,
            sourceManager: manager,
            library: library,
            scraperService: scraper
        )
        scanService.cancelScan(for: navidrome.id)

        // Reloading from disk confirms addDurably persisted immediately without coalescing delay.
        let reloaded = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("store"))
        XCTAssertNotNil(reloaded.source(id: navidrome.id))
    }

    // MARK: - SRC-P2-10: Plan frame timeout (120s), receive-loop error rethrow & single-point lease release

    func testAudioCacheSyncPlanTimeoutReceiveLoopAbortPolicyAndSinglePointLeaseRelease() async throws {
        XCTAssertEqual(AudioCacheSyncPolicy.planFrameTimeout, 120)
        XCTAssertGreaterThan(AudioCacheSyncPolicy.planFrameTimeout, AudioCacheSyncPolicy.frameIdleTimeout)

        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: CancellationError(), isTaskCancelled: false))
        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: NWError.posix(.ECONNRESET), isTaskCancelled: false))
        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: AudioCacheSyncSocketError.connectionClosed, isTaskCancelled: false))
        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: AudioCacheSyncImportError.incomplete, isTaskCancelled: true))
        XCTAssertFalse(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: AudioCacheSyncImportError.incomplete, isTaskCancelled: false))

        // Verify failing finishAudioCacheSyncImport + subsequent cancelAudioCacheSyncImport releases lease once.
        let root = try makeTempDirectory("cache-sync-single-lease")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let offlineDir = root.appendingPathComponent("offline", isDirectory: true)
        let downloadsDir = root.appendingPathComponent("downloads", isDirectory: true)
        for directory in [cacheDir, offlineDir, downloadsDir] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let source = MusicSource(id: UUID().uuidString, name: "Sync Lease Fixture", type: .navidrome)
        let song = Song(
            id: "lease-song-\(UUID().uuidString)",
            title: "Lease Guard",
            fileFormat: .flac,
            filePath: "/songs/lease.flac",
            sourceID: source.id,
            fileSize: 256
        )
        let library = MusicLibrary(
            storageDirectory: root.appendingPathComponent("library"),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        librariesToCleanUp.append(library)
        await library.whenReady()
        library.addSongs([song], affectedSourceIDs: [source.id])
        await library.waitForCatalogMirror()

        let cacheManager = AudioCacheManager(
            cacheDirectory: cacheDir,
            offlineDirectory: offlineDir,
            downloadsDirectory: downloadsDir
        )
        let manager = SourceManager(sourcesProvider: { [source] })
        manager.catalogReaderProvider = { [weak library] in
            guard let host = library?.catalogHost, host.revisions.isReadable else { return nil }
            return host.reader
        }
        manager.librarySongsAreLoaded = { false }

        let deadline = Date().addingTimeInterval(3)
        while !(await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)) {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }

        let reservation = try await manager.beginAudioCacheSyncImport(
            for: song,
            expectedByteCount: 256,
            audioCacheManager: cacheManager,
            cacheRootURL: cacheDir
        )
        XCTAssertTrue(reservation.isLeaseHeld)
        // Write truncated staging file (64 bytes instead of 256) so finishAudioCacheSyncImport throws .incomplete.
        try Data(repeating: 0xAA, count: 64).write(to: reservation.stagingURL)

        do {
            try await manager.finishAudioCacheSyncImport(reservation, audioCacheManager: cacheManager)
            XCTFail("Expected incomplete staging file to fail import")
        } catch AudioCacheSyncImportError.incomplete {
            // Expected
        }

        XCTAssertFalse(reservation.isLeaseHeld, "Failed finishAudioCacheSyncImport must consume and release lease once")
        // Simulate handleIncomingConnection calling cancelAudioCacheSyncImport in its catch block:
        await manager.cancelAudioCacheSyncImport(reservation, audioCacheManager: cacheManager)
        XCTAssertNil(reservation.consumeLease())
        XCTAssertFalse(FileManager.default.fileExists(atPath: reservation.stagingURL.path))

        // Path family must now be free to re-acquire cleanly.
        let reacquired = await cacheManager.acquirePathFamilyLease(path: reservation.relativePath, reserveBytes: 0)
        XCTAssertNotNil(reacquired)
        if let reacquired {
            await cacheManager.releasePathFamilyLease(reacquired)
        }
    }

    // MARK: - SRC-P3-1: Shared RadioBatchImportModel debounced paste & off-main file decode

    func testRadioBatchImportModelDebouncesPasteAndLoadsManifestGroupsFromFile() async throws {
        let model = RadioBatchImportModel()
        model.pastedText = "https://stream.example.com/first.mp3"
        model.schedulePastedTextParse(model.pastedText, existing: [], debounce: .milliseconds(80))
        // Immediately supersede before 80ms elapses:
        model.pastedText = """
        #EXTM3U
        #EXTINF:-1 group-title="Ambient",Drone Zone
        https://ice5.somafm.com/dronezone-128-mp3
        """
        model.schedulePastedTextParse(model.pastedText, existing: [], debounce: .milliseconds(40))
        XCTAssertTrue(model.candidates.isEmpty, "Debounced parse must not synchronously populate on keystroke")

        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(model.candidates.count, 1)
        XCTAssertEqual(model.candidates.first?.name, "Drone Zone")
        XCTAssertEqual(model.destination, .manifestGroups)
        XCTAssertEqual(model.manifestGroups, ["Ambient"])

        let dir = try makeTempDirectory("radio-batch-file")
        let m3uFile = dir.appendingPathComponent("stations.m3u8")
        let fileContent = """
        #EXTM3U
        #EXTINF:-1,Groove Salad
        https://ice5.somafm.com/groovesalad-128-mp3
        #EXTINF:-1,Groove Salad Mirror
        https://ice5.somafm.com/groovesalad-128-mp3
        """
        try Data(fileContent.utf8).write(to: m3uFile)
        model.selectEntry(.file)
        await model.loadFile(at: m3uFile, existing: [])
        XCTAssertEqual(model.playableCount, 1)
        XCTAssertEqual(model.duplicateCount, 1)
        XCTAssertEqual(model.destination, .ungrouped)
    }

    // MARK: - SRC-P3-2, SRC-P3-3 & SRC-P3-5: LocalReferenceRefreshService readiness, M3U8 map & foreign source pruning

    func testLocalReferenceRefreshRequiresLibraryReadyAndPlaylistExporterUsesSourceMap() throws {
        let dir = try makeTempDirectory("refresh-and-m3u8")
        let store = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("store"))
        let unreadyLibrary = MusicLibrary(
            storageDirectory: dir.appendingPathComponent("library"),
            startsPreparing: true,
            catalogMirroring: .disabled
        )
        librariesToCleanUp.append(unreadyLibrary)
        XCTAssertFalse(unreadyLibrary.isReady)

        let localFolder = dir.appendingPathComponent("music", isDirectory: true)
        try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: true)
        let localSource = MusicSource(id: "local-ready-check", name: "Desk Music", type: .local, basePath: localFolder.path)
        let hashSource = MusicSource(id: "hash-src", name: "#SynthArchive", type: .webdav, host: "nas.local")
        store.add(localSource)
        store.add(hashSource)

        let manager = SourceManager(sourcesProvider: { await MainActor.run { store.sources } })
        let scanService = ScanService()
        let scraper = MusicScraperService(sourceManager: manager)
        let refreshService = LocalReferenceRefreshService(
            sourcesStore: store,
            sourceManager: manager,
            library: unreadyLibrary,
            scanService: scanService,
            scraperService: scraper,
            automaticRefreshEnabled: { _ in true },
            automaticWorkAllowed: { true }
        )
        refreshService.start()
        defer { refreshService.stop() }

        XCTAssertFalse(
            refreshService.canContinue(localSource.id),
            "LocalReferenceRefreshService must refuse continuation while library.isReady is false"
        )

        let songs = [
            Song(id: "m1", title: "Alpha", artistName: "One", duration: 185, fileFormat: .flac, filePath: "/A/alpha.flac", sourceID: localSource.id),
            Song(id: "m2", title: "Beta", artistName: nil, duration: 92, fileFormat: .mp3, filePath: "beta.mp3", sourceID: hashSource.id),
            Song(id: "m3", title: "Orphan", artistName: "Ghost", duration: 60, fileFormat: .aac, filePath: "/orphan.m4a", sourceID: "missing-id"),
        ]
        let lines = PlaylistExporter.m3u8Lines(for: songs, sourcesStore: store)
        XCTAssertEqual(lines, [
            "#EXTINF:185,One - Alpha",
            "Desk Music/A/alpha.flac",
            "#EXTINF:92,Beta",
            "./#SynthArchive/beta.mp3",
            "#EXTINF:60,Ghost - Orphan",
            "?/orphan.m4a",
        ])
    }

    func testSourcesStorePrunesForeignIOSDeviceLocalSourcesWhilePreservingMacBookmarks() throws {
        let dir = try makeTempDirectory("prune-foreign-macos")
        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)

        let bookmarkedFolder = dir.appendingPathComponent("owned-bookmark", isDirectory: true)
        try FileManager.default.createDirectory(at: bookmarkedFolder, withIntermediateDirectories: true)
        let ownedBookmarkedID = "mac-bookmarked-\(UUID().uuidString)"
        bookmarkSourceIDsToCleanUp.append(ownedBookmarkedID)
        try LocalBookmarkStore.save(sourceID: ownedBookmarkedID, url: bookmarkedFolder)
        // Remove the directory on disk to simulate an unplugged external USB drive whose bookmark is owned by this Mac!
        try FileManager.default.removeItem(at: bookmarkedFolder)

        let existingPathFolder = dir.appendingPathComponent("owned-existing-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: existingPathFolder, withIntermediateDirectories: true)

        let ownedBookmarked = MusicSource(
            id: ownedBookmarkedID,
            name: "External DAC Drive",
            type: .local,
            basePath: bookmarkedFolder.path
        )
        let ownedExistingFolder = MusicSource(
            id: "mac-folder-\(UUID().uuidString)",
            name: "Local Folder",
            type: .local,
            basePath: existingPathFolder.path
        )
        let foreignIOSImport = MusicSource(
            id: "ios-foreign-\(UUID().uuidString)",
            name: "iPhone Imported Files",
            type: .local,
            basePath: "/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents/LocalMusic"
        )
        let foreignIOSMediaLibrary = MusicSource(
            id: "ios-medialib-\(UUID().uuidString)",
            name: "iPhone Media Library",
            type: .appleMusicLibrary
        )
        let sharedNAS = MusicSource(
            id: "shared-nas-\(UUID().uuidString)",
            name: "Studio Synology",
            type: .synology,
            host: "10.0.0.8"
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let seeded = [ownedBookmarked, ownedExistingFolder, foreignIOSImport, foreignIOSMediaLibrary, sharedNAS]
        try encoder.encode(seeded).write(to: storeDir.appendingPathComponent("sources.json"), options: .atomic)

        let store = SourcesStore(storageDirectoryURL: storeDir)
        let remainingIDs = Set(store.allSources.map(\.id))
        XCTAssertTrue(remainingIDs.contains(ownedBookmarked.id), "Owned bookmarked source (even on unplugged volume) must be preserved")
        XCTAssertTrue(remainingIDs.contains(ownedExistingFolder.id), "Existing local macOS directory source must be preserved")
        XCTAssertTrue(remainingIDs.contains(sharedNAS.id), "Cloud-eligible NAS source must be preserved")
        XCTAssertFalse(remainingIDs.contains(foreignIOSImport.id), "Foreign iOS sandbox LocalMusic source must be pruned")
        XCTAssertFalse(remainingIDs.contains(foreignIOSMediaLibrary.id), "Foreign iOS MPMediaLibrary source must be pruned")
        XCTAssertTrue(store.sourceDeletionIDs.isEmpty, "Silent foreign device-local prune must not create syncable deletion tombstones")
    }
}
#endif
