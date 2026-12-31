import Foundation
import Observation
import PrimuseKit
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import Primuse

@MainActor
@Observable
private final class AutoDownloadTestNetwork: CatalogRefreshNetwork {
    var hasDeterminedPath: Bool
    var isReachable: Bool
    var isOnUnmeteredNetwork: Bool

    init(
        hasDeterminedPath: Bool = true,
        isReachable: Bool = true,
        isOnUnmeteredNetwork: Bool = true
    ) {
        self.hasDeterminedPath = hasDeterminedPath
        self.isReachable = isReachable
        self.isOnUnmeteredNetwork = isOnUnmeteredNetwork
    }
}

@MainActor
final class SourceNewSongAutoDownloadTests: XCTestCase {
    private var directory: URL!
    private var library: MusicLibrary!
    private var sourcesStore: SourcesStore!
    private var sourceManager: SourceManager!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!
    private var network: AutoDownloadTestNetwork!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("auto-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = MusicLibrary(
            storageDirectory: directory.appendingPathComponent("library", isDirectory: true),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        sourcesStore = SourcesStore(
            storageDirectoryURL: directory.appendingPathComponent("sources", isDirectory: true)
        )
        sourceManager = SourceManager(sourcesProvider: { [weak sourcesStore] in
            await MainActor.run { sourcesStore?.sources ?? [] }
        })
        sourceManager.catalogReaderProvider = { [weak library] in library?.readableCatalogReader }
        sourceManager.catalogCatchUp = { [weak library] in _ = await library?.catalogHost?.catchUpWithQueuedWrites() }
        defaultsSuite = "source-new-song-auto-dl-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        network = AutoDownloadTestNetwork()
        try await waitUntil("catalog becomes readable") {
            self.library.readableCatalogReader != nil
        }
    }

