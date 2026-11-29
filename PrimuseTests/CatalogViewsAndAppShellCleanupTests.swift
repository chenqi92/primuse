import Foundation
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
            artistNameConfiguration: .defaultValue,
            startsUnloaded: true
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
        XCTAssertFalse(CatalogUpgradeMigrationState.failed("io").showsProgressUI)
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
        XCTAssertFalse(library.isReady)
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
        XCTAssertFalse(library.isReady)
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

        XCTAssertFalse(library.isReady)
    }
}
#endif
