import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class CatalogServicesCleanupTests: XCTestCase {
    private var rootDirectory: URL!
    private var libraries: [MusicLibrary] = []

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogServicesCleanupTests-\(UUID().uuidString)", isDirectory: true)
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

    private func makeSubdirectory(_ name: String) throws -> URL {
        let dir = rootDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeUnloadedLibrary(in dir: URL) -> MusicLibrary {
        let library = MusicLibrary(
            storageDirectory: dir,
            artistNameConfiguration: .defaultValue
        )
        libraries.append(library)
        XCTAssertTrue(library.isUsable)
        return library
    }

    private func assertNeverLoadedModel(
        _ library: MusicLibrary,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(library.isUsable, file: file, line: line)
    }

    private static func makeSong(
        id: String,
        title: String,
        album: String? = "Skyline",
        artist: String? = "Ada",
        albumArtist: String? = "Ada",
        track: Int? = 1,
        duration: TimeInterval = 210,
        path: String,
        source: String = "source-a",
        genre: String? = "Pop",
        format: AudioFormat = .flac
    ) -> Song {
        var song = Song(
            id: id,
            title: title,
            albumTitle: album,
            artistName: artist,
            albumArtistName: albumArtist,
            trackNumber: track,
            discNumber: 1,
            duration: duration,
            fileFormat: format,
            filePath: path,
            sourceID: source,
            genre: genre,
            year: 2024
        )
        song.dateAdded = Date(timeIntervalSince1970: 1_710_000_000)
        return song
    }

    // MARK: - 1. Unbounded scan prune anti-join (> 5,000 missing rows)

    func testUnboundedCatalogSongIDsAntiJoinExceedsFiveThousandWithoutTruncation() async throws {
        let dir = try makeSubdirectory("unbounded-prune")
        let library = makeUnloadedLibrary(in: dir)

        let totalCount = 5_200
        let incoming = (0..<totalCount).map { index in
            Self.makeSong(
                id: "prune-\(index)",
                title: "Track \(index)",
                track: (index % 20) + 1,
                path: "/Music/Folder\(index / 100)/\(index).flac",
                source: "source-prune"
            )
        }
        library.addSongs(incoming, affectedSourceIDs: ["source-prune"], pruneMissingSongs: false)
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        let kept = Set((0..<50).map { "prune-\($0)" })
        let missing = try XCTUnwrap(catalog.songIDs(.source("source-prune"), notIn: kept))

        XCTAssertEqual(missing.count, totalCount - kept.count)
        XCTAssertTrue(Set(missing).isDisjoint(with: kept))
        assertNeverLoadedModel(library)
    }

    // MARK: - 2. ScanService.readScanStart overlay & rename reconciliation

    func testReadScanStartOverlaysPendingWritesAndRenamesOnCatalog() async throws {
        let dir = try makeSubdirectory("scan-start")
        let library = makeUnloadedLibrary(in: dir)

        let s1 = Self.makeSong(id: "s-1", title: "Keep", path: "/Music/01.flac", source: "src-1")
        let s2 = Self.makeSong(id: "s-2", title: "UpdatePath", path: "/Music/02-old.flac", source: "src-1")
        let s3 = Self.makeSong(id: "s-3", title: "Deleted", path: "/Music/03.flac", source: "src-1")
        let s4 = Self.makeSong(id: "s-4-old", title: "Renamed", path: "/Music/04.flac", source: "src-1")
        let sExcluded = Self.makeSong(id: "s-playlist-only", title: "PlaylistOnly", path: "/Music/05.flac", source: "src-1")
        library.addSongs([s1, s2, s3, s4, sExcluded], affectedSourceIDs: ["src-1"], pruneMissingSongs: false)
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        var s2Updated = s2
        s2Updated.filePath = "/Music/02-new.flac"
        let sAdded = Self.makeSong(id: "s-new", title: "AddedInFlight", path: "/Music/06.flac", source: "src-1")

        let pending: [String: LibrarySongOverlay.Lookup] = [
            "s-2": .present(s2Updated),
            "s-3": .deleted,
            "s-4-old": .deleted,
            "s-4-new": .renamed(from: "s-4-old"),
            "s-new": .present(sAdded),
        ]
        let start = try ScanService.readScanStart(
            catalog: catalog,
            sourceID: "src-1",
            matchesOriginalPaths: true,
            pending: pending,
            resumeSongs: [],
            hiddenTracks: [],
            excluded: ["s-playlist-only"]
        )

        var startIDs = Set<String>()
        start.forEachLibraryID { startIDs.insert($0) }
        XCTAssertEqual(startIDs, ["s-1", "s-2", "s-4-new", "s-new"])
        if let s2Index = start.ids.firstIndex(of: "s-2") {
            XCTAssertEqual(start.paths[s2Index], "/Music/02-new.flac")
        } else {
            XCTFail("Expected s-2 in scan start")
        }
        assertNeverLoadedModel(library)
    }

    // MARK: - 3. CloudAccountMigrationService.repointSongs via LibraryCatalog

    func testCloudAccountMigrationRepointsSongsAcrossSourcesWithoutLoadingModel() async throws {
        let dir = try makeSubdirectory("cloud-migration")
        let library = makeUnloadedLibrary(in: dir)

        let r1 = Self.makeSong(id: "m-1", title: "One", path: "/Drive/01.flac", source: "mount-dup-1")
        let r2 = Self.makeSong(id: "m-2", title: "Two", path: "/Drive/02.flac", source: "mount-dup-2")
        let keep = Self.makeSong(id: "m-keep", title: "Three", path: "/Drive/03.flac", source: "mount-keeper")
        library.addSongs([r1, r2, keep], affectedSourceIDs: ["mount-dup-1", "mount-dup-2", "mount-keeper"], pruneMissingSongs: false)
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let repointed = await CloudAccountMigrationService.repointSongs(
            from: ["mount-dup-1", "mount-dup-2"],
            to: "mount-keeper",
            library: library
        )
        XCTAssertEqual(repointed, 2)
        XCTAssertEqual(library.song(id: "m-1")?.sourceID, "mount-keeper")
        XCTAssertEqual(library.song(id: "m-2")?.sourceID, "mount-keeper")
        XCTAssertEqual(library.songCountsBySourceID()["mount-keeper"], 3)
        XCTAssertEqual(library.songCountsBySourceID()["mount-dup-1"] ?? 0, 0)
        XCTAssertEqual(library.songCountsBySourceID()["mount-dup-2"] ?? 0, 0)
        assertNeverLoadedModel(library)
    }

    // MARK: - 4. SongTagEditStore remote reconciliation via LibraryCatalog

    func testSongTagEditStoreAppliesRemoteEditsDirectlyThroughCatalog() async throws {
        let dir = try makeSubdirectory("tag-edits")
        let library = makeUnloadedLibrary(in: dir)

        let song = Self.makeSong(id: "edit-1", title: "Original Title", album: "Old Album", path: "/Music/edit.flac")
        library.addSongs([song], affectedSourceIDs: ["source-a"], pruneMissingSongs: false)
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let store = SongTagEditStore(fileURL: dir.appendingPathComponent("song-tag-edits.json"))
        store.attach(library: library)
        _ = await store.launchPass?.value

        let remote = SongTagEdit(
            songID: "edit-1",
            fields: [
                SongTagEditField.title.rawValue: SongTagEditValue(text: "Edited Title", modifiedAt: 1_720_000_000),
                SongTagEditField.album.rawValue: SongTagEditValue(text: "New Album", modifiedAt: 1_720_000_000),
            ]
        )
        XCTAssertFalse(store.applyRemote(remote))
        await store.reconcileHoldingTheModelIfNeeded(["edit-1"])
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        XCTAssertEqual(library.song(id: "edit-1")?.title, "Edited Title")
        XCTAssertEqual(library.song(id: "edit-1")?.albumTitle, "New Album")
        assertNeverLoadedModel(library)
    }

    /// PM-NTWKF2:曲库可用、目录答不了时,启动检查隔一段再来,不当场一遍遍重问(以前主线程空转到迁移做完)。
    func testSongTagEditLaunchPassWaitsWhileTheCatalogCannotAnswer() async throws {
        let dir = try makeSubdirectory("tag-edits-unavailable")
        let library = makeUnloadedLibrary(in: dir)
        SongTagEditStore.launchChecksForTesting = 0
        SongTagEditStore.launchCheckCatalogUnavailableForTesting = true
        MusicLibrary.catalogRetryDelayForTesting = .milliseconds(400)
        defer {
            SongTagEditStore.launchCheckCatalogUnavailableForTesting = false
            MusicLibrary.catalogRetryDelayForTesting = nil
        }

        let store = SongTagEditStore(fileURL: dir.appendingPathComponent("song-tag-edits.json"))
        store.attach(library: library)
        let first = await store.launchPass?.value
        XCTAssertEqual(first, .deferred)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(SongTagEditStore.launchChecksForTesting, 1)

        SongTagEditStore.launchCheckCatalogUnavailableForTesting = false
        let deadline = ContinuousClock.now + .seconds(10)
        while SongTagEditStore.launchChecksForTesting < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let second = await store.launchPass?.value
        XCTAssertEqual(second, .nothingToDo)
        XCTAssertEqual(SongTagEditStore.launchChecksForTesting, 2)
        assertNeverLoadedModel(library)
    }

    // MARK: - 5. SmartPlaylistEngine rule match, preview, and AI identity resolution

    func testSmartPlaylistEngineMatchesAndPreviewsOnUnloadedCatalog() async throws {
        let dir = try makeSubdirectory("smart-playlist")
        let library = makeUnloadedLibrary(in: dir)
        library.sourceIdentityResolver = { sourceID in
            sourceID == "source-cloud" ? "acct-cloud-1" : nil
        }

        let popSong = Self.makeSong(id: "sp-1", title: "Solar Wind", artist: "Ada", duration: 195, path: "/Cloud/solar.flac", source: "source-cloud", genre: "Pop")
        let jazzSong = Self.makeSong(id: "sp-2", title: "Midnight Sax", artist: "Miles", duration: 310, path: "/Music/sax.flac", source: "source-a", genre: "Jazz")
        library.addSongs([popSong, jazzSong], affectedSourceIDs: ["source-cloud", "source-a"], pruneMissingSongs: false)
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let history = PlayHistoryStore(storeURL: dir.appendingPathComponent("play-history.json"))
        let jazzRule = SmartPlaylist(
            id: "smart-jazz",
            name: "Jazz Picks",
            rules: [SmartPlaylistRule(field: .genre, op: .equals, value: "Jazz")],
            sortField: .title,
            sortDirection: .ascending
        )

        let matched = await SmartPlaylistEngine.matchedSongs(jazzRule, in: library, history: history)
        XCTAssertEqual(matched.map(\.id), ["sp-2"])

        let preview = await SmartPlaylistEngine.preview(for: jazzRule, in: library, history: history)
        XCTAssertEqual(preview.count, 1)
        XCTAssertEqual(preview.previewCovers.map(\.id), ["sp-2"])

        let resolvedAI = SmartPlaylistEngine.resolveAIIdentities(
            [
                SongIdentity(songID: "missing-id-1", title: "Ignored", artistName: nil, duration: 0, cloudAccountID: "acct-cloud-1", filePath: "/Cloud/solar.flac"),
                SongIdentity(songID: "missing-id-2", title: "Midnight Sax", artistName: "Miles", duration: 310.2, cloudAccountID: nil, filePath: ""),
            ],
            in: library
        )
        XCTAssertEqual(resolvedAI.map(\.id), ["sp-1", "sp-2"])
        assertNeverLoadedModel(library)
    }

    // MARK: - 6. DuplicateCleanupService & MetadataBackfillService catalog helpers

    func testDuplicateCleanupAndBackfillCatalogStreamOperateWithoutLoadingModel() async throws {
        let dir = try makeSubdirectory("dup-and-backfill")
        let library = makeUnloadedLibrary(in: dir)

        let copyA = Self.makeSong(id: "dup-a", title: "Echoes", duration: 240, path: "/A/echoes.flac", source: "source-a")
        let copyB = Self.makeSong(id: "dup-b", title: "Echoes", duration: 240, path: "/B/echoes.mp3", source: "source-b", format: .mp3)
        library.addSongs([copyA, copyB], affectedSourceIDs: ["source-a", "source-b"], pruneMissingSongs: false)
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let sourcesStore = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("sources"))
        sourcesStore.add(MusicSource(id: "source-a", name: "Source A", type: .webdav))
        sourcesStore.add(MusicSource(id: "source-b", name: "Source B", type: .subsonic))
        let snapshotSources = sourcesStore.sources
        let cleanupService = DuplicateCleanupService(
            library: library,
            sourceManager: SourceManager(sourcesProvider: { snapshotSources }),
            sourcesStore: sourcesStore
        )

        let removedFromDevice = try await cleanupService.removeCopyFromThisDevice(copyB)
        XCTAssertEqual(removedFromDevice, 1)
        XCTAssertNil(library.visibleSong(id: "dup-b"))

        let backfillDir = try makeSubdirectory("backfill-state")
        let backfill = MetadataBackfillService(
            library: library,
            sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["source-a"] },
            storageDirectory: backfillDir
        )
        defer { backfill.stop() }

        let stream = try XCTUnwrap(backfill.makeCatalogSongStream())
        var streamedIDs: [String] = []
        try stream.forEachSong { song in
            streamedIDs.append(song.id)
            return true
        }
        XCTAssertEqual(streamedIDs, ["dup-a"])

        let updatedIDs = backfill.replaceMatchingSongsInCatalog(using: stream) { song in
            guard song.id == "dup-a" else { return nil }
            var copy = song
            copy.duration = 240
            copy.albumArtistName = "Ada"
            return copy
        }
        XCTAssertEqual(updatedIDs, ["dup-a"])
        XCTAssertEqual(library.song(id: "dup-a")?.duration, 240)

        // 遍历拿到的是早先的行(冻结快照或早几批),这首随后在别处改过:整行写回按 id 重读此刻的那一首再改,不把新改动盖掉。
        let staleStream = try XCTUnwrap(backfill.makeCatalogSongStream())
        var renamed = try XCTUnwrap(library.song(id: "dup-a"))
        renamed.title = "Fresh title"
        library.replaceSongs([renamed])
        let rewritten = backfill.replaceMatchingSongsInCatalog(using: staleStream) { song in
            guard song.id == "dup-a" else { return nil }
            var copy = song
            copy.duration = 300
            return copy
        }
        XCTAssertEqual(rewritten, ["dup-a"])
        XCTAssertEqual(library.song(id: "dup-a")?.title, "Fresh title", "a stale row overwrote a newer change")
        XCTAssertEqual(library.song(id: "dup-a")?.duration, 300)
        assertNeverLoadedModel(library)
    }
}