    override func tearDown() async throws {
        await closeCatalog(of: library)
        defaults?.removePersistentDomain(forName: defaultsSuite)
        library = nil
        sourcesStore = nil
        sourceManager = nil
        defaults = nil
        network = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeSong(
        id: String,
        sourceID: String,
        title: String = "Track",
        isAudiobook: Bool = false
    ) -> Song {
        if isAudiobook {
            return Song(
                id: id,
                title: title,
                albumTitle: "Book",
                artistName: "Narrator",
                duration: 600,
                fileFormat: .m4a,
                filePath: "/Books/\(id).m4b",
                sourceID: sourceID,
                genre: "Audiobook",
                contentMetadata: SongContentMetadata(
                    isFileInspectionComplete: true,
                    releaseType: "audiobook",
                    embeddedChapterCount: 3
                )
            )
        }
        return Song(
            id: id,
            title: title,
            albumTitle: "Album",
            artistName: "Artist",
            duration: 210,
            fileFormat: .flac,
            filePath: "/Music/\(id).flac",
            sourceID: sourceID,
            fileSize: 4_096
        )
    }

    private func makeCoordinator(
        autoRefreshEnabled: @escaping @MainActor (String) -> Bool = { _ in true },
        localDownloader: @escaping @MainActor (Song, SourceManager) async -> SourceNewSongAutoDownloadCoordinator.LocalDownloadOutcome = { _, _ in .succeeded },
        remoteExporter: @escaping @MainActor (Song, MusicSource, String, SourceManager) async throws -> Void = { _, _, _, _ in }
    ) -> SourceNewSongAutoDownloadCoordinator {
        let coordinator = SourceNewSongAutoDownloadCoordinator(
            library: library,
            sourcesStore: sourcesStore,
            sourceManager: sourceManager,
            defaults: defaults,
            network: network,
            isAutomaticRefreshEnabled: autoRefreshEnabled,
            localDownloader: localDownloader,
            remoteExporter: remoteExporter,
            workEligibilityProvider: { [weak network] in
                guard let network else { return false }
                return network.hasDeterminedPath && network.isReachable && network.isOnUnmeteredNetwork
            },
            retryBaseDelaySeconds: 0.05
        )
        coordinator.setApplicationActive(true)
        coordinator.start()
        return coordinator
    }

    private func commitScan(songs: [Song], sourceID: String, pruneMissing: Bool = false) async {
        library.addSongs(songs, affectedSourceIDs: [sourceID], pruneMissingSongs: pruneMissing)
        await library.waitForCatalogMirror()
        _ = await library.catalogHost?.catchUpWithQueuedWrites()
    }

    func testOptInOnScannedSourceDownloadsOnlyNewlyInsertedMusic() async throws {
        var source = MusicSource(
            id: "nav-scanned-\(UUID().uuidString)",
            name: "Navidrome",
            type: .navidrome,
            host: "nav.example.com",
            useSsl: true,
            lastScannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        sourcesStore.upsert(source)
        let existingA = makeSong(id: "\(source.id):a", sourceID: source.id, title: "Existing A")
        let existingB = makeSong(id: "\(source.id):b", sourceID: source.id, title: "Existing B")
        await commitScan(songs: [existingA, existingB], sourceID: source.id)

        var downloadedIDs: [String] = []
        let coordinator = makeCoordinator(localDownloader: { song, _ in
            downloadedIDs.append(song.id)
            return .succeeded
        })

        // Opting in on an already-scanned library establishes baseline with zero backfill.
        coordinator.setEnabled(true, for: source.id)
        await coordinator.waitUntilIdle()
        XCTAssertTrue(downloadedIDs.isEmpty)
        XCTAssertNotNil(coordinator.watermark(for: source.id))

        // Metadata updates, duplicates, and non-music items do not download; only new music does.
        var updatedA = existingA
        updatedA.title = "Existing A (Remastered)"
        let newMusic = makeSong(id: "\(source.id):new-1", sourceID: source.id, title: "New Track")
        let newBook = makeSong(id: "\(source.id):book-1", sourceID: source.id, title: "Chapter 1", isAudiobook: true)
        await commitScan(songs: [updatedA, existingB, newMusic, newMusic, newBook], sourceID: source.id)
        source.lastScannedAt = Date()
        sourcesStore.upsert(source)

        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(downloadedIDs, [newMusic.id])

        // Re-scanning the same songs with another metadata update does not redownload.
        var updatedNew = newMusic
        updatedNew.title = "New Track (Edited)"
        await commitScan(songs: [updatedA, existingB, updatedNew, newBook], sourceID: source.id)
        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(downloadedIDs, [newMusic.id])
    }

    func testExistingPlaybackCacheBecomesADurableLocalDownload() async throws {
        let source = MusicSource(name: "Music", type: .navidrome, host: "music.invalid", lastScannedAt: Date())
        sourcesStore.upsert(source)
        sourceManager.syncOfflineModeSources([source])
        defer { sourceManager.deleteSourceCaches(sourceID: source.id) }
        let auto = SourceNewSongAutoDownloadCoordinator(
            library: library, sourcesStore: sourcesStore, sourceManager: sourceManager,
            defaults: defaults, network: network, isAutomaticRefreshEnabled: { _ in true },
            workEligibilityProvider: { true }
        )
        auto.setApplicationActive(true)
        auto.setEnabled(true, for: source.id)
        await auto.waitUntilIdle()
        let song = makeSong(id: "\(source.id)-cached", sourceID: source.id)
        await commitScan(songs: [song], sourceID: source.id)
        try await waitUntil("cache validates") {
            await self.sourceManager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
        }
        let path = sourceManager.audioCacheRelativePath(for: song)
        let bytes = Data(repeating: 9, count: Int(song.fileSize))
        try bytes.write(to: sourceManager.cacheURL(for: song))
        await AudioCacheManager.shared.markDownloaded(path: path, byteCount: song.fileSize, pinned: false)
        await sourceManager.refreshOfflineAudioSnapshot(for: song)
        XCTAssertEqual(sourceManager.offlineAudioSnapshotEntry(for: song).snapshot.state, .cached)
        auto.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await auto.waitUntilIdle()
        XCTAssertEqual(sourceManager.offlineAudioSnapshotEntry(for: song).snapshot.state, .pinned)
        let file = try XCTUnwrap(AudioCacheManager.shared.downloadStore.fileURL(for: path, kind: .original))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        auto.setEnabled(false, for: source.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testInitialUnscannedLibraryEstablishesBaselineWithoutBackfill() async throws {
        var source = MusicSource(
            id: "nav-unscanned-\(UUID().uuidString)",
            name: "Fresh Navidrome",
            type: .navidrome,
            host: "fresh.example.com",
            useSsl: true,
            lastScannedAt: nil
        )
        sourcesStore.upsert(source)

        var downloadedIDs: [String] = []
        let coordinator = makeCoordinator(localDownloader: { song, _ in
            downloadedIDs.append(song.id)
            return .succeeded
        })

        coordinator.setEnabled(true, for: source.id)
        await coordinator.waitUntilIdle()
        XCTAssertNil(coordinator.watermark(for: source.id))

        // First scan populates existing songs and establishes baseline without downloading them.
        let initialSong = makeSong(id: "\(source.id):initial-1", sourceID: source.id, title: "Initial")
        await commitScan(songs: [initialSong], sourceID: source.id)
        source.lastScannedAt = Date()
        sourcesStore.upsert(source)
        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertTrue(downloadedIDs.isEmpty)
        XCTAssertNotNil(coordinator.watermark(for: source.id))

        // Subsequent scan adding a new track downloads only the newly inserted song.
        let laterSong = makeSong(id: "\(source.id):later-1", sourceID: source.id, title: "Later")
        await commitScan(songs: [initialSong, laterSong], sourceID: source.id)
        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(downloadedIDs, [laterSong.id])
    }

    func testWaitsForAutoRefreshWiFiActiveAndRetriesFailedWork() async throws {
        let source = MusicSource(
            id: "nav-retry-\(UUID().uuidString)",
            name: "Navidrome Retry",
            type: .navidrome,
            host: "retry.example.com",
            useSsl: true,
            lastScannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        sourcesStore.upsert(source)
        var refreshEnabled = false
        var attemptsBySongID: [String: Int] = [:]
        var shouldFailFirstAttempt = true

        let coordinator = makeCoordinator(
            autoRefreshEnabled: { _ in refreshEnabled },
            localDownloader: { song, _ in
                attemptsBySongID[song.id, default: 0] += 1
                if shouldFailFirstAttempt {
                    shouldFailFirstAttempt = false
                    return .failed(category: .connectivity)
                }
                return .succeeded
            }
        )

        coordinator.setEnabled(true, for: source.id)
        await coordinator.waitUntilIdle()

        // Real automatic refresh must be enabled for downloads to run.
        let blockedSong = makeSong(id: "\(source.id):blocked", sourceID: source.id)
        await commitScan(songs: [blockedSong], sourceID: source.id)
        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertTrue(attemptsBySongID.isEmpty)

        // Enable auto-refresh, simulate cellular/metered network so work waits.
        refreshEnabled = true
        network.isOnUnmeteredNetwork = false
        coordinator.automaticRefreshPreferenceChanged(enabled: true, for: source.id)
        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(coordinator.pendingSongIDs(for: source.id), [blockedSong.id])
        XCTAssertTrue(attemptsBySongID.isEmpty)

        // Switching to Wi-Fi resumes draining; first attempt fails and stays queued for retry.
        network.isOnUnmeteredNetwork = true
        try await waitUntil("failed download retries and succeeds") {
            attemptsBySongID[blockedSong.id] == 2 && coordinator.pendingSongIDs(for: source.id).isEmpty
        }
        XCTAssertEqual(attemptsBySongID[blockedSong.id], 2)
    }

    func testDisableDeletionAndAccountChangeStopWorkWithoutDeletingFiles() async throws {
        var source = MusicSource(
            id: "nav-lifecycle-\(UUID().uuidString)",
            name: "Navidrome Lifecycle",
            type: .navidrome,
            host: "account-a.example.com",
            useSsl: true,
            lastScannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        sourcesStore.upsert(source)

        // Create an existing local offline file and ensure none of these lifecycle changes delete it.
        let existingSong = makeSong(id: "\(source.id):existing", sourceID: source.id)
        await commitScan(songs: [existingSong], sourceID: source.id)
        let cacheURL = sourceManager.cacheURL(for: existingSong)
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 1, count: 64).write(to: cacheURL)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        var downloads: [String] = []
        let coordinator = makeCoordinator(localDownloader: { song, _ in
            downloads.append(song.id)
            return .failed(category: .connectivity)
        })

        coordinator.setEnabled(true, for: source.id)
        await coordinator.waitUntilIdle()

        // Queue a failing song, then disable auto-download: work stops and files remain.
        let pendingSong = makeSong(id: "\(source.id):pending", sourceID: source.id)
        await commitScan(songs: [existingSong, pendingSong], sourceID: source.id)
        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(coordinator.pendingSongIDs(for: source.id), [pendingSong.id])

        coordinator.setEnabled(false, for: source.id)
        await coordinator.waitUntilIdle()
        XCTAssertTrue(coordinator.pendingSongIDs(for: source.id).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        // Re-enable, then change source host (account/server change): resets baseline without backfill or deletion.
        coordinator.setEnabled(true, for: source.id)
        await coordinator.waitUntilIdle()
        source.host = "account-b.example.com"
        sourcesStore.upsert(source)
        coordinator.sourcesDidChange()
        let accountBSong = makeSong(id: "\(source.id):account-b-initial", sourceID: source.id)
        await commitScan(songs: [existingSong, pendingSong, accountBSong], sourceID: source.id)
        let countBeforeAccountBScan = downloads.count
        coordinator.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(downloads.count, countBeforeAccountBScan, "account change re-baselines instead of backfilling")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        // Deleting the source clears coordinator state and preserves downloaded files.
        coordinator.sourceWasDeleted(source.id)
        XCTAssertFalse(coordinator.isEnabled(for: source.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    #if os(iOS)
    func testDestinationRowAppearsOnlyAfterOptInAndShowsTheChosenDirectory() async throws {
        let source = MusicSource(name: "Music", type: .navidrome, host: "music.invalid")
        let nas = MusicSource(name: "Archive", type: .webdav, host: "archive.invalid",
                              extraConfig: #"["/Originals","/Copies"]"#)
        sourcesStore.upsert(source)
        sourcesStore.upsert(nas)
        let coordinator = makeCoordinator()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKey()
        }
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.rootViewController = UIHostingController(rootView: Form {
            SourceAutoDownloadControlRows(source: source, autoDownload: coordinator)
        })
        window.makeKeyAndVisible()
        func element(_ name: String) -> NSObject? {
            window.layoutIfNeeded()
            return AccessibilityTreeForTests.first(in: window) { item in
                item.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                    && item.value(forKey: "accessibilityIdentifier") as? String == "source.autoDownload.\(name).\(source.id)"
            }
        }
        try await waitUntil("opt-in switch") { element("toggle") != nil }
        XCTAssertNil(element("destination"))
        coordinator.enabledBinding(for: source.id).wrappedValue = true
        try await waitUntil("destination picker") { element("destination") != nil }
        coordinator.destinationBinding(for: source).wrappedValue = .remote(nas.id, directory: "/Copies")
        try await waitUntil("selected folder") {
            let row = element("destination")
            return [row?.accessibilityLabel, row?.accessibilityValue].contains { $0?.contains("/Copies") == true }
        }
    }
    #endif

    func testRestartsWithAPartialQueueAndDrainsAllPagesOnce() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Library", type: .navidrome,
                                 host: "music.invalid", lastScannedAt: Date())
        sourcesStore.upsert(source)
        let first = makeCoordinator()
        XCTAssertFalse(first.isEnabled(for: source.id))
        first.setEnabled(true, for: source.id)
        await first.waitUntilIdle()
        first.setApplicationActive(false)
        let songs = (0..<51).map { makeSong(id: "\(source.id)-\($0)", sourceID: source.id) }
        await commitScan(songs: songs, sourceID: source.id)
        first.sourceScanSucceeded(sourceID: source.id, completion: .committedSnapshot)
        await first.waitUntilIdle()
        XCTAssertEqual(first.pendingSongIDs(for: source.id).count, 20)
        var received: [String] = []
        let next = makeCoordinator(localDownloader: { song, _ in received.append(song.id); return .succeeded })
        await next.waitUntilIdle()
        XCTAssertEqual(received.count, songs.count)
        XCTAssertEqual(Set(received), Set(songs.map(\.id)))
        XCTAssertTrue(next.pendingSongIDs(for: source.id).isEmpty)
    }

    func testLocalVsRemoteDispatchStaleTargetAndChainProtection() async throws {
        let serverA = MusicSource(
            id: "nav-dispatch-\(UUID().uuidString)",
            name: "Navidrome A",
            type: .navidrome,
            host: "a.example.com",
            useSsl: true,
            lastScannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let serverD = MusicSource(
            id: "nav-fanin-\(UUID().uuidString)",
            name: "Navidrome D",
            type: .navidrome,
            host: "d.example.com",
            useSsl: true,
            lastScannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        var nasB = MusicSource(
            id: "webdav-nas-b-\(UUID().uuidString)",
            name: "Home NAS",
            type: .webdav,
            host: "nas-b.example.com",
            useSsl: true,
            basePath: "/music",
            lastScannedAt: Date(timeIntervalSince1970: 1_700_000_000),
            readOnlyMode: false
        )
        let nasC = MusicSource(
            id: "webdav-nas-c-\(UUID().uuidString)",
            name: "Backup NAS",
            type: .webdav,
            host: "nas-c.example.com",
            useSsl: true,
            basePath: "/backup",
            lastScannedAt: Date(timeIntervalSince1970: 1_700_000_000),
            readOnlyMode: false
        )
        nasB.extraConfig = #"["/Library","/Backups"]"#
        for source in [serverA, serverD, nasB, nasC] {
            sourcesStore.upsert(source)
        }

        var localDownloads: [String] = []
        var remoteExports: [(songID: String, destinationID: String)] = []
        let coordinator = makeCoordinator(
            localDownloader: { song, _ in
                localDownloads.append(song.id)
                return .succeeded
            },
            remoteExporter: { song, destination, directory, _ in
                XCTAssertEqual(directory, "/Backups")
                remoteExports.append((song.id, destination.id))
            }
        )

        coordinator.setEnabled(true, for: serverA.id)
        await coordinator.waitUntilIdle()

        // 1. Default destination ("This Device") dispatches to local offline download.
        let localSong = makeSong(id: "\(serverA.id):local-1", sourceID: serverA.id)
        await commitScan(songs: [localSong], sourceID: serverA.id)
        coordinator.sourceScanSucceeded(sourceID: serverA.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(localDownloads, [localSong.id])
        XCTAssertTrue(remoteExports.isEmpty)

        // 2. Selecting writable WebDAV NAS dispatches to remote export instead of local download.
        XCTAssertEqual(Set(coordinator.availableDestinations(for: serverA).map(\.id)), [nasB.id, nasC.id])
        coordinator.setDestination(.remote(nasB.id, directory: "/Backups"), for: serverA.id)
        XCTAssertEqual(coordinator.destinationSelection(for: serverA), .remote(nasB.id, directory: "/Backups"))

        let remoteSong = makeSong(id: "\(serverA.id):remote-1", sourceID: serverA.id)
        await commitScan(songs: [localSong, remoteSong], sourceID: serverA.id)
        coordinator.sourceScanSucceeded(sourceID: serverA.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(localDownloads, [localSong.id])
        XCTAssertEqual(remoteExports.count, 1)
        XCTAssertEqual(remoteExports.first?.songID, remoteSong.id)
        XCTAssertEqual(remoteExports.first?.destinationID, nasB.id)

        // 3. Fan-in (another server D -> same NAS B) is allowed while B is not auto-downloading.
        coordinator.setEnabled(true, for: serverD.id)
        coordinator.setDestination(.remote(nasB.id, directory: "/Backups"), for: serverD.id)
        XCTAssertEqual(coordinator.destinationSelection(for: serverD), .remote(nasB.id, directory: "/Backups"))

        // 4. Chain prevention: B cannot target another NAS while targeted by A, and cannot silently break the existing transfer.
        XCTAssertTrue(coordinator.availableDestinations(for: nasB).isEmpty)
        coordinator.setEnabled(true, for: nasB.id)
        await coordinator.waitUntilIdle()
        XCTAssertFalse(coordinator.isEnabled(for: nasB.id))
        XCTAssertEqual(coordinator.destinationSelection(for: serverA), .remote(nasB.id, directory: "/Backups"))
        XCTAssertEqual(coordinator.resolveDestination(for: nasB), .chainedTarget(sourceID: nasB.id))
        coordinator.setEnabled(false, for: nasB.id)
        coordinator.setEnabled(false, for: serverD.id)

        // 5. Stale target protection: making NAS B read-only (or changing its host) never redirects to This Device.
        let savedNAS = nasB
        nasB.extraConfig = #"["/Library"]"#
        sourcesStore.upsert(nasB)
        XCTAssertEqual(coordinator.destinationSelection(for: serverA), .unavailable(nasB.id))
        nasB = savedNAS
        nasB.host = "another.invalid"
        sourcesStore.upsert(nasB)
        XCTAssertEqual(coordinator.destinationSelection(for: serverA), .unavailable(nasB.id))
        nasB = savedNAS
        nasB.readOnlyMode = true
        sourcesStore.upsert(nasB)
        coordinator.sourcesDidChange()
        XCTAssertEqual(coordinator.destinationSelection(for: serverA), .unavailable(nasB.id))
        XCTAssertEqual(coordinator.resolveDestination(for: serverA), .staleTarget(sourceID: nasB.id))

        let staleSong = makeSong(id: "\(serverA.id):stale-1", sourceID: serverA.id)
        await commitScan(songs: [localSong, remoteSong, staleSong], sourceID: serverA.id)
        coordinator.sourceScanSucceeded(sourceID: serverA.id, completion: .committedSnapshot)
        await coordinator.waitUntilIdle()
        XCTAssertEqual(localDownloads, [localSong.id], "stale remote target must never fall back to local download")
        XCTAssertEqual(remoteExports.count, 1)
        XCTAssertEqual(coordinator.pendingSongIDs(for: serverA.id), [staleSong.id])
    }

    private func waitUntil(_ what: String, _ predicate: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !(await predicate()) {
            guard Date() < deadline else {
                XCTFail("timed out: \(what)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
