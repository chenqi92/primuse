import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class CatalogAuthoritativeWriteTests: XCTestCase {
    private var rootDirectory: URL!
    private var libraries: [MusicLibrary] = []

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogAuthoritativeWriteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        LibraryCatalogHost.importBatchHookForTesting = nil
        LibraryCatalogHost.importBatchSizeForTesting = nil
        CatalogUpgradeLaunchSession.overrideIDForTesting = nil
        CatalogAuthoritativeBootstrapPlan.retiredLegacyFilesRetentionForTesting = nil
        for library in libraries {
            await library.stopCatalogMirror()
        }
        libraries.removeAll()
        try? FileManager.default.removeItem(at: rootDirectory)
        try await super.tearDown()
    }

    private func makeSubdirectory(_ name: String) throws -> URL {
        let dir = rootDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func track(_ library: MusicLibrary) -> MusicLibrary {
        libraries.append(library)
        return library
    }

    private static func makeSong(
        id: String,
        title: String,
        album: String? = " Horizon ",
        artist: String? = "Ada",
        albumArtist: String? = "Ada",
        track: Int? = 1,
        path: String,
        source: String = "source-a",
        genre: String? = "Pop",
        format: AudioFormat = .flac
    ) -> Song {
        var song = Song(
            id: id,
            title: title,
            albumTitle: album?.trimmingCharacters(in: .whitespaces),
            artistName: artist,
            albumArtistName: albumArtist,
            trackNumber: track,
            discNumber: 1,
            duration: 210,
            fileFormat: format,
            filePath: path,
            sourceID: source,
            genre: genre,
            year: 2024
        )
        song.dateAdded = Date(timeIntervalSince1970: 1_710_000_000)
        return song
    }

    // MARK: - 1. Direct authoritative writes across all 9 mutation families

    func testAllNineMutationFamiliesWriteDirectlyToAuthoritativeCatalogWithoutLegacySongStore() async throws {
        let dir = try makeSubdirectory("direct-families")
        let fm = FileManager.default

        let library = track(MusicLibrary(
            storageDirectory: dir,
            artistNameConfiguration: .defaultValue
        ))

        XCTAssertEqual(library.upgradeMigrationState, .ready)
        XCTAssertTrue(library.isUsable)
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("library-songs.sqlite").path))

        // Family 1: addSongs (non-pruning + synchronous pruneMissingSongs: true)
        let a1 = Self.makeSong(id: "a-1", title: "Twin Star", album: "Skyline", artist: "Ada", track: 1,
                               path: "/Music/Ada/Skyline/01.flac", source: "source-a")
        let a2 = Self.makeSong(id: "a-2", title: "Night Walk", album: "Skyline", artist: "Ada", track: 2,
                               path: "/Music/Ada/Skyline/02.flac", source: "source-a")
        let a3 = Self.makeSong(id: "a-3", title: "Disposable", album: "Skyline", artist: "Ada", track: 3,
                               path: "/Music/Ada/Skyline/03.flac", source: "source-a")
        let bTwin = Self.makeSong(id: "b-twin", title: "Twin Star", album: "Skyline", artist: "Ada", track: 1,
                                  path: "/Mirror/Ada/Skyline/01.flac", source: "source-b")
        let bExtra = Self.makeSong(id: "b-extra", title: " Cloud Echo ", album: "Mirror Sky", artist: "Ben",
                                   albumArtist: "Ben", track: 1, path: "/Mirror/Ben/01.flac", source: "source-b")

        library.addSongs([a1, a2, a3, bTwin, bExtra], affectedSourceIDs: ["source-a", "source-b"], pruneMissingSongs: false)
        // Immediate read-after-write via pendingWrites overlay before async drain:
        XCTAssertEqual(library.song(id: "a-1")?.title, "Twin Star")
        XCTAssertEqual(library.visibleSong(id: "b-extra")?.artistName, "Ben")

        let playlist = library.createPlaylist(name: "Favorites", songIDs: ["a-1", "a-2"])
        // Synchronous pruning addSongs on source-a drops a-1 (replaced in playlist by sibling b-twin):
        library.addSongs([a2, a3], affectedSourceIDs: ["source-a"], notifyRemovals: true, pruneMissingSongs: true)
        XCTAssertNil(library.song(id: "a-1"))
        XCTAssertEqual(library.songIDs(forPlaylist: playlist.id), ["b-twin", "a-2"])

        // Family 2: replaceSong + regrouping replaceSongs
        var editedA2 = try XCTUnwrap(library.storedSong(id: "a-2"))
        editedA2.duration = 245
        editedA2.albumTitle = "Afterglow"
        library.replaceSong(editedA2)
        XCTAssertEqual(library.song(id: "a-2")?.duration, 245)
        XCTAssertEqual(library.song(id: "a-2")?.albumTitle, "Afterglow")

        var regroupedA3 = try XCTUnwrap(library.storedSong(id: "a-3"))
        regroupedA3.albumTitle = "Afterglow"
        regroupedA3.artistName = "Ada"
        library.replaceSongs([regroupedA3])
        XCTAssertEqual(library.visibleSong(id: "a-3")?.albumTitle, "Afterglow")

        // Family 3: deleteSongs
        let deletedCounts = library.deleteSongs([regroupedA3])
        XCTAssertEqual(deletedCounts["source-a"], 1)
        XCTAssertNil(library.song(id: "a-3"))
        XCTAssertNil(library.visibleSong(id: "a-3"))

        // Family 4: remapSongIDs
        library.setLiked(songID: "a-2", isLiked: true, propagatesServerMutation: false)
        library.remapSongIDs(["a-2": "a-2-renamed"])
        XCTAssertNil(library.song(id: "a-2"))
        XCTAssertEqual(library.song(id: "a-2-renamed")?.albumTitle, "Afterglow")
        XCTAssertTrue(library.isLiked(songID: "a-2-renamed"))
        XCTAssertEqual(library.songIDs(forPlaylist: playlist.id), ["b-twin", "a-2-renamed"])

        // Family 5: updateLyricsText
        library.updateLyricsText(["a-2-renamed": "[00:01.00] First line"])
        XCTAssertEqual(library.song(id: "a-2-renamed")?.lyricsText, "[00:01.00] First line")

        // Family 6: updateAssetReferences
        library.updateAssetReferences(songID: "a-2-renamed", coverRef: "cover-v2.jpg", lyricsRef: "lyric-v2.lrc")
        library.flushPendingAssetReferencePatches()
        XCTAssertEqual(library.song(id: "a-2-renamed")?.coverArtFileName, "cover-v2.jpg")
        XCTAssertEqual(library.song(id: "a-2-renamed")?.lyricsFileName, "lyric-v2.lrc")

        // Family 7: updateAutomaticArtistArtworkCatalogOffMain
        func syncItem(_ path: String, parent: String, directory: Bool = false, songIDs: [String] = []) -> SourceSyncIndexedItem {
            SourceSyncIndexedItem(
                stableKey: path, path: path, displayName: (path as NSString).lastPathComponent,
                parentPath: parent, isDirectory: directory, songIDs: songIDs,
                size: 128, modifiedDate: nil, revision: "rev-1"
            )
        }
        let artworkItems = [
            syncItem("/Music", parent: "/", directory: true),
            syncItem("/Music/Ada", parent: "/Music", directory: true),
            syncItem("/Music/Ada/Skyline", parent: "/Music/Ada", directory: true),
            syncItem("/Music/Ada/Ada.jpg", parent: "/Music/Ada"),
            syncItem("/Music/Ada/Skyline/02.flac", parent: "/Music/Ada/Skyline", songIDs: ["a-2-renamed"]),
        ]
        let artworkCatalog = SourceArtistArtworkCatalog(
            sourceID: "source-a",
            index: Dictionary(uniqueKeysWithValues: artworkItems.map { ($0.stableKey, $0) })
        )
        await library.updateAutomaticArtistArtworkCatalogOffMain(artworkCatalog)
        XCTAssertNotNil(library.song(id: "a-2-renamed")?.artistArtworkFileName)

        // Family 8: removeSongsForSource
        final class RemovedSink: @unchecked Sendable {
            private let lock = NSLock()
            private var batches: [Set<String>] = []
            func record(_ ids: Set<String>) { lock.withLock { batches.append(ids) } }
            var last: Set<String>? { lock.withLock { batches.last } }
        }
        let removedSink = RemovedSink()
        let observer = NotificationCenter.default.addObserver(
            forName: .primuseSongsRemoved, object: library, queue: nil
        ) { note in
            if let ids = note.userInfo?["songIDs"] as? Set<String> {
                removedSink.record(ids)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        await library.removeSongsForSource("source-b")
        XCTAssertNil(library.song(id: "b-twin"))
        XCTAssertNil(library.song(id: "b-extra"))
        XCTAssertEqual(removedSink.last, ["b-twin", "b-extra"])

        // Family 9: updateArtistNameConfiguration & updateAlbumArtistFolders
        let duo = Self.makeSong(
            id: "a-duo", title: "Harmony", album: "Duet", artist: "Kai & Rin", albumArtist: nil,
            track: 1, path: "/Music/Duet/01.flac", source: "source-a"
        )
        library.addSongs([duo], affectedSourceIDs: ["source-a"], pruneMissingSongs: false)
        var splitConfig = ArtistNameConfiguration.defaultValue
        splitConfig.separators.append("&")
        library.updateArtistNameConfiguration(splitConfig)
        library.updateAlbumArtistFolders(.empty)
        await library.waitForCatalogMirror()
        XCTAssertNotNil(library.visibleArtist(named: "Kai"))
        XCTAssertNotNil(library.visibleArtist(named: "Rin"))

        // Assert zero retired files created on disk
        _ = await library.persistNowAndWait(materializePortableSnapshot: true)
        await library.waitForCatalogMirror()
        for retired in [
            "library-songs.sqlite",
            "library-startup-cache.plist",
            "library-derived-index.plist",
            "library-songs-fallback.json",
        ] {
            XCTAssertFalse(
                fm.fileExists(atPath: dir.appendingPathComponent(retired).path),
                "retired file \(retired) should never be created"
            )
        }
        await library.stopCatalogMirror()

        // Reopen and verify full durable persistence in library-catalog.sqlite
        let reopened = track(MusicLibrary(
            storageDirectory: dir,
            artistNameConfiguration: splitConfig
        ))
        XCTAssertTrue(reopened.isUsable)
        XCTAssertEqual(reopened.song(id: "a-2-renamed")?.lyricsText, "[00:01.00] First line")
        XCTAssertEqual(reopened.song(id: "a-2-renamed")?.coverArtFileName, "cover-v2.jpg")
        XCTAssertNotNil(reopened.song(id: "a-2-renamed")?.artistArtworkFileName)
        XCTAssertTrue(reopened.isLiked(songID: "a-2-renamed"))
        XCTAssertNil(reopened.song(id: "b-twin"))
        XCTAssertNotNil(reopened.visibleArtist(named: "Kai"))
        XCTAssertNotNil(reopened.visibleArtist(named: "Rin"))
    }

    // MARK: - 2. Resumable upgrade migration, revision preservation & next-launch cleanup

    func testResumableUpgradeMigrationPreservesContentRevisionSavedQueueAndCleansRetiredFilesOnNextLaunch() async throws {
        XCTAssertFalse(
            CatalogUpgradeMigrationState.migrating(imported: 500, total: 4_500, phase: .importingSongs).showsProgressUI
        )
        XCTAssertTrue(
            CatalogUpgradeMigrationState.migrating(imported: 500, total: 20_000, phase: .importingSongs).showsProgressUI
        )

        let legacyDir = try makeSubdirectory("legacy-upgrade")
        let fm = FileManager.default
        let storeURL = legacyDir.appendingPathComponent("library-songs.sqlite")

        let totalSongs = 4_500
        let songs: [Song] = (0..<totalSongs).map { index in
            Self.makeSong(
                id: String(format: "leg-%04d", index),
                title: "Track \(index)",
                album: "Album \(index / 15)",
                artist: "Artist \(index % 25)",
                albumArtist: "Artist \(index % 25)",
                track: (index % 15) + 1,
                path: "/Legacy/Album-\(index / 15)/\(index).flac",
                source: index.isMultiple(of: 5) ? "source-b" : "source-a"
            )
        }

        // Populate legacy IncrementalSongStore with 4,500 songs and advance songs-content-revision to 17.
        do {
            let store = try IncrementalSongStore(path: storeURL.path)
            _ = try store.replaceAll(with: songs, snapshotImportID: nil)
            for step in 1...16 {
                var edited = songs[0]
                edited.lyricsText = "legacy-rev-\(step)"
                _ = try store.apply(upserts: [edited])
            }
            try store.markMigrationCompleted(version: 10)
            let state = try store.startupState()
            XCTAssertEqual(state.contentRevision, 17)
        }

        // Write songless library-cache.json + retired files to verify next-launch cleanup.
        var snapshot = MusicLibrary.Snapshot(songs: [], playlists: [Playlist(id: "p-1", name: "Legacy List")])
        snapshot.separateSongStore = true
        snapshot.playlistSongIDs = ["p-1": [songs[0].id, songs[4_499].id]]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot).write(to: legacyDir.appendingPathComponent("library-cache.json"), options: .atomic)
        for retired in ["library-startup-cache.plist", "library-derived-index.plist", "library-songs-fallback.json"] {
            try Data("retired".utf8).write(to: legacyDir.appendingPathComponent(retired))
        }

        // Launch 1 (session 1): interrupt after first batch of 1,000 rows.
        CatalogUpgradeLaunchSession.overrideIDForTesting = "upgrade-session-1"
        LibraryCatalogHost.importBatchSizeForTesting = 1_000
        LibraryCatalogHost.importBatchHookForTesting = { progress in
            progress.imported < 1_000
        }

        let interrupted = track(MusicLibrary(storageDirectory: legacyDir, artistNameConfiguration: .defaultValue))
        XCTAssertTrue(interrupted.upgradeMigrationState.isMigrating)
        XCTAssertFalse(interrupted.isUsable)

        // Saved queue resolution works seamlessly from library-songs.sqlite while migrating!
        let savedQueue = await interrupted.prepareStartupSavedQueue(ids: [songs[0].id, songs[4_499].id])
        XCTAssertEqual(savedQueue?[songs[0].id]?.title, "Track 0")
        XCTAssertEqual(savedQueue?[songs[4_499].id]?.title, "Track 4499")

        await interrupted.catalogHost?.mirror.waitUntilIdle()
        await interrupted.stopCatalogMirror()
        XCTAssertNil(
            LibraryCatalog.authoritativeSongsContentRevision(
                atCatalogPath: legacyDir.appendingPathComponent("library-catalog.sqlite").path
            ),
            "interrupted migration must not mark catalog authoritative prematurely"
        )

        // Launch 2 (still session 1): resume from cursor (1,000) and finish without restarting from 0.
        LibraryCatalogHost.importBatchHookForTesting = nil
        let resumed = track(MusicLibrary(storageDirectory: legacyDir, artistNameConfiguration: .defaultValue))
        if case .migrating(let importedAtResume, let totalAtResume, _) = resumed.upgradeMigrationState {
            XCTAssertEqual(importedAtResume, 1_000)
            XCTAssertEqual(totalAtResume, totalSongs)
        }

        await resumed.whenUsable()
        await resumed.waitForCatalogMirror()
        XCTAssertEqual(resumed.upgradeMigrationState, .ready)
        XCTAssertTrue(resumed.isUsable)
        XCTAssertEqual(resumed.catalogHost?.mirror.statistics.lastImportStartedAt, 1_000)
        XCTAssertEqual(resumed.song(id: songs[4_499].id)?.title, "Track 4499")

        // Verify LibrarySnapshotSync revision continuity: 17 right after upgrade, 18 after 1 mutation.
        let sync = LibrarySnapshotSync(storageDirectoryURL: legacyDir)
        XCTAssertEqual(sync.currentSongStoreRevision(), 17)

        resumed.updateLyricsText([songs[0].id: "post-upgrade lyric"])
        await resumed.waitForCatalogMirror()
        XCTAssertEqual(sync.currentSongStoreRevision(), 18)

        // During the migrating session itself, library-songs.sqlite is still retained on disk.
        XCTAssertTrue(fm.fileExists(atPath: storeURL.path))
        await resumed.stopCatalogMirror()

        // Next launch (session 2): catalog opens authoritative immediately and, once the retention period is over
        // (shortened to nothing here; `CatalogUpgradeSafetyTests` covers the period itself), deletes all retired files.
        CatalogUpgradeLaunchSession.overrideIDForTesting = "upgrade-session-2"
        CatalogAuthoritativeBootstrapPlan.retiredLegacyFilesRetentionForTesting = 0
        let nextLaunch = track(MusicLibrary(
            storageDirectory: legacyDir,
            artistNameConfiguration: .defaultValue
        ))
        XCTAssertEqual(nextLaunch.upgradeMigrationState, .ready)
        await nextLaunch.waitForCatalogMirror()
        // The cleanup is queued on the mirror's work queue at launch; `waitForCatalogMirror` does not wait for it.
        nextLaunch.catalogHost?.mirror.workQueue.sync {}

        for retired in [
            "library-songs.sqlite",
            "library-songs.sqlite-wal",
            "library-songs.sqlite-shm",
            "library-startup-cache.plist",
            "library-derived-index.plist",
            "library-songs-fallback.json",
        ] {
            XCTAssertFalse(
                fm.fileExists(atPath: legacyDir.appendingPathComponent(retired).path),
                "retired file \(retired) must be deleted on a launch after the retention period"
            )
        }

        XCTAssertEqual(sync.currentSongStoreRevision(), 18)
        XCTAssertEqual(nextLaunch.song(id: songs[0].id)?.lyricsText, "post-upgrade lyric")
        XCTAssertEqual(nextLaunch.song(id: songs[4_499].id)?.title, "Track 4499")
        let countsModel = try XCTUnwrap(LibraryCountsModel.shared(for: nextLaunch))
        await countsModel.refreshNow()
        XCTAssertEqual(LibraryCountsModel.visibleSongCount(in: nextLaunch), totalSongs)
    }

    // MARK: - 3. Inline JSON upgrade + unified LibraryCountsModel across source toggles

    func testInlineSnapshotUpgradeAndLibraryCountsModelAccuracy() async throws {
        let dir = try makeSubdirectory("inline-and-counts")
        var mvSong = Self.makeSong(
            id: "inline-mv", title: "Visual Song", album: "Cinema", artist: "Director",
            albumArtist: "Director", track: 1, path: "/Media/Cinema/01.flac", source: "source-a"
        )
        mvSong.mvPath = "/Media/Cinema/01.mp4"

        let inlineSongs: [Song] = [
            Self.makeSong(id: "inline-m1", title: "Pop One", album: "Alpha", artist: "Alice", albumArtist: "Alice",
                          track: 1, path: "/Music/Alice/01.flac", source: "source-a", genre: "Pop"),
            Self.makeSong(id: "inline-m2", title: "Rock Two", album: "Beta", artist: "Bob", albumArtist: "Bob",
                          track: 1, path: "/Music/Bob/01.flac", source: "source-b", genre: "Rock"),
            mvSong,
            Self.makeSong(id: "inline-amb", title: "Ocean Rain", album: "Calm", artist: "Nature", albumArtist: "Nature",
                          track: 1, path: "/Ambient/rain.flac", source: "source-a", genre: "White Noise"),
            Self.makeSong(id: "inline-pod", title: "Daily Ep 1", album: "Daily Talk", artist: "Host", albumArtist: "Host",
                          track: 1, path: "/Podcasts/Daily/01.mp3", source: "source-b", genre: "Podcast", format: .mp3),
            Self.makeSong(id: "inline-book", title: "Chapter One", album: "SciFi Novel", artist: "Reader",
                          albumArtist: "Reader", track: 1, path: "/Books/SciFi/01.m4b", source: "source-a",
                          genre: "Audiobook", format: .m4a),
        ]

        let inlineSnapshot = MusicLibrary.Snapshot(
            songs: inlineSongs,
            playlists: [Playlist(id: "pl-inline", name: "Inline Playlist")]
        )
        let snapshotURL = dir.appendingPathComponent("library-cache.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(inlineSnapshot).write(to: snapshotURL, options: .atomic)
        XCTAssertFalse(MusicLibrary.snapshotKeepsSongsSeparately(try Data(contentsOf: snapshotURL)))

        CatalogUpgradeLaunchSession.overrideIDForTesting = "inline-session-1"
        let library = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue))
        await library.whenUsable()
        await library.waitForCatalogMirror()

        // Wait for the background songless rewrite of library-cache.json to finish.
        for _ in 0..<100 {
            if let data = try? Data(contentsOf: snapshotURL),
               MusicLibrary.snapshotKeepsSongsSeparately(data) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(MusicLibrary.snapshotKeepsSongsSeparately(try Data(contentsOf: snapshotURL)))
        XCTAssertEqual(library.upgradeMigrationState, .ready)

        let countsModel = try XCTUnwrap(LibraryCountsModel.shared(for: library))
        await countsModel.refreshNow()

        XCTAssertEqual(LibraryCountsModel.visibleSongCount(in: library), 6)
        XCTAssertEqual(LibraryCountsModel.musicSongCount(in: library), 3)
        XCTAssertEqual(LibraryCountsModel.ambientSongCount(in: library), 1)
        XCTAssertTrue(LibraryCountsModel.hasLocalPodcastEpisodes(in: library))
        XCTAssertEqual(LibraryCountsModel.spokenWordBookCount(in: library), 1)
        XCTAssertEqual(LibraryCountsModel.musicVideoSongCount(in: library), 1)
        XCTAssertEqual(LibraryCountsModel.hasPlayableVisibleSong(in: library), true)
        XCTAssertEqual(countsModel.readableCounts?.visibleCountBySource["source-a"], 4)
        XCTAssertEqual(countsModel.readableCounts?.visibleCountBySource["source-b"], 2)

        // Disable source-b -> podcast and Rock Two hide immediately in catalog counts.
        library.updateDisabledSourceIDs(["source-b"])
        await library.waitForCatalogMirror()
        await countsModel.refreshNow()

        XCTAssertEqual(LibraryCountsModel.visibleSongCount(in: library), 4)
        XCTAssertEqual(LibraryCountsModel.musicSongCount(in: library), 2)
        XCTAssertFalse(LibraryCountsModel.hasLocalPodcastEpisodes(in: library))
        XCTAssertNil(library.visibleSong(id: "inline-m2"))
        XCTAssertNotNil(library.song(id: "inline-m2"))

        // Re-enable source-b -> counts restore!
        library.updateDisabledSourceIDs([])
        await library.waitForCatalogMirror()
        await countsModel.refreshNow()
        XCTAssertEqual(LibraryCountsModel.visibleSongCount(in: library), 6)
        XCTAssertEqual(LibraryCountsModel.musicSongCount(in: library), 3)
        XCTAssertTrue(LibraryCountsModel.hasLocalPodcastEpisodes(in: library))
    }

    /// 改艺人名拆分规则不在主线程上把整座曲库改完:设置当场换上,行在后台一批一批改,连着改两次以最后一次为准。
    func testArtistNameRulesRewriteTheStoredRowsInBatches() async throws {
        let library = track(MusicLibrary(storageDirectory: try makeSubdirectory("artist-rules"), artistNameConfiguration: .defaultValue))
        let songs = (0..<1_200).map {
            Self.makeSong(id: "s\($0)", title: "T\($0)", artist: "Kai + Rin", albumArtist: nil,
                          path: "/Music/\($0).flac", source: $0.isMultiple(of: 2) ? "source-a" : "source-b")
        }
        library.addSongs(songs, affectedSourceIDs: ["source-a", "source-b"])
        await library.waitForCatalogMirror()
        let before = try XCTUnwrap(library.song(id: "s0")?.artistID)

        var split = ArtistNameConfiguration.defaultValue
        split.separators.append("+")
        library.updateArtistNameConfiguration(split)
        XCTAssertEqual(library.artistNameConfiguration, split.normalized())
        XCTAssertEqual(library.song(id: "s0")?.artistID, before, "the rows are rewritten later, not on this call")
        library.updateArtistNameConfiguration(.defaultValue)
        library.updateArtistNameConfiguration(split)
        await library.waitForCatalogMirror()

        var expected = songs[0]
        MusicLibrary.fillDerivedIDs(&expected, configuration: split)
        XCTAssertNotEqual(expected.artistID, before)
        let stored = songs.map { library.song(id: $0.id)?.artistID }
        XCTAssertEqual(Set(stored), [expected.artistID])
        XCTAssertNotNil(library.visibleArtist(named: "Rin"))
        XCTAssertTrue(library.pendingDerivedRowRefresh.isEmpty)
    }

    /// 改到一半 App 被结束:下次启动接着改完,不留一半按旧规则算的行。
    func testAnInterruptedRowRewriteContinuesAtTheNextLaunch() async throws {
        let dir = try makeSubdirectory("artist-rules-interrupted")
        let song = Self.makeSong(id: "duo", title: "Harmony", artist: "Kai + Rin", albumArtist: nil, path: "/Music/duo.flac")
        do {
            let library = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue))
            library.addSongs([song], affectedSourceIDs: ["source-a"])
            _ = await library.persistNowAndWait()
            await library.stopCatalogMirror()
        }
        var interrupted = DerivedRowRefresh(regroups: true)
        interrupted.mark("source-a", recomputesIDs: true)
        let marker = dir.appendingPathComponent("library-derived-rows-pending.json")
        try JSONEncoder().encode(interrupted).write(to: marker)

        var split = ArtistNameConfiguration.defaultValue
        split.separators.append("+")
        let reopened = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: split))
        await reopened.whenUsable()
        await reopened.waitForCatalogMirror()
        var expected = song
        MusicLibrary.fillDerivedIDs(&expected, configuration: split)
        XCTAssertEqual(reopened.song(id: "duo")?.artistID, expected.artistID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    /// 歌词全文补索引每次退到后台起一趟、回来就停:下一趟从上次那一行接着走,不从第一首重来;那一行换了歌才从头。
    func testLyricsTextBackfillContinuesFromTheRowItReached() async throws {
        let suite = "primuse.lyricsTextBackfill.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = track(MusicLibrary(storageDirectory: try makeSubdirectory("lyrics-text"), artistNameConfiguration: .defaultValue))
        library.addSongs((0..<25).map { index in
            var song = Self.makeSong(id: "\(suite)-\(index)", title: "T\(index)", path: "/Music/\(index).flac")
            song.lyricsFileName = "\(suite)-\(index).json"
            return song
        }, affectedSourceIDs: ["source-a"])
        await library.waitForCatalogMirror()
        let reached = try XCTUnwrap(try library.catalogHost?.mirror.readableCatalog?.songPage(.everything, limit: 10).last)

        func processed(from cursor: String?) async throws -> Int {
            defaults.removeObject(forKey: "primuse.lyricsTextBackfill.v1_initial")
            defaults.set(cursor, forKey: "primuse.lyricsTextBackfill.v1_cursor")
            let service = LyricsTextBackfillService(library: library, defaults: defaults, ledger: defaults, pageRows: 5)
            service.startIfNeeded()
            for _ in 0..<1_000 where service.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(defaults.bool(forKey: "primuse.lyricsTextBackfill.v1_initial"), "walked to the end")
            XCTAssertNil(defaults.string(forKey: "primuse.lyricsTextBackfill.v1_cursor"))
            return service.processedCount
        }
        let whole = try await processed(from: nil)
        XCTAssertEqual(whole, 25)
        let rest = try await processed(from: "\(reached.rowid):\(reached.song.id)")
        XCTAssertEqual(rest, 15)
        let again = try await processed(from: "\(reached.rowid):another-song")
        XCTAssertEqual(again, 25)
    }

    /// 走到哪一行不记在 standard 里,也不是每页都写:standard 每写一次,界面上读设置的都要重算一遍,在后台时没有按帧合并。
    func testLyricsTextBackfillRarelyWritesSettings() async throws {
        let suite = "primuse.lyricsTextBackfill.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = track(MusicLibrary(storageDirectory: try makeSubdirectory("lyrics-settings"), artistNameConfiguration: .defaultValue))
        library.addSongs((0..<200).map { Self.makeSong(id: "\(suite)-\($0)", title: "T\($0)", path: "/Music/\($0).flac") },
                         affectedSourceIDs: ["source-a"])
        await library.waitForCatalogMirror()
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { _ in writes.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        // 一百页走完:只有走完那一次写。
        let whole = LyricsTextBackfillService(library: library, defaults: defaults, ledger: defaults, pageRows: 2)
        whole.startIfNeeded()
        for _ in 0..<1_000 where whole.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(defaults.bool(forKey: "primuse.lyricsTextBackfill.v1_initial"))
        XCTAssertLessThanOrEqual(writes.withLock { $0 }, 2)

        // 每页都到了该记的时候:照样能一页一页往后记,停下以后留着位置。
        defaults.removeObject(forKey: "primuse.lyricsTextBackfill.v1_initial")
        let stopped = LyricsTextBackfillService(library: library, defaults: defaults, ledger: defaults, pageRows: 1, cursorInterval: .zero)
        stopped.startIfNeeded()
        for _ in 0..<1_000 where defaults.string(forKey: "primuse.lyricsTextBackfill.v1_cursor") == nil {
            try await Task.sleep(for: .milliseconds(1))
        }
        stopped.stop()
        XCTAssertNotNil(defaults.string(forKey: "primuse.lyricsTextBackfill.v1_cursor"))
        XCTAssertFalse(defaults.bool(forKey: "primuse.lyricsTextBackfill.v1_initial"))
    }

    /// 隔一会儿才记,还没到时候就停下(回到前台)时也要记住走到了哪,不然大曲库每次都从同一处重来。
    func testLyricsTextBackfillRecordsWhereItStopped() async throws {
        let suite = "primuse.lyricsTextBackfill.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = track(MusicLibrary(storageDirectory: try makeSubdirectory("lyrics-stopped"), artistNameConfiguration: .defaultValue))
        library.addSongs((0..<400).map { index in
            var song = Self.makeSong(id: "\(suite)-\(index)", title: "T\(index)", path: "/Music/\(index).flac")
            song.lyricsFileName = "\(suite)-\(index).json"
            return song
        }, affectedSourceIDs: ["source-a"])
        await library.waitForCatalogMirror()

        let service = LyricsTextBackfillService(library: library, defaults: defaults, ledger: defaults, pageRows: 1)
        service.startIfNeeded()
        for _ in 0..<2_000 where service.processedCount < 5 { try await Task.sleep(for: .milliseconds(1)) }
        service.stop()
        for _ in 0..<500 where defaults.string(forKey: "primuse.lyricsTextBackfill.v1_cursor") == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(defaults.bool(forKey: "primuse.lyricsTextBackfill.v1_initial"))
        let cursor = try XCTUnwrap(defaults.string(forKey: "primuse.lyricsTextBackfill.v1_cursor"))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(Int(cursor.prefix { $0 != ":" })), 4)
    }

    /// 旧版本给有歌手图候选的源存下每首歌的目录表: 装载时瘦身, 下一次保存把文件整份写小, 歌手图照旧。
    func testSavedArtistArtworkTableShrinksOnLoadAndInTheNextSnapshot() async throws {
        let dir = try makeSubdirectory("artist-artwork-table")
        let whole = try await saveWholeArtistArtworkTable(in: dir)
        XCTAssertEqual(try savedArtworkRows(in: dir), whole.residentRowCount)
        let sizeBefore = try savedSnapshot(in: dir).count

        let restored = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue))
        await restored.whenUsable()
        XCTAssertEqual(restored.song(id: "near")?.artistArtworkFileName,
                       whole.automaticReference(forSongID: "near", artistNames: ["Ada"]))
        _ = restored.createPlaylist(name: "Sample")
        try await restored.persistNowAndWait(materializePortableSnapshot: false).get()
        XCTAssertEqual(try savedArtworkRows(in: dir), 1)
        // 整份重写过(去掉的 403 行每行二十多字节),不是在旧的大文件旁边添一份增量。
        XCTAssertLessThan(try savedSnapshot(in: dir).count, sizeBefore - 8_000)
    }

    /// 瘦过身的表自己存回去,不等用户改点什么:以前每次打开都把同一张大表读一遍、瘦一遍。存过之后再打开不写。
    func testATrimmedArtistArtworkTableIsSavedOnceOnItsOwn() async throws {
        let dir = try makeSubdirectory("artist-artwork-table-once")
        let whole = try await saveWholeArtistArtworkTable(in: dir)

        func openAndLeave() async throws -> (reference: String?, pendingAtOpen: Bool) {
            let library = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue))
            await library.whenUsable()
            let opened = (library.song(id: "near")?.artistArtworkFileName, library.hasPendingPortableSnapshotChanges)
            // 退到后台:排着的那一次写提前做,没排着的不写。
            library.beginSceneTransitionQuiescence()
            for _ in 0..<500 where library.hasPendingPortableSnapshotChanges { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(library.hasPendingPortableSnapshotChanges)
            await library.stopCatalogMirror()
            return opened
        }
        let reference = whole.automaticReference(forSongID: "near", artistNames: ["Ada"])
        XCTAssertNotNil(reference)
        let first = try await openAndLeave()
        XCTAssertEqual(first.reference, reference)
        XCTAssertTrue(first.pendingAtOpen)
        XCTAssertEqual(try savedArtworkRows(in: dir), 1)

        let saved = try savedSnapshot(in: dir)
        for _ in 0..<2 {
            let later = try await openAndLeave()
            XCTAssertEqual(later.reference, reference, "the artist keeps the picture")
            XCTAssertFalse(later.pendingAtOpen)
            XCTAssertEqual(try savedSnapshot(in: dir), saved, "nothing left to save")
        }
    }

    /// 存下一份没瘦过身的目录表:「Ada」文件夹里有一张歌手图和一首歌,另一个文件夹里四百首都用不上。
    private func saveWholeArtistArtworkTable(in dir: URL) async throws -> SourceArtistArtworkCatalog {
        func syncItem(_ path: String, parent: String, directory: Bool = false, songIDs: [String] = []) -> SourceSyncIndexedItem {
            SourceSyncIndexedItem(
                stableKey: path, path: path, displayName: (path as NSString).lastPathComponent,
                parentPath: parent, isDirectory: directory, songIDs: songIDs,
                size: 128, modifiedDate: nil, revision: "rev-1"
            )
        }
        var items = [
            syncItem("/Music", parent: "/", directory: true),
            syncItem("/Music/Ada", parent: "/Music", directory: true),
            syncItem("/Music/Ada/Ada.jpg", parent: "/Music/Ada"),
            syncItem("/Music/Ada/01.flac", parent: "/Music/Ada", songIDs: ["near"]),
            syncItem("/Music/Other", parent: "/Music", directory: true),
        ]
        items += (0..<400).map { syncItem("/Music/Other/\($0).flac", parent: "/Music/Other", songIDs: ["far-\($0)"]) }
        let whole = SourceArtistArtworkCatalog(
            sourceID: "source-a", index: Dictionary(uniqueKeysWithValues: items.map { ($0.stableKey, $0) })
        )
        let library = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue))
        library.addSongs([Self.makeSong(id: "near", title: "Near", path: "/Music/Ada/01.flac")],
                         affectedSourceIDs: ["source-a"])
        await library.updateAutomaticArtistArtworkCatalogOffMain(whole)
        try await library.persistNowAndWait().get()
        await library.stopCatalogMirror()
        return whole
    }

    private func savedSnapshot(in dir: URL) throws -> Data {
        try Data(contentsOf: dir.appendingPathComponent("library-cache.json"))
    }

    private func savedArtworkRows(in dir: URL) throws -> Int {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try MusicLibrary.persistedSnapshotData(at: dir.appendingPathComponent("library-cache.json"))
        let snapshot = try decoder.decode(MusicLibrary.Snapshot.self, from: data)
        return (snapshot.automaticArtistArtworkCatalogs ?? []).reduce(0) { $0 + $1.residentRowCount }
    }

    func testDeferredAlbumMergeMenuSettingsWaitForDismissalAndCoalesceCatalogUpdate() async throws {
        let suiteName = "primuse.albumMergeMenu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ArtistNameSettingsStore(defaults: defaults, syncsThroughICloud: false)
        var notifications: [ArtistNameConfiguration] = []
        let token = NotificationCenter.default.addObserver(
            forName: .primuseArtistNameConfigurationDidChange,
            object: nil,
            queue: .main
        ) { note in
            if let value = note.object as? ArtistNameConfiguration {
                MainActor.assumeIsolated { notifications.append(value) }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        store.setMergesCollaborativeAlbumsAfterMenuDismissal(false, delay: .milliseconds(70))
        store.setMergesSameNamedAlbumsAfterMenuDismissal(true, delay: .milliseconds(70))

        XCTAssertTrue(store.configuration.mergesCollaborativeAlbums)
        XCTAssertFalse(store.configuration.mergesSameNamedAlbums)
        XCTAssertTrue(notifications.isEmpty)

        try await Task.sleep(for: .milliseconds(130))

        XCTAssertFalse(store.configuration.mergesCollaborativeAlbums)
        XCTAssertTrue(store.configuration.mergesSameNamedAlbums)
        XCTAssertEqual(notifications.count, 1)

        // Direct changes (e.g. from Settings) cancel any pending deferred menu mutation.
        store.setMergesSameNamedAlbumsAfterMenuDismissal(false, delay: .milliseconds(80))
        store.setMergesCollaborativeAlbums(true)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(store.configuration.mergesCollaborativeAlbums)
        XCTAssertTrue(store.configuration.mergesSameNamedAlbums)

        let dir = try makeSubdirectory("deferred-merge")
        var initialConfig = ArtistNameConfiguration.defaultValue
        initialConfig.separators = ["&"]
        let library = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: initialConfig))
        await library.whenUsable()
        library.addSongs(
            [
                Self.makeSong(
                    id: "collab-1", title: "Duet A", album: "Shared",
                    artist: "Alice & Bob", albumArtist: nil, track: 1,
                    path: "/folder/0/01.flac", source: "source-a"
                ),
                Self.makeSong(
                    id: "collab-2", title: "Duet B", album: "Shared",
                    artist: "Alice & Carol", albumArtist: nil, track: 2,
                    path: "/folder/1/02.flac", source: "source-b"
                ),
                Self.makeSong(
                    id: "same-1", title: "Solo A", album: "Greatest Hits",
                    artist: "Delta", albumArtist: "Delta", track: 1,
                    path: "/folder/2/01.flac", source: "source-a"
                ),
                Self.makeSong(
                    id: "same-2", title: "Solo B", album: "Greatest Hits",
                    artist: "Echo", albumArtist: "Echo", track: 1,
                    path: "/folder/3/01.flac", source: "source-b"
                ),
            ],
            affectedSourceIDs: ["source-a", "source-b"],
            pruneMissingSongs: false
        )
        await library.waitForCatalogMirror()
        let countsModel = try XCTUnwrap(LibraryCountsModel.shared(for: library))
        await countsModel.refreshNow()
        XCTAssertEqual(library.albums.count, 3)
        XCTAssertEqual(LibraryCountsModel.visibleAlbumCount(in: library), 3)

        var unmergedCollabMergedSame = initialConfig
        unmergedCollabMergedSame.mergesCollaborativeAlbums = false
        unmergedCollabMergedSame.mergesSameNamedAlbums = true
        library.updateArtistNameConfiguration(unmergedCollabMergedSame)
        await library.waitForCatalogMirror()
        await countsModel.refreshNow()
        // Same-named merges both "Shared" and "Greatest Hits" into 1 album each -> 2 total.
        XCTAssertEqual(library.albums.count, 2)
        XCTAssertEqual(LibraryCountsModel.visibleAlbumCount(in: library), 2)

        var unmergedBoth = initialConfig
        unmergedBoth.mergesCollaborativeAlbums = false
        unmergedBoth.mergesSameNamedAlbums = false
        library.updateArtistNameConfiguration(unmergedBoth)
        await library.waitForCatalogMirror()
        await countsModel.refreshNow()
        XCTAssertEqual(library.albums.count, 4)
        XCTAssertEqual(LibraryCountsModel.visibleAlbumCount(in: library), 4)
        await library.stopCatalogMirror()
    }
}
