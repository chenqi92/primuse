import CloudKit
import CryptoKit
import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// Wave B3: verifies page-by-page streaming snapshot validation, multi-device snapshot reconciliation,
/// TV payload preparation (including catalog-backed locally scanned song retention), and streaming
/// `LibraryCatalog` import + portable artwork restoration without whole-library `[Song]` materialization.
@MainActor
final class StreamingSnapshotReceiveTests: XCTestCase {
    private var rootDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamingSnapshotReceiveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        try await super.tearDown()
    }

    private static func makeSong(
        index: Int,
        sourceID: String,
        albumTitle: String? = nil,
        artistName: String = "陈试声"
    ) -> Song {
        let album = albumTitle ?? "专辑 \(index / 4)"
        return Song(
            id: "\(sourceID)-song-\(index)",
            title: "曲目 \(index)",
            albumTitle: album,
            artistName: artistName,
            albumArtistName: artistName,
            trackNumber: (index % 4) + 1,
            duration: Double(150 + index),
            fileFormat: .flac,
            filePath: "/Music/\(artistName)/\(album)/\(index).flac",
            sourceID: sourceID,
            year: 2020 + (index % 5)
        )
    }

    private static func makeValidJPEGBytes() throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
    }

    private static func encodeSnapshot(_ snapshot: MusicLibrary.Snapshot) throws -> Data {
        try LibrarySnapshotSync.makeSnapshotEncoder().encode(snapshot)
    }

    private static func decodeSnapshot(_ data: Data) throws -> MusicLibrary.Snapshot {
        try LibrarySnapshotSync.makeSnapshotDecoder().decode(MusicLibrary.Snapshot.self, from: data)
    }

    // MARK: - 1. Multi-page multi-device snapshot reconciliation

    func testStreamingMultiDeviceMergeMatchesReferenceAcrossSmallPages() throws {
        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let jpegA = try Self.makeValidJPEGBytes()
        let jpegB = try Self.makeValidJPEGBytes()

        let newestSongs = (0..<15).map { Self.makeSong(index: $0, sourceID: "nas-a") }
            + (0..<3).map { Self.makeSong(index: $0, sourceID: "server-whole") }
        let middleSongs = (10..<24).map { Self.makeSong(index: $0, sourceID: "nas-a") }
            + (0..<8).map { Self.makeSong(index: $0, sourceID: "nas-b") }
            + (0..<12).map { Self.makeSong(index: $0, sourceID: "server-whole") }
        let oldestSongs = (20..<30).map { Self.makeSong(index: $0, sourceID: "nas-b") }

        let plSharedNewer = Playlist(
            id: "pl-shared", name: "Shared Newer",
            createdAt: now, updatedAt: now.addingTimeInterval(60), syncRevision: 3
        )
        let plSharedOlder = Playlist(
            id: "pl-shared", name: "Shared Older",
            createdAt: now, updatedAt: now, syncRevision: 1
        )
        let plMiddleOnly = Playlist(
            id: "pl-middle", name: "Middle Only",
            createdAt: now, updatedAt: now.addingTimeInterval(10), syncRevision: 1
        )

        let newest = MusicLibrary.Snapshot(
            songs: newestSongs,
            playlists: [plSharedNewer],
            artworkAssets: ["song_cover_new.jpg": jpegA],
            cachedArtworkAssets: ["cached_new.jpg": jpegA],
            artworkCacheReferences: ["cached_new.jpg": "ref-new"],
            coverContentSongIDs: ["hash-1": ["nas-a-song-0"]],
            playlistSongIDs: ["pl-shared": ["nas-a-song-0", "nas-a-song-1"]],
            recentPlaybackSongIDs: ["nas-a-song-2", "nas-a-song-1"],
            deletedSongIdentities: ["nas-a:/deleted-1.flac"]
        )
        let middle = MusicLibrary.Snapshot(
            songs: middleSongs,
            playlists: [plSharedOlder, plMiddleOnly],
            artworkAssets: ["song_cover_mid.jpg": jpegB],
            cachedArtworkAssets: ["cached_mid.jpg": jpegB],
            artworkCacheReferences: ["cached_mid.jpg": "ref-mid"],
            coverContentSongIDs: ["hash-1": ["nas-a-song-12"], "hash-2": ["nas-b-song-3"]],
            playlistSongIDs: [
                "pl-shared": ["nas-a-song-0", "nas-b-song-2"],
                "pl-middle": ["nas-b-song-0", "nas-b-song-1"],
            ],
            recentPlaybackSongIDs: ["nas-b-song-0", "nas-a-song-2"],
            deletedSongIdentities: ["nas-b:/deleted-2.flac"]
        )
        let oldest = MusicLibrary.Snapshot(
            songs: oldestSongs,
            playlists: [],
            playlistSongIDs: [:],
            recentPlaybackSongIDs: ["nas-b-song-25"],
            deletedSongIdentities: ["nas-b:/deleted-3.flac"]
        )

        let payloads = try [newest, middle, oldest].map(Self.encodeSnapshot)
        let wholeCatalog: Set<String> = ["server-whole"]

        for pageSize in [1, 4, 9, 1_000] {
            let reference = try MusicLibrary.mergingDeviceSnapshots(
                payloads,
                wholeCatalogSourceIDs: wholeCatalog
            )
            let streamed = try LibrarySnapshotSync.mergingDeviceSnapshotsStreaming(
                payloads,
                wholeCatalogSourceIDs: wholeCatalog,
                pageSize: pageSize
            )
            XCTAssertEqual(streamed.skippedDeviceCount, reference.skippedDeviceCount, "pageSize=\(pageSize)")
            let decodedRef = try Self.decodeSnapshot(reference.data)
            let decodedStream = try Self.decodeSnapshot(streamed.data)
            XCTAssertEqual(decodedStream.songs, decodedRef.songs, "pageSize=\(pageSize): songs order and contents")
            XCTAssertEqual(decodedStream.playlists, decodedRef.playlists, "pageSize=\(pageSize): playlists")
            XCTAssertEqual(decodedStream.playlistSongIDs, decodedRef.playlistSongIDs, "pageSize=\(pageSize): membership")
            XCTAssertEqual(
                Set(decodedStream.deletedSongIdentities ?? []),
                Set(decodedRef.deletedSongIdentities ?? []),
                "pageSize=\(pageSize): tombstones"
            )
            XCTAssertEqual(decodedStream.recentPlaybackSongIDs, decodedRef.recentPlaybackSongIDs)
            XCTAssertEqual(decodedStream.artworkAssets, decodedRef.artworkAssets)
            XCTAssertEqual(decodedStream.cachedArtworkAssets, decodedRef.cachedArtworkAssets)
            XCTAssertEqual(decodedStream.artworkCacheReferences, decodedRef.artworkCacheReferences)
            XCTAssertEqual(decodedStream.coverContentSongIDs, decodedRef.coverContentSongIDs)
        }

        // Tight byteLimit skips older device payloads gracefully while preserving the newest device snapshot.
        let tightLimit = payloads[0].count + 200
        let refTight = try MusicLibrary.mergingDeviceSnapshots(payloads, byteLimit: tightLimit)
        let streamTight = try LibrarySnapshotSync.mergingDeviceSnapshotsStreaming(
            payloads, byteLimit: tightLimit, pageSize: 3
        )
        XCTAssertEqual(streamTight.skippedDeviceCount, refTight.skippedDeviceCount)
        XCTAssertEqual(try Self.decodeSnapshot(streamTight.data).songs, try Self.decodeSnapshot(refTight.data).songs)
    }

    /// 四台设备的曲库几乎一样。以前先抄一遍最新的,再每台把前面的整份抄两遍,临时文件一共写七遍左右。
    func testMergingFourNearlyIdenticalDevicesWritesTheLibraryOnce() throws {
        let payloads = try (0..<4).map { device in
            var songs = (0..<1_500).map { Self.makeSong(index: $0, sourceID: "nas-a") }
            songs += (0..<(device * 5)).map { Self.makeSong(index: $0, sourceID: "nas-\(device)") }
            return try Self.encodeSnapshot(MusicLibrary.Snapshot(
                songs: songs, playlists: [Playlist(id: "device-\(device)", name: "Device \(device)", syncRevision: 1)],
                playlistSongIDs: ["device-\(device)": ["nas-a-song-\(device)"]]
            ))
        }
        let before = LibraryCatalogExportOutput.fileBytesForTesting.withLock { $0 }
        let merged = try LibrarySnapshotSync.mergingDeviceSnapshotsStreaming(payloads, pageSize: 200)
        let written = LibraryCatalogExportOutput.fileBytesForTesting.withLock { $0 } - before
        print("SNAPSHOT_MERGE_WRITES devices=4 songs=1530 library=\(merged.data.count) written=\(written)")
        XCTAssertLessThan(Double(written), Double(merged.data.count) * 1.1)

        // 上限从「只放得下最新的」到「全放得下」,跳过哪几台、留下哪些歌都与参考实现一致。
        let limits = [payloads[0].count] + payloads.map { $0.count + 700 } + [merged.data.count - 1, merged.data.count]
        for limit in limits {
            let reference = try MusicLibrary.mergingDeviceSnapshots(payloads, byteLimit: limit)
            let streamed = try LibrarySnapshotSync.mergingDeviceSnapshotsStreaming(payloads, byteLimit: limit, pageSize: 200)
            XCTAssertLessThanOrEqual(streamed.data.count, limit)
            XCTAssertEqual(streamed.skippedDeviceCount, reference.skippedDeviceCount, "limit=\(limit)")
            let expected = try Self.decodeSnapshot(reference.data), actual = try Self.decodeSnapshot(streamed.data)
            XCTAssertEqual(actual.songs, expected.songs, "limit=\(limit)")
            XCTAssertEqual(actual.playlists.map(\.id).sorted(), expected.playlists.map(\.id).sorted(), "limit=\(limit)")
        }
    }

    func testMergingStartsFromADeviceWithoutSongs() throws {
        let empty = Data(#"{"songs":[ ],"playlists":[]}"#.utf8)
        let other = try Self.encodeSnapshot(MusicLibrary.Snapshot(
            songs: (0..<3).map { Self.makeSong(index: $0, sourceID: "nas-a") }, playlists: []
        ))
        let merged = try LibrarySnapshotSync.mergingDeviceSnapshotsStreaming([empty, other, empty], pageSize: 2)
        XCTAssertEqual(merged.skippedDeviceCount, 0)
        XCTAssertEqual(try Self.decodeSnapshot(merged.data).songs.count, 3)
        let alone = try LibrarySnapshotSync.mergingDeviceSnapshotsStreaming([empty, empty])
        XCTAssertTrue(try Self.decodeSnapshot(alone.data).songs.isEmpty)
    }

    // MARK: - 2. Streaming validation

    func testStreamingValidationChecksEveryPageAndRejectsCorruptSongEntries() throws {
        let songs = (0..<11).map { Self.makeSong(index: $0, sourceID: "nas") }
        let validData = try Self.encodeSnapshot(MusicLibrary.Snapshot(songs: songs, playlists: []))
        XCTAssertTrue(LibrarySnapshotSync.isValidSnapshotDataStreaming(validData, pageSize: 3))
        XCTAssertFalse(LibrarySnapshotSync.isValidSnapshotDataStreaming(Data(validData.prefix(validData.count / 2)), pageSize: 3))

        let badJSON = """
        {"playlists":[],"songs":[{"id":"ok","title":"T","duration":10,"fileFormat":"flac","filePath":"/a.flac","sourceID":"s"},{"id":123}]}
        """.data(using: .utf8)!
        XCTAssertFalse(LibrarySnapshotSync.isValidSnapshotDataStreaming(badJSON, pageSize: 1))
    }

    // MARK: - 3. Streaming TV payload install & catalog-backed local retention

    func testStreamingTVPayloadInstallPreservesCatalogBackedLocalSongsAndUserState() throws {
        let dest = rootDirectory.appendingPathComponent("tv-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let nasSource = MusicSource(id: "nas-main", name: "NAS", type: .webdav)
        let tvLocalSource = MusicSource(id: "tv-scanned", name: "TV SMB", type: .smb)
        let unknownSourceID = "phone-only-unknown"

        // Populate a local LibraryCatalog on TV with TV-scanned songs (no in-memory [Song] needed).
        let localCatalogURL = dest.appendingPathComponent("library-catalog.sqlite")
        let localCatalog = try LibraryCatalog(path: localCatalogURL.path)
        let tvOnlySongs = (0..<9).map { Self.makeSong(index: $0, sourceID: tvLocalSource.id) }
        try localCatalog.apply(upserts: tvOnlySongs)

        let localPlaylist = Playlist(
            id: "tv-local-pl", name: "TV Favorites",
            createdAt: Date(timeIntervalSince1970: 1_730_000_100),
            updatedAt: Date(timeIntervalSince1970: 1_730_000_200),
            syncRevision: 2
        )
        let existingLocalSnapshot = MusicLibrary.Snapshot(
            songs: [],
            playlists: [localPlaylist],
            playlistSongIDs: ["tv-local-pl": [tvOnlySongs[0].id, tvOnlySongs[4].id]],
            deletedSongIdentities: ["nas-main:/removed-on-tv.flac"],
            separateSongStore: true
        )
        let existingData = try Self.encodeSnapshot(existingLocalSnapshot)
        try existingData.write(to: dest.appendingPathComponent("library-cache.json"), options: .atomic)

        let incomingSongs = (0..<14).map { Self.makeSong(index: $0, sourceID: nasSource.id) }
            + [Self.makeSong(index: 99, sourceID: unknownSourceID)]
        let incomingData = try Self.encodeSnapshot(MusicLibrary.Snapshot(
            songs: incomingSongs,
            playlists: [Playlist(id: "phone-pl", name: "Phone")],
            playlistSongIDs: ["phone-pl": [incomingSongs[0].id]]
        ))
        let sourcesData = try LibrarySnapshotSync.makeSnapshotEncoder().encode([nasSource])
        let sync = LibrarySnapshotSync.shared

        // 3a. LAN payload referencing an unknown source is refused cleanly.
        let lanPayload = LANSyncPayload(
            libraryGz: try XCTUnwrap(LibrarySnapshotSync.gzip(incomingData)),
            sourcesGz: try XCTUnwrap(LibrarySnapshotSync.gzip(sourcesData))
        )
        XCTAssertNil(sync.prepareTVPayloadInstall(
            lanPayload, credentialReference: nil, fromCloud: false,
            localSources: [tvLocalSource], existingLibraryData: existingData,
            hasExistingRadioStations: false,
            destinationDirectory: dest, pageSize: 4
        ))

        // 3b. Cloud payload drops unknown source songs page-by-page and appends TV-scanned songs from localCatalog.
        let plan = try XCTUnwrap(sync.prepareTVPayloadInstall(
            lanPayload, credentialReference: nil, fromCloud: true,
            preservingCatalogURL: localCatalogURL,
            preservingSourceIDs: [tvLocalSource.id],
            localSources: [tvLocalSource],
            existingLibraryData: existingData,
            hasExistingRadioStations: false,
            destinationDirectory: dest,
            pageSize: 4
        ))
        XCTAssertTrue(sync.applyTVPayloadInstall(plan.files, destinationDirectory: dest))
        XCTAssertTrue(try LibrarySnapshotSync.recoverTVSnapshot(directory: dest))
        try LibrarySnapshotSync.finishTVSnapshotImport(directory: dest)
        XCTAssertFalse(try LibrarySnapshotSync.recoverTVSnapshot(directory: dest))

        let installedURL = dest.appendingPathComponent("library-cache.json")
        let installed = try Self.decodeSnapshot(Data(contentsOf: installedURL))
        XCTAssertEqual(installed.songs.count, 14 + 9)
        XCTAssertFalse(installed.songs.contains { $0.sourceID == unknownSourceID })
        XCTAssertTrue(installed.songs.contains { $0.id == tvOnlySongs[8].id })
        XCTAssertEqual(Set(installed.playlists.map(\.id)), ["phone-pl", "tv-local-pl"])
        XCTAssertEqual(installed.playlistSongIDs?["tv-local-pl"], [tvOnlySongs[0].id, tvOnlySongs[4].id])
        XCTAssertEqual(installed.deletedSongIdentities, ["nas-main:/removed-on-tv.flac"])
    }

    /// 接收端自己扫过的文件换了个 id 又在快照里出现:不附第二行,引用它的歌单、最近播放和封面改用接收端的 id。
    func testTVPayloadInstallKeepsOneRowForAFileKnownUnderAnotherID() throws {
        let dest = rootDirectory.appendingPathComponent("tv-own-rows", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let server = MusicSource(id: "music-server", name: "Server", type: .daoliyu)
        let drive = MusicSource(id: "cloud-drive", name: "Drive", type: .oneDrive)
        let digest = { (value: String) in
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let phoneRows = (0..<8).map { index -> Song in
            var song = Self.makeSong(index: index, sourceID: index < 5 ? server.id : drive.id)
            song.id = index < 5 ? digest("server-item-\(index)") : "phone-path-\(index)"
            return song
        }
        // 接收端有前四首服务器歌曲和两首网盘歌曲,另有一首只有它有。
        var ownRows = [0, 1, 2, 3, 5, 6].map { index -> Song in
            var song = phoneRows[index]
            song.id = index < 5 ? String(song.id.prefix(32)) : "tv-file-\(index)"
            song.genre = "own"
            return song
        }
        ownRows.append(Self.makeSong(index: 40, sourceID: drive.id))
        let catalogURL = dest.appendingPathComponent("library-catalog.sqlite")
        try LibraryCatalog(path: catalogURL.path).apply(upserts: ownRows)

        let assets = MetadataAssetStore.shared
        var phone = MusicLibrary.Snapshot(songs: phoneRows, playlists: [
            Playlist(id: "mix", name: "Mix", syncRevision: 3, pinnedSongIDs: [phoneRows[5].id]),
        ])
        phone.playlistSongIDs = ["mix": [phoneRows[0].id, phoneRows[5].id, phoneRows[4].id, phoneRows[7].id]]
        phone.recentPlaybackSongIDs = [phoneRows[6].id, phoneRows[1].id]
        phone.artworkCacheReferences = [assets.expectedCoverFileName(for: phoneRows[4].id): "cover"]
        // 接收端的歌单还是旧版本,里面多一首手机已经去掉的歌:按手机的为准,不能因为 id 不同又加回来。
        var local = MusicLibrary.Snapshot(songs: [], playlists: [Playlist(id: "mix", name: "Mix", syncRevision: 2)])
        local.playlistSongIDs = ["mix": [ownRows[0].id, ownRows[2].id, ownRows[6].id]]
        local.separateSongStore = true

        let encoder = LibrarySnapshotSync.makeSnapshotEncoder()
        for pageSize in [3, 100] {
            let plan = try XCTUnwrap(LibrarySnapshotSync.shared.prepareTVPayloadInstall(
                LANSyncPayload(
                    libraryGz: try XCTUnwrap(LibrarySnapshotSync.gzip(Self.encodeSnapshot(phone))),
                    sourcesGz: try XCTUnwrap(LibrarySnapshotSync.gzip(encoder.encode([server, drive])))
                ),
                credentialReference: nil, preservingCatalogURL: catalogURL, preservingSourceIDs: [server.id, drive.id],
                localSources: [server, drive], existingLibraryData: try Self.encodeSnapshot(local),
                hasExistingRadioStations: false, destinationDirectory: dest, pageSize: pageSize
            ))
            let installed = try Self.decodeSnapshot(
                XCTUnwrap(plan.files[dest.appendingPathComponent("library-cache.json")])
            )
            let shortened = String(phoneRows[4].id.prefix(32))
            // 接收端自己的行按源逐个接在后面。
            let own = [4, 5, 6, 0, 1, 2, 3].map { ownRows[$0].id }
            XCTAssertEqual(installed.songs.map(\.id), [shortened, phoneRows[7].id] + own)
            XCTAssertEqual(installed.songs.filter { $0.genre == "own" }.count, 6)
            XCTAssertEqual(plan.replacedSongIDs.count, 7)
            XCTAssertEqual(installed.playlistSongIDs?["mix"],
                           [ownRows[0].id, "tv-file-5", shortened, phoneRows[7].id, ownRows[6].id])
            XCTAssertEqual(installed.playlists.first?.pinnedSongIDs, ["tv-file-5"])
            XCTAssertEqual(installed.recentPlaybackSongIDs, ["tv-file-6", ownRows[1].id])
            XCTAssertEqual(installed.artworkCacheReferences?[assets.expectedCoverFileName(for: shortened)], "cover")
        }
    }

    // MARK: - 4. Streaming catalog import + portable artwork restoration

    /// 在电视上清除过的源(还在音乐源列表里,歌已经删了):装快照时它的歌不随整库回来,局域网来的也不整份拒收。
    func testTVPayloadInstallDropsSongsOfSourcesClearedOnTheTV() throws {
        let dest = rootDirectory.appendingPathComponent("tv-cleared", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let kept = MusicSource(id: "nas-kept", name: "NAS", type: .webdav)
        let cleared = MusicSource(id: "nas-cleared", name: "Old NAS", type: .webdav)
        let songs = (0..<6).map { Self.makeSong(index: $0, sourceID: kept.id) }
            + (10..<15).map { Self.makeSong(index: $0, sourceID: cleared.id) }
        let payload = LANSyncPayload(
            libraryGz: try XCTUnwrap(LibrarySnapshotSync.gzip(Self.encodeSnapshot(MusicLibrary.Snapshot(songs: songs, playlists: [])))),
            sourcesGz: try XCTUnwrap(LibrarySnapshotSync.gzip(LibrarySnapshotSync.makeSnapshotEncoder().encode([kept, cleared])))
        )
        let sync = LibrarySnapshotSync.shared
        for fromCloud in [false, true] {
            let plan = try XCTUnwrap(sync.prepareTVPayloadInstall(
                payload, credentialReference: nil, fromCloud: fromCloud, excludedSourceIDs: [cleared.id],
                localSources: [kept, cleared], hasExistingRadioStations: false,
                destinationDirectory: dest, pageSize: 4
            ), "fromCloud=\(fromCloud)")
            let library = try Self.decodeSnapshot(XCTUnwrap(plan.files[dest.appendingPathComponent("library-cache.json")]))
            XCTAssertEqual(library.songs.count, 6, "fromCloud=\(fromCloud)")
            XCTAssertFalse(library.songs.contains { $0.sourceID == cleared.id })
            let sources = try LibrarySnapshotSync.makeSnapshotDecoder().decode(
                [MusicSource].self, from: XCTUnwrap(plan.files[dest.appendingPathComponent("sources.json")])
            )
            XCTAssertTrue(sources.contains { $0.id == cleared.id }, "the source row stays so it can be restored")
        }
    }

    func testStreamingCatalogImportPopulatesAuthoritativeCatalogAndRestoresArtwork() throws {
        let importDir = rootDirectory.appendingPathComponent("catalog-import", isDirectory: true)
        let assetDir = rootDirectory.appendingPathComponent("assets", isDirectory: true)
        let assetStore = MetadataAssetStore(storageDirectory: assetDir)
        let jpeg = try Self.makeValidJPEGBytes()

        let songs = (0..<23).map { Self.makeSong(index: $0, sourceID: "nas-stream", albumTitle: "流式专辑 \($0 / 5)") }
        let firstSongCoverName = assetStore.expectedCoverFileName(for: songs[0].id)
        let senderAssets = MetadataAssetStore(storageDirectory: rootDirectory.appendingPathComponent("sender-assets", isDirectory: true))
        let customContentID = try XCTUnwrap(senderAssets.storeCustomArtworkSync(jpeg))

        let snapshot = MusicLibrary.Snapshot(
            songs: songs,
            playlists: [Playlist(id: "p1", name: "Streamed")],
            artworkAssets: [customContentID: jpeg],
            cachedArtworkAssets: [customContentID: jpeg],
            artworkCacheReferences: [firstSongCoverName: customContentID],
            playlistSongIDs: ["p1": [songs[0].id, songs[5].id]]
        )
        try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
        let snapshotURL = importDir.appendingPathComponent("library-cache.json")
        try Self.encodeSnapshot(snapshot).write(to: snapshotURL, options: .atomic)

        let outcome = try LibrarySnapshotSync.importSnapshotIntoCatalogStreaming(
            snapshotURL: snapshotURL,
            destinationDirectory: importDir,
            assetStore: assetStore,
            batchSize: 5,
            rewriteSonglessSnapshot: true
        )
        XCTAssertEqual(outcome.progress.imported, 23)
        XCTAssertEqual(outcome.restoredCustomArtworkCount, 1)
        XCTAssertEqual(outcome.restoredCachedArtworkCount, 1)

        let catalog = try LibraryCatalog(path: importDir.appendingPathComponent("library-catalog.sqlite").path)
        XCTAssertTrue(try catalog.isAuthoritative())
        XCTAssertEqual(try catalog.songCount(.everything), 23)
        XCTAssertEqual(try catalog.albumKeys(visibleOnly: true).keys.count, 5)
        XCTAssertEqual(try catalog.song(id: songs[17].id)?.title, songs[17].title)

        let rewritten = try Self.decodeSnapshot(Data(contentsOf: snapshotURL))
        XCTAssertTrue(rewritten.songs.isEmpty, "rewritten snapshot stores songs exclusively in LibraryCatalog")
        XCTAssertEqual(rewritten.separateSongStore, true)
        XCTAssertEqual(rewritten.playlists.map(\.id), ["p1"])
    }

    /// Apple TV 拉快照失败的归类决定之后重不重试、要不要请用户去手机上传(REQ-242)。
    func testTVSnapshotFetchFailureClassification() {
        typealias Sync = LibrarySnapshotSync
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: CKError(.unknownItem)), .snapshotMissing)
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: CKError(.notAuthenticated)), .accountUnavailable)
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: CKError(.networkUnavailable)), .transient(retryAfter: nil))
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: CKError(.serviceUnavailable)), .transient(retryAfter: nil))
        let limited = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 30.0])
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: limited), .transient(retryAfter: 30))
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: URLError(.notConnectedToInternet)), .transient(retryAfter: nil))
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: CancellationError()), .transient(retryAfter: nil))
        XCTAssertEqual(Sync.tvSnapshotFetchFailure(for: CocoaError(.coderReadCorrupt)), .unusable)
    }
}
