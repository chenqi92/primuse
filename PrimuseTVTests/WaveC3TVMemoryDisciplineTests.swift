#if os(tvOS)
import Foundation
import ImageIO
import PrimuseKit
import UIKit
import XCTest
@testable import PrimuseTV

@MainActor
final class WaveC3TVMemoryDisciplineTests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaveC3TV-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defaultsName = "WaveC3TV.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
    }

    override func tearDown() {
        if let defaultsName { defaults?.removePersistentDomain(forName: defaultsName) }
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    private func makeFixture(
        songs: [Song],
        sources list: [MusicSource] = [MusicSource(id: "tv-c3-src", name: "Local", type: .local)]
    ) async throws -> (SourcesStore, MusicLibrary, TVStore) {
        let sources = SourcesStore(storageDirectoryURL: tempRoot)
        for src in list { try sources.addDurably(src) }
        let library = MusicLibrary(
            storageDirectory: tempRoot,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        if !songs.isEmpty {
            library.addSongs(songs, affectedSourceIDs: Set(list.map(\.id)))
            await library.waitForPendingIndex()
            await library.waitForCatalogMirror()
        }
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: tempRoot.appendingPathComponent("session.json"))
        )
        return (sources, library, store)
    }

    // MARK: - TV-29: Bounded off-main queue-around on TVStore.play(_:)

    func testPlaySongInstallsSingleTrackImmediatelyThenExpandsToBoundedWindow() async throws {
        let count = QueueWindowPolicy.windowLimit + 120
        let songs = (0..<count).map { idx in
            Song(
                id: String(format: "tv29-%04d", idx),
                title: "Song \(idx)",
                albumTitle: "Big Album",
                artistName: "Big Artist",
                trackNumber: idx + 1,
                duration: 180,
                fileFormat: .mp3,
                filePath: "/Music/\(idx).mp3",
                sourceID: "tv-c3-src"
            )
        }
        let (_, library, store) = try await makeFixture(songs: songs)
        defer { Task { await library.stopCatalogMirror() } }
        let chosen = try XCTUnwrap(store.song("tv29-0500"))
        store.play(chosen)
        // Synchronous immediate installation is O(1) single-track without scanning SQLite on @MainActor.
        XCTAssertEqual(store.queue, ["tv29-0500"])
        for _ in 0..<200 where store.queue.count <= 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(store.queue.count, 1)
        XCTAssertLessThanOrEqual(store.queue.count, QueueWindowPolicy.windowLimit)
        XCTAssertEqual(store.queue[store.queueIndex], "tv29-0500")
    }

    // MARK: - TV-30: Streaming scanner avoids retaining whole-source [Song]

    func testScannerStreamingModeOmitsResultSongsArrayWhileRecordingListedIdentities() async throws {
        let existing = Song(
            id: TVScanPipelinePolicy.songID(sourceID: "tv-c3-src", path: "/Folder/Track1.flac"),
            title: "Existing Title",
            albumTitle: "Existing Album",
            artistName: "Existing Artist",
            duration: 210,
            fileFormat: .flac,
            filePath: "/Folder/Track1.flac",
            sourceID: "tv-c3-src",
            fileSize: 4096
        )
        let (_, library, store) = try await makeFixture(songs: [existing])
        defer { Task { await library.stopCatalogMirror() } }
        let catalog = try XCTUnwrap(store.caughtUpCatalog)

        struct StaticLister: TVDirectoryLister {
            let entries: [TVDirEntry]
            func list(_ path: String) async throws -> [TVDirEntry] { entries }
        }
        let lister = StaticLister(entries: [
            TVDirEntry(name: "Track1.flac", isDir: false, size: 4096, path: "/Folder/Track1.flac"),
            TVDirEntry(name: "Track2.flac", isDir: false, size: 4096, path: "/Folder/Track2.flac"),
        ])
        var deliveredIDs: [String] = []
        let result = await store.scanner.scan(
            source: MusicSource(id: "tv-c3-src", name: "Local", type: .local),
            lister: lister,
            dirs: ["/Folder"],
            credential: nil,
            existingSongs: [],
            existingCatalog: catalog,
            retainsResultSongs: false,
            defersMetadata: true,
            onSkeletonBatch: { batch in deliveredIDs.append(contentsOf: batch.map(\.id)) },
            onMetadataBatch: { _ in }
        )
        XCTAssertTrue(result.canCommit)
        XCTAssertTrue(result.songs.isEmpty, "Streaming mode must not hold whole-source [Song] in TVScanResult")
        XCTAssertEqual(result.listedIdentities.count, 2)
        XCTAssertEqual(Set(deliveredIDs), result.listedIdentities)
    }

    func testStreamingCatalogEnrichmentUsesDiskSpoolAndCleansUpTempFiles() async throws {
        actor SpoolTestConnector: SongScanningConnector, ServerCatalogEnrichingConnector {
            let sourceID = "subsonic-spool-src"
            let count: Int
            private var activeScanID: UUID?
            init(count: Int) { self.count = count }
            func connect() async throws {}
            func disconnect() async {}
            func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
            func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
            func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
            func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
            func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
                let sourceID = self.sourceID
                let count = self.count
                return .init { continuation in
                    for idx in 0..<count {
                        let ref: ServerCatalogAlbumReference? = idx.isMultiple(of: 2)
                            ? .init(id: "alb-enriched", taggedArtist: nil)
                            : nil
                        let song = Song(
                            id: "sp-\(idx)",
                            title: "Track \(idx)",
                            artistName: "Soloist",
                            fileFormat: .flac,
                            filePath: "/music/\(idx).flac",
                            sourceID: sourceID,
                            serverCatalogAlbum: ref
                        )
                        continuation.yield(.init(song: song, displayName: song.title, titleMetadataInspected: true))
                    }
                    continuation.finish()
                }
            }
            func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws { activeScanID = scanID }
            func finishCatalogEnrichment(
                scanID: UUID,
                progress: (@Sendable (Int) async -> Void)?
            ) async throws -> ServerCatalogEnrichment? {
                guard activeScanID == scanID else { return nil }
                return .init(albums: [
                    "alb-enriched": .init(
                        id: "alb-enriched",
                        artist: "Various Artists",
                        created: Date(timeIntervalSince1970: 500),
                        libraryID: "lib-1"
                    )
                ])
            }
            func endCatalogEnrichment(scanID: UUID) async {
                if activeScanID == scanID { activeScanID = nil }
            }
        }

        let beforeSpools = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
                .filter { $0.hasPrefix("tv-enrichment-spool-") } ?? []
        )
        let connector = SpoolTestConnector(count: 600)
        let scanner = TVSourceScanner()
        var latestByID: [String: Song] = [:]
        var deliveryCount = 0
        try await scanner.collectCatalogStreaming(from: connector) { song in
            deliveryCount += 1
            latestByID[song.id] = song
        }

        XCTAssertEqual(latestByID.count, 600)
        // 600 initial streaming deliveries + 300 enriched deliveries for album-tagged tracks.
        XCTAssertEqual(deliveryCount, 900)
        XCTAssertEqual(latestByID["sp-0"]?.albumArtistName, "Various Artists")
        XCTAssertEqual(latestByID["sp-0"]?.serverAlbumDateAdded, Date(timeIntervalSince1970: 500))
        XCTAssertEqual(latestByID["sp-0"]?.serverLibraryID, "lib-1")
        XCTAssertNil(latestByID["sp-1"]?.albumArtistName)

        let afterSpools = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
                .filter { $0.hasPrefix("tv-enrichment-spool-") } ?? []
        )
        XCTAssertEqual(afterSpools.subtracting(beforeSpools), [], "Temporary enrichment spool file must be removed after scan")
    }

    // MARK: - TV-31: Off-main SQLite cloud folder topology migration & pruning

    func testCloudFolderTopologyStoreMigratesLegacyJSONAndPrunesDeletedSources() async throws {
        let legacyFileParents: [String: [String: String]] = ["cloud-1": ["f1": "d1"], "dead-src": ["f2": "d2"]]
        let legacyDirParents: [String: [String: String]] = ["cloud-1": ["d1": "root"]]
        let legacyNames: [String: [String: String]] = ["cloud-1": ["d1": "Audiobook One"]]
        let fileURL = tempRoot.appendingPathComponent("album-artist-folders.json")
        let dirURL = tempRoot.appendingPathComponent("folder-directory-parents.json")
        let nameURL = tempRoot.appendingPathComponent("folder-item-names.json")
        try JSONEncoder().encode(legacyFileParents).write(to: fileURL)
        try JSONEncoder().encode(legacyDirParents).write(to: dirURL)
        try JSONEncoder().encode(legacyNames).write(to: nameURL)

        let topologyStore = TVCloudFolderTopologyStore(directoryURL: tempRoot)
        let hydrated = await topologyStore.hydrate(liveSourceIDs: ["cloud-1"], rootNames: [:])
        XCTAssertTrue(hydrated.hasEntries)
        XCTAssertEqual(hydrated.spokenWordTopologies["cloud-1"]?.fileParents, ["f1": "d1"])
        XCTAssertNil(hydrated.spokenWordTopologies["dead-src"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "Legacy JSON removed after SQLite migration")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nameURL.path))

        let afterRemoval = await topologyStore.removeSources(["cloud-1"], rootNames: [:])
        XCTAssertFalse(afterRemoval.hasEntries)
        XCTAssertTrue(afterRemoval.spokenWordTopologies.isEmpty)

        // When the last cloud source is pruned during startup hydrate, TVStore must still
        // push the empty AlbumArtistFolderIndex into MusicLibrary so stale mirror rows are cleared.
        let pruneRoot = tempRoot.appendingPathComponent("prune-last-source", isDirectory: true)
        try FileManager.default.createDirectory(at: pruneRoot, withIntermediateDirectories: true)
        let staleFileURL = pruneRoot.appendingPathComponent("album-artist-folders.json")
        try JSONEncoder().encode(["pruned-cloud": ["f9": "d9"]]).write(to: staleFileURL)
        let pruneSources = SourcesStore(storageDirectoryURL: pruneRoot)
        let pruneLibrary = MusicLibrary(
            storageDirectory: pruneRoot,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        defer { Task { await pruneLibrary.stopCatalogMirror() } }
        await pruneLibrary.waitForPendingIndex()
        await pruneLibrary.waitForCatalogMirror()
        let pruneStore = TVStore(
            sourcesStore: pruneSources,
            library: pruneLibrary,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: pruneRoot.appendingPathComponent("session.json"))
        )
        pruneLibrary.updateAlbumArtistFolders(AlbumArtistFolderIndex(parentsBySource: ["pruned-cloud": ["f9": "d9"]]))
        XCTAssertEqual(pruneLibrary.receivedAlbumArtistFolders?.parentsBySource["pruned-cloud"], ["f9": "d9"])
        await pruneStore.hydrateCloudFolderTopologies()
        XCTAssertEqual(pruneLibrary.receivedAlbumArtistFolders, .empty)
    }

    // MARK: - TV-37: Palette scope parity between read (hasCachedPalette) and write (accept)

    func testArtworkViewPaletteScopeConsistency() {
        // Album card (coverKey present, requestedSongID nil): album-scoped even when a fallback songID is resolved.
        XCTAssertFalse(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: nil, resolvedSongID: "song-1", override: .automatic
        ))
        // Song-scoped caller passing both album coverKey and songID without album override: song-scoped.
        XCTAssertTrue(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: .automatic
        ))
        XCTAssertTrue(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: nil
        ))
        // Song-scoped caller with explicit album override (.uploaded / .selectedSong): album-scoped.
        XCTAssertFalse(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: .uploaded("up-1")
        ))
        XCTAssertFalse(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: .selectedSong("song-2")
        ))
        // Pure song view without album coverKey: song-scoped.
        XCTAssertTrue(TVArtworkView.isSongScopedPalette(
            coverKey: "", requestedSongID: nil, resolvedSongID: "song-1", override: nil
        ))
    }

    // MARK: - TV-33: Bounded LRU TVMetadataInspectionStore with disk sidecar & source pruning

    func testMetadataInspectionStoreBoundsResidentMemoryPrunesSourcesAndReleasesCaches() async throws {
        let storeURL = tempRoot.appendingPathComponent("inspections.json")
        let store = TVMetadataInspectionStore(url: storeURL, flushDelay: .seconds(600), maxResidentEntries: 24)
        let songsA = (0..<60).map { idx in
            Song(id: "a-\(idx)", title: "Track A \(idx)", artistName: "Artist", duration: 180,
                 fileFormat: .mp3, filePath: "/A/\(idx).mp3", sourceID: "src-a")
        }
        let songsB = (0..<10).map { idx in
            Song(id: "b-\(idx)", title: "Track B \(idx)", artistName: "Artist", duration: 180,
                 fileFormat: .mp3, filePath: "/B/\(idx).mp3", sourceID: "src-b")
        }
        for song in songsA + songsB {
            await store.record(song, complete: true)
        }
        await store.flush()
        let residentCount = await store.residentEntryCount
        XCTAssertLessThanOrEqual(residentCount, 24, "Resident cache must enforce LRU cap")

        // Evicted entries remain readable via the SQLite sidecar index.
        let firstCurrent = await store.isCurrent(songsA[0])
        let lastCurrent = await store.isCurrent(songsB[9])
        XCTAssertTrue(firstCurrent)
        XCTAssertTrue(lastCurrent)

        // Source removal prunes entries from memory and disk.
        await store.removeEntries(forSourceIDs: ["src-a"])
        let removedCurrent = await store.isCurrent(songsA[0])
        let keptCurrent = await store.isCurrent(songsB[0])
        XCTAssertFalse(removedCurrent)
        XCTAssertTrue(keptCurrent)

        // Memory pressure releases all resident entries.
        await store.releaseMemoryCaches()
        let afterRelease = await store.residentEntryCount
        XCTAssertEqual(afterRelease, 0)
    }

    // MARK: - TV-34 & TV-38: Memory pressure trim and source artifact cleanup

    func testMemoryPressureTrimClearsRebuildableCachesAndSourceCleanupDeletesCheckpoints() async throws {
        let song = Song(
            id: "c3-clean-1", title: "Track", albumTitle: "Alb", artistName: "Art",
            duration: 180, fileFormat: .mp3, filePath: "/Music/1.mp3", sourceID: "tv-c3-src"
        )
        let (_, library, store) = try await makeFixture(songs: [song])
        defer { Task { await library.stopCatalogMirror() } }

        // Populate rebuildable caches
        store.likedAlbumsCache = (1, 1, [Album(id: "a1", title: "A1")])
        store.recentlyAddedAlbumIDsCache = (false, ["a1"])
        store.musicVideoBrowse.songIDsCache = (1, ["mv-1"])
        store.releaseRebuildableCachesForMemoryPressure(keepingActivePlayback: false)
        XCTAssertNil(store.likedAlbumsCache)
        XCTAssertNil(store.recentlyAddedAlbumIDsCache)
        XCTAssertNil(store.musicVideoBrowse.songIDsCache)

        // Create scan checkpoints + deletion hold + auth failure and verify cleanupSourceState removes them
        let cpDir = tempRoot.appendingPathComponent("scan-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: cpDir, withIntermediateDirectories: true)
        let hash = TVScanPipelinePolicy.hash32("tv-c3-src")
        let cpFile = cpDir.appendingPathComponent(hash + ".json")
        let missingFile = cpDir.appendingPathComponent(hash + "-missing.json")
        try Data("{}".utf8).write(to: cpFile)
        try Data("{}".utf8).write(to: missingFile)
        store.sourceAuthenticationFailures.insert("tv-c3-src")
        store.setCatalogDeletionHold(TVCatalogDeletionHold(songCount: 3, remainingScans: 1), for: "tv-c3-src")

        store.cleanupSourceState(sourceIDs: ["tv-c3-src"], removesPersistedArtifacts: true)
        XCTAssertFalse(store.sourceAuthenticationFailures.contains("tv-c3-src"))
        XCTAssertNil(store.catalogDeletionHolds["tv-c3-src"])
        for _ in 0..<100 where FileManager.default.fileExists(atPath: missingFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cpFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingFile.path))
    }

    // MARK: - TV-36: Untruncated folderMarkAlbumPlan past 5,000 rows

    func testFolderMarkAlbumPlanCoversAlbumsPast5000Rows() async throws {
        let total = LibraryScale.maxMaterializedRows + 40
        let songs = (0..<total).map { idx -> Song in
            let alb = idx / 10
            var song = Song(
                id: "tv36-\(idx)", title: "Track \(idx)", albumTitle: "Album \(alb)", artistName: "Artist",
                trackNumber: idx % 10 + 1, duration: 120, fileFormat: .flac,
                filePath: "/Music/Album-\(alb)/\(idx).flac", sourceID: "tv-c3-src"
            )
            song.albumID = "alb-\(alb)"
            return song
        }
        let (_, library, store) = try await makeFixture(songs: songs)
        defer { Task { await library.stopCatalogMirror() } }
        let maybePlan = await store.folderMarkAlbumPlan(sourceID: "tv-c3-src")
        let plan = try XCTUnwrap(maybePlan)
        let expectedFolder = "/Music/Album-\((total - 1) / 10)"
        XCTAssertEqual(plan.folders.count, total / 10, "All albums across 5,040 rows must be present without 5,000-row truncation")
        let lastAlbumEntry = try XCTUnwrap(plan.folders.first { $0.value == expectedFolder })
        let maybeAlbumSongs = await store.folderMarkSongsForAlbum(
            sourceID: "tv-c3-src",
            rowids: plan.rowidsByAlbum[lastAlbumEntry.key] ?? [],
            pendingSongs: plan.pendingSongsByAlbum[lastAlbumEntry.key] ?? []
        )
        let albumSongs = try XCTUnwrap(maybeAlbumSongs)
        XCTAssertEqual(albumSongs.count, 10)
    }

    // MARK: - TV-39: Off-main rating playlists, MV IDs & no sync recommendation fallback

    func testOffMainRatingPlaylistsAndRecommendationReturnsEmptyWhenCatalogUnreadable() async throws {
        let songs = (0..<4).map { idx in
            Song(
                id: "tv39-\(idx)", title: "Song \(idx)", albumTitle: "Alb", artistName: "Art",
                trackNumber: idx + 1, duration: 180, fileFormat: .flac,
                filePath: "/Music/\(idx).flac", sourceID: "tv-c3-src"
            )
        }
        let (_, library, store) = try await makeFixture(songs: songs)
        defer { Task { await library.stopCatalogMirror() } }
        library.updateLibraryReview(for: .song("tv39-0"), rating: 5, comment: "")
        library.updateLibraryReview(for: .song("tv39-1"), rating: 4, comment: "")
        await store.prepareRatingPlaylists()
        XCTAssertEqual(store.ratingPlaylists.map(\.count), [1, 2, 2])

        // When catalog mirror is unreadable, recommendations return [] instead of running a sync main-thread scan.
        library.catalogHost?.mirror.holdUnreadableForTesting(true)
        TVRecommendationCandidatesCache.shared.clear()
        let empty = await store.recommendationCandidates(limit: 8)
        library.catalogHost?.mirror.holdUnreadableForTesting(false)
        XCTAssertTrue(empty.isEmpty)
    }

    // MARK: - TV-60: Top Shelf strict ImageIO downsampling & zero raw passthrough

    func testTopShelfDownsamplingBoundsOversizedImageAndRejectsCorruptData() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let big = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 2400), format: format).image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2400, height: 2400))
        }
        let pngData = try XCTUnwrap(big.pngData())

        let downsampled = try XCTUnwrap(TopShelfPublisher.downsampledTopShelfJPEG(pngData))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(downsampled as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let width = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThanOrEqual(max(width, height), 1_216)

        let logoJPEG = try XCTUnwrap(TopShelfPublisher.radioLogoCover(pngData))
        let logoSrc = try XCTUnwrap(CGImageSourceCreateWithData(logoJPEG as CFData, nil))
        let logoProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(logoSrc, 0, nil) as? [CFString: Any])
        XCTAssertLessThanOrEqual(try XCTUnwrap(logoProps[kCGImagePropertyPixelWidth] as? Int), 1_216)

        // Corrupt bytes must return nil (never raw un-downsampled pass-through).
        XCTAssertNil(TopShelfPublisher.downsampledTopShelfJPEG(Data("corrupt-image-bytes".utf8)))
        XCTAssertNil(TopShelfPublisher.downsampledTopShelfJPEG(Data()))
        XCTAssertNil(TopShelfPublisher.radioLogoCover(Data("corrupt-logo-bytes".utf8)))
    }
}
#endif
