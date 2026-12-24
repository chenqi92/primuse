import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

#if !os(tvOS)
@MainActor
final class CatalogViewsAndAppShellCleanupTests: XCTestCase {
    private var rootDirectory: URL!
    private var libraries: [MusicLibrary] = []

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogViewsAndAppShellCleanupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for library in libraries {
            await library.stopCatalogMirror()
        }
        libraries.removeAll()
        try? FileManager.default.removeItem(at: rootDirectory)
        try await super.tearDown()
    }

    private func makeCatalogOnlyLibrary(named name: String) throws -> MusicLibrary {
        let dir = rootDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let library = MusicLibrary(
            storageDirectory: dir,
            artistNameConfiguration: .defaultValue
        )
        libraries.append(library)
        return library
    }

    private static func makeSong(
        id: String,
        title: String,
        album: String? = "Skyline",
        artist: String? = "Ada",
        albumArtist: String? = "Ada",
        track: Int? = 1,
        path: String,
        source: String = "source-a",
        genre: String? = "Electronic",
        lyricsFileName: String? = nil,
        isAmbientSound: Bool = false
    ) -> Song {
        var song = Song(
            id: id,
            title: title,
            albumTitle: album,
            artistName: artist,
            albumArtistName: albumArtist,
            trackNumber: track,
            discNumber: 1,
            duration: 210,
            fileFormat: .flac,
            filePath: path,
            sourceID: source,
            genre: isAmbientSound ? "White Noise" : genre,
            year: 2025,
            lyricsFileName: lyricsFileName
        )
        song.dateAdded = Date(timeIntervalSince1970: 1_720_000_000 + Double(track ?? 0))
        return song
    }

    func testUpgradeMigrationProgressUIThresholdAndPageReadiness() {
        XCTAssertFalse(CatalogUpgradeMigrationState.idle.showsProgressUI)
        XCTAssertFalse(CatalogUpgradeMigrationState.ready.showsProgressUI)
        // 升级没做成时曲库读不了:页面让位给说明卡片,不留一页空白。
        XCTAssertTrue(CatalogUpgradeMigrationState.failed("io").showsProgressUI)
        XCTAssertFalse(
            CatalogUpgradeMigrationState.migrating(
                imported: 19_999, total: 19_999, phase: .importingSongs
            ).showsProgressUI
        )
        XCTAssertTrue(
            CatalogUpgradeMigrationState.migrating(
                imported: 0, total: 20_000, phase: .importingSongs
            ).showsProgressUI
        )
        XCTAssertTrue(
            CatalogUpgradeMigrationState.migrating(
                imported: 20_000, total: 45_000, phase: .rebuildingGroups
            ).showsProgressUI
        )

        let tracker = CatalogUpgradeMigrationTracker()
        XCTAssertEqual(tracker.state, .idle)
        tracker.update(.migrating(imported: 4_000, total: 25_000, phase: .importingSongs))
        XCTAssertTrue(tracker.state.isMigrating)
        XCTAssertTrue(tracker.state.showsProgressUI)
        tracker.update(.ready)
        XCTAssertFalse(tracker.state.isMigrating)
        XCTAssertFalse(tracker.state.showsProgressUI)

        XCTAssertTrue(LibraryPageReadiness.always.showsContent(isUsable: false, isReady: false))
        XCTAssertFalse(LibraryPageReadiness.catalog.showsContent(isUsable: false, isReady: false))
        XCTAssertTrue(LibraryPageReadiness.catalog.showsContent(isUsable: true, isReady: false))
    }

    func testCatalogSurfaceCountsSearchSupportAndBoundedCollectionsWithoutSongModel() async throws {
        let library = try makeCatalogOnlyLibrary(named: "surface-counts")
        XCTAssertTrue(library.isUsable)

        let s1 = Self.makeSong(
            id: "s-1", title: "Dawn", album: "Skyline", artist: "Ada", track: 1,
            path: "/Music/Ada/Skyline/01.flac"
        )
        let s2 = Self.makeSong(
            id: "s-2", title: "Dusk", album: "Skyline", artist: "Ada", track: 2,
            path: "/Music/Ada/Skyline/02.flac"
        )
        let s3 = Self.makeSong(
            id: "s-3", title: "Harbor", album: "Tide", artist: "Ben", albumArtist: "Ben",
            track: 1, path: "/Music/Ben/Tide/01.flac", genre: "Jazz"
        )
        let ambient = Self.makeSong(
            id: "amb-1", title: "Rainforest", album: nil, artist: nil, albumArtist: nil,
            track: 1, path: "/Ambient/rain.flac", genre: nil, isAmbientSound: true
        )

        library.addSongs([s1, s2, s3, ambient], affectedSourceIDs: ["source-a"], pruneMissingSongs: false)
        let playlist = library.createPlaylist(name: "Evening", songIDs: ["s-2", "s-3"])
        library.catalogHost?.flushAuthoritativeWritesSync()

        await LibraryCountsModel.shared(for: library)?.refreshNow()

        let hubCounts = try XCTUnwrap(LibraryHubCatalogCountsModel.shared(for: library)?.readableCounts)
        XCTAssertEqual(hubCounts.visibleSongCount, 4)
        XCTAssertEqual(hubCounts.music, 3)
        XCTAssertEqual(hubCounts.albums, 2)
        XCTAssertEqual(hubCounts.artists, 2)
        XCTAssertEqual(hubCounts.ambient, 1)

        let playbackCounts = try XCTUnwrap(PlaybackSurfaceCountsModel.counts(for: library))
        XCTAssertEqual(playbackCounts.visibleSongCount, 4)
        XCTAssertEqual(playbackCounts.music, 3)
        XCTAssertEqual(PlaybackSurfaceCountsModel.visibleSongCount(in: library), 4)
        XCTAssertEqual(PlaybackSurfaceCountsModel.musicSongCount(in: library), 3)

        let reader = try XCTUnwrap(library.readableCatalogReader)
        let presence = try await reader.presenceCounts()
        XCTAssertEqual(presence.musicSongCount, 3)
        XCTAssertEqual(presence.albums, 2)
        XCTAssertEqual(presence.artists, 2)

        XCTAssertTrue(SearchCatalogSupport.answersFromCatalog(library))
        XCTAssertFalse(SearchCatalogSupport.libraryIsEmpty(library))
        XCTAssertEqual(SearchCatalogSupport.countText(.music, library), "3")
        XCTAssertEqual(SearchCatalogSupport.countText(.albums, library), "2")
        XCTAssertEqual(SearchCatalogSupport.countText(.artists, library), "2")
        XCTAssertFalse(SearchCatalogSupport.needsTheSongModel(library, query: "dusk", scope: nil, intelligent: true))

        let ambientLoaded = await SearchCatalogSupport.catalogAmbientSongs(library)
        XCTAssertEqual(ambientLoaded?.map(\.id), ["amb-1"])
        XCTAssertEqual(SearchCatalogSupport.ambientSongsForPlayback(library).map(\.id), ["amb-1"])

        let skyline = try XCTUnwrap(library.catalogAlbums().first { $0.title == "Skyline" })
        let ada = try XCTUnwrap(library.catalogArtists().first { $0.name == "Ada" })
        let electronic = try XCTUnwrap(library.catalogGenres().first { $0.name == "Electronic" })

        XCTAssertEqual(library.albumSongs(skyline.id).map(\.id), ["s-1", "s-2"])
        XCTAssertEqual(library.artistSongs(ada.id).map(\.id), ["s-1", "s-2"])
        XCTAssertEqual(library.genreSongs(electronic.id).map(\.id), ["s-1", "s-2"])
        XCTAssertEqual(library.playlistSongs(playlist.id).map(\.id), ["s-2", "s-3"])
        XCTAssertEqual(SearchResultActionTarget.album(skyline.id).songs(in: library).map(\.id), ["s-1", "s-2"])
        XCTAssertEqual(
            SearchCollectionResult(target: .playlist(playlist.id), title: "Evening", detail: "")
                .songs(in: library).map(\.id),
            ["s-2", "s-3"]
        )
        XCTAssertTrue(library.isReady)
    }

    /// 退到后台、内存告警那一行:不开诊断模式也说得出占了多少、几份常驻表多大、还有哪几项在跑。
    func testMemoryLineNamesFootprintResidentRowsAndRunningJobs() throws {
        let library = try makeCatalogOnlyLibrary(named: "memory-line")
        library.playlistSongIDs = ["one": ["a", "b"], "two": ["c"]]
        XCTAssertEqual(library.residentRowSummary, "artistArtworkRows=0 playlistMembers=3 tombstones=0")

        let first = HeavyJobLedger.begin("test.walk")
        let second = HeavyJobLedger.begin("test.table")
        let line = MemoryResidencyLog.line("entered background", rows: library.residentRowSummary)
        for part in ["Memory trim: entered background ", " footprint=", " peak=", " internal=", " compressed=", " graphics=",
                     " mallocInUse=", " mallocAllocated=", " playlistMembers=3 ", " folderNodes=", "test.walk ", "test.table "] {
            XCTAssertTrue(line.contains(part), "\(part) missing in: \(line)")
        }
        XCTAssertFalse(MemoryResidencyLog.line("playing", rows: "", includesHeap: false).contains("mallocInUse"))

        HeavyJobLedger.end(first)
        XCTAssertFalse(HeavyJobLedger.runningJobs().contains("test.walk"))
        XCTAssertTrue(HeavyJobLedger.runningJobs().contains("test.table"))
        HeavyJobLedger.end(second)
        XCTAssertFalse(HeavyJobLedger.runningJobs().contains("test.table"))
    }

    func testSidecarDeletionAndCarPlayProjectionUseCatalogOnly() async throws {
        let library = try makeCatalogOnlyLibrary(named: "sidecars-and-carplay")

        let dedicated = Self.makeSong(
            id: "ded-1", title: "Solo", path: "/Music/Solo/track.flac",
            lyricsFileName: "/Music/Solo/track.lrc"
        )
        let sharedA = Self.makeSong(
            id: "shr-a", title: "Part A", track: 1, path: "/Music/Shared/track.flac",
            lyricsFileName: "/Music/Shared/track.lrc"
        )
        let sharedB = Self.makeSong(
            id: "shr-b", title: "Part B", track: 2, path: "/Music/Shared/track.mp3",
            lyricsFileName: "/Music/Shared/track.lrc"
        )
        let cue1 = Self.makeSong(
            id: "cue-1", title: "Cue 1", track: 1, path: "/Music/Cue/disc.flac",
            lyricsFileName: "/Music/Cue/disc.lrc"
        )
        let cue2 = Self.makeSong(
            id: "cue-2", title: "Cue 2", track: 2, path: "/Music/Cue/disc.flac",
            lyricsFileName: "/Music/Cue/disc.lrc"
        )
        let ambient = Self.makeSong(
            id: "amb-2", title: "Ocean", album: nil, artist: nil, albumArtist: nil,
            track: 1, path: "/Ambient/ocean.flac", genre: nil, isAmbientSound: true
        )

        library.addSongs(
            [dedicated, sharedA, sharedB, cue1, cue2, ambient],
            affectedSourceIDs: ["source-a"],
            pruneMissingSongs: false
        )
        library.catalogHost?.flushAuthoritativeWritesSync()

        let deleteDedicated = await CatalogSidecarDeletion.shouldDeleteSidecars(for: dedicated, in: library)
        XCTAssertTrue(deleteDedicated)

        let deleteShared = await CatalogSidecarDeletion.shouldDeleteSidecars(for: sharedA, in: library)
        XCTAssertFalse(deleteShared)

        let deleteSingleCueSegment = await CatalogSidecarDeletion.shouldDeleteSidecars(
            for: cue1, in: library, excludingSameFilePath: false
        )
        XCTAssertFalse(deleteSingleCueSegment)

        let deleteWholeCueAudioFile = await CatalogSidecarDeletion.shouldDeleteSidecars(
            for: cue1, in: library, excludingSameFilePath: true
        )
        XCTAssertTrue(deleteWholeCueAudioFile)

        #if os(iOS)
        let input = CarPlayEditorCatalog.memoryInput(
            library,
            wanted: [.recentlyAdded],
            now: Date(timeIntervalSince1970: 1_720_000_500),
            intelligentOrder: [],
            recentIDs: [],
            intents: []
        )
        let projected = CarPlayEditorCatalog.project(input)
        XCTAssertFalse(projected.recent.map(\.id).contains("amb-2"))
        XCTAssertTrue(projected.recent.map(\.id).contains("ded-1"))
        #endif

        XCTAssertTrue(library.isReady)
    }

    func testSnapshotReplaceProgressUIThresholdAndTrackerState() throws {
        XCTAssertFalse(CatalogSnapshotReplaceState.idle.showsProgressUI)
        XCTAssertFalse(
            CatalogSnapshotReplaceState.replacing(
                imported: 4_999, total: 4_999, phase: .importingSongs
            ).showsProgressUI
        )
        XCTAssertTrue(
            CatalogSnapshotReplaceState.replacing(
                imported: 0, total: 5_000, phase: .importingSongs
            ).showsProgressUI
        )
        XCTAssertTrue(
            CatalogSnapshotReplaceState.replacing(
                imported: 24_229, total: 24_229, phase: .rebuildingGroups
            ).showsProgressUI
        )

        let library = try makeCatalogOnlyLibrary(named: "snapshot-progress-state")
        let tracker = try XCTUnwrap(library.catalogHost?.migrationTracker)
        XCTAssertEqual(tracker.snapshotReplaceState, .idle)
        XCTAssertFalse(library.showsCatalogProgressUI)

        tracker.updateSnapshotReplace(.replacing(imported: 2_048, total: 24_229, phase: .importingSongs))
        XCTAssertTrue(tracker.snapshotReplaceState.showsProgressUI)
        XCTAssertTrue(library.showsCatalogProgressUI)

        tracker.updateSnapshotReplace(.idle)
        XCTAssertEqual(tracker.snapshotReplaceState, .idle)
        XCTAssertFalse(library.showsCatalogProgressUI)
    }

    func testFavoriteCollectionMembershipSkipsSynchronousCatalogScanWhilePreparing() async throws {
        let dir = rootDirectory.appendingPathComponent("preparing-hub-pins", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let seed = MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue)
        let s1 = Self.makeSong(
            id: "prep-1", title: "Dawn", album: "Skyline", artist: "Ada", track: 1,
            path: "/Music/Ada/Skyline/01.flac"
        )
        seed.addSongs([s1], affectedSourceIDs: ["source-a"], pruneMissingSongs: false)
        let playlist = seed.createPlaylist(name: "Morning", songIDs: ["prep-1"])
        guard case .success = await seed.persistNowAndWait() else {
            return XCTFail("Seed library failed to persist")
        }
        let skyline = try XCTUnwrap(seed.catalogAlbums().first { $0.title == "Skyline" })
        await seed.stopCatalogMirror()

        let suiteName = "preparing-pins-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: FavoriteCollectionStore.migrationKey)
        defaults.set(LibraryPinStorage.encode([
            FavoriteCollectionStore.anchor,
            QuickAccessPinReference(kind: .playlist, itemID: playlist.id),
        ]), forKey: LibraryPinStorage.defaultsKey)

        let likes = LibraryFavoritesStore(fileURL: dir.appendingPathComponent("likes.json"))
        likes.setLiked(true, album: skyline)
        likes.setLiked(true, artistNamed: "Ada")
        let store = FavoriteCollectionStore(
            defaults: defaults,
            favorites: likes,
            cloud: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )

        let preparing = MusicLibrary.makePreparing(storageDirectory: dir)
        libraries.append(preparing)
        XCTAssertNotNil(preparing.catalogHost)
        XCTAssertFalse(preparing.isUsable)

        XCTAssertFalse(store.answersAlbumsAndArtists(library: preparing))
        XCTAssertNil(
            LibraryHubPins.visible(
                library: preparing, playlists: [playlist], folderIndex: nil, store: store
            )
        )
        let preparingRefs = store.references(library: preparing)
        XCTAssertFalse(preparingRefs.contains { $0.kind == .album || $0.kind == .artist })
        XCTAssertTrue(preparingRefs.contains(QuickAccessPinReference(kind: .playlist, itemID: playlist.id)))

        let prepared = await MusicLibrary.prepareStartup(
            storageDirectory: dir,
            artistNameConfiguration: .defaultValue
        )
        await preparing.publishAsync(prepared)
        XCTAssertTrue(preparing.isUsable)

        let deadline = ContinuousClock.now + .seconds(10)
        while !store.answersAlbumsAndArtists(library: preparing), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.answersAlbumsAndArtists(library: preparing))
        let visible = try XCTUnwrap(
            LibraryHubPins.visible(
                library: preparing, playlists: [playlist], folderIndex: nil, store: store
            )
        )
        XCTAssertTrue(visible.contains(QuickAccessPinReference(kind: .album, itemID: skyline.id)))
        XCTAssertTrue(visible.contains { $0.kind == .artist })
    }

    func testReloadFromDiskInBackgroundReplacesExternalSnapshotOffMainActorAndReportsPhases() async throws {
        let dir = rootDirectory.appendingPathComponent("async-external-replace", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let ranOnMainThread = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let recordedPhases = OSAllocatedUnfairLock<[(Int, Int, CatalogUpgradeMigrationPhase)]>(initialState: [])
        let writer: @Sendable (LibraryCatalog, [Song], String?) throws -> Void = { catalog, songs, importID in
            ranOnMainThread.withLock { $0 = Thread.isMainThread }
            try LibraryCatalogMirror.defaultReplaceAll(
                in: catalog,
                songs: songs,
                snapshotImportID: importID,
                chunkSize: 2,
                onProgress: { imported, total, phase in
                    recordedPhases.withLock { $0.append((imported, total, phase)) }
                }
            )
        }

        let library = MusicLibrary(
            storageDirectory: dir,
            artistNameConfiguration: .defaultValue,
            catalogSnapshotWriter: writer
        )
        libraries.append(library)
        let oldSong = Self.makeSong(id: "old-1", title: "Old", path: "/Music/Old/01.flac")
        library.addSongs([oldSong], affectedSourceIDs: ["source-a"], pruneMissingSongs: false)
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Initial persist failed")
        }

        let incomingSongs = [
            Self.makeSong(id: "new-1", title: "Alpha", album: "Horizon", artist: "Ada", track: 1, path: "/Music/H/01.flac"),
            Self.makeSong(id: "new-2", title: "Beta", album: "Horizon", artist: "Ada", track: 2, path: "/Music/H/02.flac"),
            Self.makeSong(id: "new-3", title: "Gamma", album: "Summit", artist: "Ben", albumArtist: "Ben", track: 1, path: "/Music/S/01.flac"),
        ]
        let incomingSnapshot = MusicLibrary.Snapshot(songs: incomingSongs, playlists: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(incomingSnapshot).write(
            to: dir.appendingPathComponent("library-cache.json"),
            options: .atomic
        )

        await library.reloadFromDiskInBackground(preferExternalSnapshot: true)

        XCTAssertEqual(ranOnMainThread.withLock { $0 }, false)
        let phases = recordedPhases.withLock { $0 }
        XCTAssertTrue(phases.contains { $0.0 == 2 && $0.1 == 3 && $0.2 == .importingSongs })
        XCTAssertTrue(phases.contains { $0.0 == 3 && $0.1 == 3 && $0.2 == .importingSongs })
        XCTAssertEqual(Set(library.songs.map(\.id)), ["new-1", "new-2", "new-3"])
        XCTAssertEqual(Set(library.catalogAlbums().map(\.title)), ["Horizon", "Summit"])

        let freshCatalog = try LibraryCatalog(path: rootDirectory.appendingPathComponent("fresh-replace.sqlite").path)
        try? freshCatalog.setGroupingConfiguration(
            LibraryGroupingConfiguration(unknownArtist: "Custom Unknown")
        ) { true }
        let freshPhases = OSAllocatedUnfairLock<[(Int, Int, CatalogUpgradeMigrationPhase)]>(initialState: [])
        try LibraryCatalogMirror.defaultReplaceAll(
            in: freshCatalog,
            songs: incomingSongs,
            snapshotImportID: "imp-1",
            chunkSize: 2,
            onProgress: { imported, total, phase in
                freshPhases.withLock { $0.append((imported, total, phase)) }
            }
        )
        XCTAssertTrue(freshPhases.withLock { $0 }.contains { $0.0 == 3 && $0.1 == 3 && $0.2 == .rebuildingGroups })
        XCTAssertEqual(try freshCatalog.mirrorMetadata("snapshot.lastImportID"), "imp-1")
    }
}
#endif
