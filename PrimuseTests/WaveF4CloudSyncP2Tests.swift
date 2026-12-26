import CloudKit
import Foundation
import PalveniConnect
import PrimuseKit
import XCTest
@testable import Primuse

/// Wave F4 Cloud Sync P2 regression tests (`01:P2-1` through `01:P2-6`).
@MainActor
final class WaveF4CloudSyncP2Tests: XCTestCase {
    private var rootDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaveF4CloudSyncP2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        LibrarySnapshotSync.uploadDatabaseForTesting = nil
        LibrarySnapshotSync.automaticUploadDefaultsForTesting = nil
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        try await super.tearDown()
    }

    // MARK: - 01:P2-1 PeerScanSeedStore streaming install & TV rawLibraryData zero-gzip path

    func testPeerScanSeedStoreStreamsMultiPageInstallWithoutMaterializingWholeLibrary() async throws {
        let storeDir = rootDirectory.appendingPathComponent("peer-seeds", isDirectory: true)
        let store = PeerScanSeedStore(directory: storeDir)
        let now = Date(timeIntervalSince1970: 1_730_000_000)

        func makeUsableSong(id: String, sourceID: String, track: Int) -> Song {
            var song = Song(
                id: id,
                title: "Track \(track)",
                albumTitle: "Album \(sourceID)",
                artistName: "Artist",
                trackNumber: track,
                duration: 210,
                fileFormat: .flac,
                filePath: "/Music/\(sourceID)/\(track).flac",
                sourceID: sourceID,
                fileSize: 12_345,
                lastModified: now
            )
            song.sampleRate = 44_100
            song.bitRate = 1_000
            return song
        }

        let songs = [
            makeUsableSong(id: "s1", sourceID: "src-a", track: 1),
            makeUsableSong(id: "s2", sourceID: "src-b", track: 2),
            makeUsableSong(id: "s3", sourceID: "src-a", track: 3),
            makeUsableSong(id: "s4", sourceID: "src-excluded", track: 4),
            makeUsableSong(id: "s5", sourceID: "src-b", track: 5),
            makeUsableSong(id: "s6", sourceID: "src-a", track: 6),
        ]
        let coverKey1 = String(repeating: "a", count: 64)
        let coverKey2 = String(repeating: "b", count: 64)
        let snapshot = MusicLibrary.Snapshot(
            songs: songs,
            playlists: [],
            coverContentSongIDs: [coverKey1: ["s1", "s3"], coverKey2: ["s2"]]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)

        let entry = LibrarySnapshotDeviceEntry(
            deviceID: "peer-device-1",
            deviceName: "Peer Mac",
            modifiedAt: now,
            songCount: songs.count
        )
        let scope = PeerScanSeedScope(wanted: ["src-a", "src-b"], excluded: ["src-excluded"])

        let writtenSources = await store.installDeviceForTesting(
            entry,
            libraryData: data,
            scope: scope,
            previousSourceIDs: ["src-stale"],
            pageSize: 2
        )
        XCTAssertEqual(writtenSources, ["src-a", "src-b"])

        let seedsA = PeerScanSeedStore.loadSeeds(forSourceID: "src-a", in: storeDir)
        XCTAssertEqual(Set(seedsA.keys), ["s1", "s3", "s6"])
        XCTAssertEqual(seedsA["s1"]?.coverContentKey, coverKey1)
        XCTAssertEqual(seedsA["s3"]?.coverContentKey, coverKey1)
        XCTAssertNil(seedsA["s6"]?.coverContentKey)

        let seedsB = PeerScanSeedStore.loadSeeds(forSourceID: "src-b", in: storeDir)
        XCTAssertEqual(Set(seedsB.keys), ["s2", "s5"])
        XCTAssertEqual(seedsB["s2"]?.coverContentKey, coverKey2)

        XCTAssertTrue(PeerScanSeedStore.loadSeeds(forSourceID: "src-excluded", in: storeDir).isEmpty)
        XCTAssertTrue(PeerScanSeedStore.loadSeeds(forSourceID: "src-stale", in: storeDir).isEmpty)
    }

    func testPrepareTVPayloadInstallAcceptsRawLibraryDataWithoutGzipRoundTrip() throws {
        let sync = LibrarySnapshotSync(storageDirectoryURL: rootDirectory)
        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let remoteSource = MusicSource(id: "nas-remote", name: "NAS", type: .webdav)
        let ownSource = MusicSource(id: "nas-own", name: "Own", type: .webdav)

        let incomingSong = Song(
            id: "remote-1", title: "Remote Song", albumTitle: "A", artistName: "Artist",
            duration: 180, fileFormat: .flac, filePath: "/a/1.flac", sourceID: remoteSource.id
        )
        let preservedSong = Song(
            id: "own-1", title: "Own Song", albumTitle: "B", artistName: "Artist",
            duration: 200, fileFormat: .flac, filePath: "/b/1.flac", sourceID: ownSource.id
        )
        let encoder = LibrarySnapshotSync.makeSnapshotEncoder()
        let rawLibrary = try encoder.encode(MusicLibrary.Snapshot(songs: [incomingSong], playlists: []))
        let sourcesData = try encoder.encode([remoteSource, ownSource])
        let sourcesGz = try XCTUnwrap(LibrarySnapshotSync.gzip(sourcesData))

        // `libraryGz` is intentionally nil: CloudKit TV receive now hands mapped `rawLibraryData` directly.
        let payload = LANSyncPayload(
            libraryGz: nil,
            sourcesGz: sourcesGz,
            rawLibraryData: rawLibrary
        )
        let plan = try XCTUnwrap(sync.prepareTVPayloadInstall(
            payload,
            credentialReference: nil,
            fromCloud: true,
            preservingSongs: [preservedSong],
            localSources: [ownSource],
            existingLibraryData: try encoder.encode(MusicLibrary.Snapshot(
                songs: [],
                playlists: [Playlist(id: "p1", name: "Keep", createdAt: now, updatedAt: now)],
                playlistSongIDs: ["p1": [preservedSong.id]]
            )),
            hasExistingRadioStations: false,
            destinationDirectory: rootDirectory,
            pageSize: 1
        ))
        let installedLibraryData: Data = try XCTUnwrap(
            plan.files[rootDirectory.appendingPathComponent("library-cache.json")]
        )
        let installed = try LibrarySnapshotSync.makeSnapshotDecoder().decode(
            MusicLibrary.Snapshot.self,
            from: installedLibraryData
        )
        XCTAssertEqual(Set(installed.songs.map { $0.id }), ["remote-1", "own-1"])
        XCTAssertEqual(installed.playlistSongIDs?["p1"], ["own-1"])
    }

    func testPrepareTVPayloadInstallDeduplicatesShortenedAndFullIDIncomingRows() throws {
        let sync = LibrarySnapshotSync(storageDirectoryURL: rootDirectory)
        let source = MusicSource(id: "fn-1", name: "FnOS", type: .fnMusic)
        let shortID = String(repeating: "a", count: 32)
        let longID = shortID + String(repeating: "b", count: 32)
        let shortSong = Song(
            id: shortID, title: "Track", albumTitle: "Album", artistName: "Artist",
            duration: 180, fileFormat: .flac, filePath: "/music/track.flac", sourceID: source.id
        )
        let longSong = Song(
            id: longID, title: "Track", albumTitle: "Album", artistName: "Artist",
            duration: 180, fileFormat: .flac, filePath: "/music/track.flac", sourceID: source.id
        )
        let encoder = LibrarySnapshotSync.makeSnapshotEncoder()
        let sourcesGz = try XCTUnwrap(LibrarySnapshotSync.gzip(try encoder.encode([source])))

        for pair in [[shortSong, longSong], [longSong, shortSong]] {
            let rawLibrary = try encoder.encode(MusicLibrary.Snapshot(songs: pair, playlists: []))
            let payload = LANSyncPayload(libraryGz: nil, sourcesGz: sourcesGz, rawLibraryData: rawLibrary)
            let plan = try XCTUnwrap(sync.prepareTVPayloadInstall(
                payload,
                credentialReference: nil,
                fromCloud: true,
                preservingSongs: [],
                localSources: [],
                existingLibraryData: nil,
                hasExistingRadioStations: false,
                destinationDirectory: rootDirectory,
                pageSize: 1
            ))
            let installedData = try XCTUnwrap(
                plan.files[rootDirectory.appendingPathComponent("library-cache.json")]
            )
            let installed = try LibrarySnapshotSync.makeSnapshotDecoder().decode(
                MusicLibrary.Snapshot.self,
                from: installedData
            )
            XCTAssertEqual(
                installed.songs.map(\.id),
                [shortID],
                "Shortened 64-char incoming ID must deduplicate against existing 32-char incoming row in any order"
            )
        }
    }

    // MARK: - 01:P2-2 CloudKit scalability & hygiene

    func testCappedInlineSongIDsBoundsHugePlaylistBelowCloudKitLimit() {
        let hugeIDs = (0..<25_000).map { String(format: "song-%08d-aaaaaaaa-bbbb-cccc-dddddddd", $0) }
        let capped = CloudKitSyncService.cappedInlineSongIDs(hugeIDs)
        XCTAssertTrue(capped.truncated)
        XCTAssertLessThan(capped.inline.count, hugeIDs.count)
        XCTAssertLessThanOrEqual(
            CloudKitSyncService.inlineSongIDsUTF8Cost(capped.inline),
            CloudKitSyncService.playlistInlineSongIDsByteLimit
        )
        XCTAssertEqual(capped.inline, Array(hugeIDs.prefix(capped.inline.count)))

        let smallIDs = ["a", "b", "c"]
        let uncapped = CloudKitSyncService.cappedInlineSongIDs(smallIDs)
        XCTAssertFalse(uncapped.truncated)
        XCTAssertEqual(uncapped.inline, smallIDs)
    }

    func testPlaylistMembershipCombinedInlineBudgetStagingAndAckCleanup() async throws {
        let library = MusicLibrary(storageDirectory: rootDirectory, deferredMaintenanceAllowed: { false })
        await library.whenReady()
        let syncService = CloudKitSyncService(
            library: library,
            sourcesStore: SourcesStore(storageDirectoryURL: rootDirectory),
            radioStationsStore: RadioStationsStore(storeURL: rootDirectory.appendingPathComponent("radio-stations.json")),
            scraperSettingsStore: ScraperSettingsStore()
        )
        let now = Date(timeIntervalSince1970: 1_730_000_000)

        // 1. Combined inline budget: songIDs alone (< 400 KB) + identities alone (< 700 KB),
        //    but together > 700 KB -> must offload envelope to CKAsset so record stays under 1 MB.
        let combinedPlaylistID = "wave-f4-combined-\(UUID().uuidString)"
        let combinedStageURL = CloudKitSyncService.playlistEnvelopeAssetURL(
            for: combinedPlaylistID, relativeTo: syncService.stateURL
        )
        defer { try? FileManager.default.removeItem(at: combinedStageURL) }

        let combinedIDs = (0..<5_500).map { String(format: "comb-%08d-aaaaaaaa-bbbb-cccc-dddddddd", $0) }
        XCTAssertFalse(CloudKitSyncService.cappedInlineSongIDs(combinedIDs).truncated)
        let combinedIdentities = combinedIDs.prefix(2_500).map { id in
            SongIdentity(songID: id, title: "Title \(id)", artistName: "Artist", duration: 200, cloudAccountID: nil, filePath: "/\(id).flac")
        }
        let combinedPlaylist = Playlist(id: combinedPlaylistID, name: "Combined", createdAt: now, updatedAt: now)
        let previewEnvelope = try JSONEncoder().encode(
            PlaylistCloudSyncEnvelope(playlist: combinedPlaylist, songIdentities: Array(combinedIdentities))
        )
        let inlineSongIDsBytes = CloudKitSyncService.inlineSongIDsUTF8Cost(combinedIDs)
        XCTAssertLessThanOrEqual(inlineSongIDsBytes, CloudKitSyncService.playlistInlineSongIDsByteLimit)
        XCTAssertLessThanOrEqual(previewEnvelope.count, CloudKitSyncService.playlistEnvelopeInlineLimit)
        XCTAssertGreaterThan(
            inlineSongIDsBytes + previewEnvelope.count,
            CloudKitSyncService.playlistEnvelopeInlineLimit,
            "Fixture must exceed combined inline limit while each field alone stays below its individual limit"
        )
        let combinedRecord = CKRecord(
            recordType: CloudKitSyncService.RecordType.playlist,
            recordID: CKRecord.ID(recordName: "\(CloudKitSyncService.RecordType.playlist)/\(combinedPlaylistID)")
        )
        XCTAssertTrue(syncService.populatePlaylistMembershipFields(
            record: combinedRecord,
            playlist: combinedPlaylist,
            songIDs: combinedIDs,
            identities: Array(combinedIdentities),
            memberSnapshots: nil
        ))
        XCTAssertNil(combinedRecord[CloudKitSyncService.songIdentitiesField], "Combined >700 KB record must offload envelope to CKAsset")
        XCTAssertNotNil(combinedRecord[CloudKitSyncService.songIdentitiesAssetField])
        XCTAssertTrue(FileManager.default.fileExists(atPath: combinedStageURL.path))

        // Shrinking back inline must remove the previously staged envelope file.
        let shrunkRecord = CKRecord(
            recordType: CloudKitSyncService.RecordType.playlist,
            recordID: combinedRecord.recordID
        )
        XCTAssertTrue(syncService.populatePlaylistMembershipFields(
            record: shrunkRecord,
            playlist: combinedPlaylist,
            songIDs: ["s1", "s2"],
            identities: [],
            memberSnapshots: nil
        ))
        XCTAssertNotNil(shrunkRecord[CloudKitSyncService.songIdentitiesField])
        XCTAssertNil(shrunkRecord[CloudKitSyncService.songIdentitiesAssetField])
        XCTAssertFalse(FileManager.default.fileExists(atPath: combinedStageURL.path), "Shrinking inline must remove stale staged file")

        // 2. Truncated huge playlist: staging created -> server ack with nil CKAsset.fileURL
        //    still recovers full songIDs from staged file before deleting it.
        let hugePlaylistID = "wave-f4-huge-\(UUID().uuidString)"
        let hugeStageURL = CloudKitSyncService.playlistEnvelopeAssetURL(
            for: hugePlaylistID, relativeTo: syncService.stateURL
        )
        defer { try? FileManager.default.removeItem(at: hugeStageURL) }

        let hugeIDs = (0..<10_000).map { String(format: "huge-%08d-aaaaaaaa-bbbb-cccc-dddddddd", $0) }
        let hugePlaylist = Playlist(id: hugePlaylistID, name: "Huge", createdAt: now, updatedAt: now)
        let hugeRecord = CKRecord(
            recordType: CloudKitSyncService.RecordType.playlist,
            recordID: CKRecord.ID(recordName: "\(CloudKitSyncService.RecordType.playlist)/\(hugePlaylistID)")
        )
        XCTAssertTrue(syncService.populatePlaylistMembershipFields(
            record: hugeRecord,
            playlist: hugePlaylist,
            songIDs: hugeIDs,
            identities: [],
            memberSnapshots: nil
        ))
        let inlineIDs = try XCTUnwrap(hugeRecord["songIDs"] as? [String])
        XCTAssertLessThan(inlineIDs.count, hugeIDs.count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hugeStageURL.path))
        XCTAssertEqual(syncService.resolvedPlaylistSongIDs(from: hugeRecord), hugeIDs)

        // Simulate a CloudKit server-returned saved record whose CKAsset fileURL is nil.
        let serverAckRecord = CKRecord(
            recordType: CloudKitSyncService.RecordType.playlist,
            recordID: hugeRecord.recordID
        )
        serverAckRecord["songIDs"] = inlineIDs
        syncService.acknowledgeSavedPlaylistRecord(serverAckRecord)
        XCTAssertEqual(library.playlistSyncBaseSongIDs[hugePlaylistID], hugeIDs)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hugeStageURL.path), "Ack must delete staged envelope file")
    }

    func testNonPlaylistRecordIDsAreExcludedFromPlaylistSyncBase() async {
        let motionID = MotionCoverCloudRecordID.binding(for: .album("album-1"))
        let songCoverID = CloudKitSyncService.songCoverAssetPrefix + String(repeating: "a", count: 64)
        let artworkID = LibraryArtworkOwner(kind: .album, id: "album-1").cloudRecordID

        XCTAssertFalse(CloudKitSyncService.isRealUserPlaylistRecordID(motionID))
        XCTAssertFalse(CloudKitSyncService.isRealUserPlaylistRecordID(songCoverID))
        XCTAssertFalse(CloudKitSyncService.isRealUserPlaylistRecordID(artworkID))
        XCTAssertTrue(CloudKitSyncService.isRealUserPlaylistRecordID("playlist-user-123"))

        let library = MusicLibrary(storageDirectory: rootDirectory, deferredMaintenanceAllowed: { false })
        await library.whenReady()
        library.markPlaylistSynced(id: motionID, songIDs: [])
        library.markPlaylistSynced(id: songCoverID, songIDs: [])
        library.markPlaylistSynced(id: artworkID, songIDs: [])
        XCTAssertNil(library.playlistSyncBaseSongIDs[motionID])
        XCTAssertNil(library.playlistSyncBaseSongIDs[songCoverID])
        XCTAssertNil(library.playlistSyncBaseSongIDs[artworkID])

        library.markPlaylistSynced(id: "playlist-user-123", songIDs: ["s1"])
        XCTAssertEqual(library.playlistSyncBaseSongIDs["playlist-user-123"], ["s1"])
    }

    func testAttachSourcesSnapshotReturnsUniqueStagingURLForCallerCleanup() throws {
        let sync = LibrarySnapshotSync(storageDirectoryURL: rootDirectory)
        let sources = (0..<20).map { idx in
            MusicSource(id: "src-\(idx)", name: "Source \(idx) " + String(repeating: "x", count: 40), type: .webdav)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let raw = try encoder.encode(sources)
        let record = CKRecord(recordType: "LibrarySnapshot")

        let attached = sync.attachSourcesSnapshot(
            record,
            rawData: raw,
            gzKey: "sourcesGz",
            assetKey: "sources",
            inlineLimit: 1
        )
        let stagingURL = try XCTUnwrap(attached.stagingURL, "Overflowing sources asset must return a cleanup stagingURL")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingURL.path))
        XCTAssertNotEqual(stagingURL.lastPathComponent, "sources-sync.json")
        try FileManager.default.removeItem(at: stagingURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingURL.path))
    }

    // MARK: - 01:P2-3 Explicit upload refuses unrefilled or unreadable catalog

    func testExplicitUploadRefusesCatalogMarkedRebuiltAfterCorruptionOrCorrupt() async throws {
        final class RejectingUploadDatabase: LibrarySnapshotUploadDatabase, @unchecked Sendable {
            func fetchUploadRecord(_ recordID: CKRecord.ID) async throws -> CKRecord {
                XCTFail("Upload must abort before touching CloudKit")
                throw CancellationError()
            }
            func saveUploadRecord(
                _ record: CKRecord,
                savePolicy: CKModifyRecordsOperation.RecordSavePolicy
            ) async throws -> Result<CKRecord, Error>? {
                XCTFail("Upload must abort before saving to CloudKit")
                return nil
            }
            func deleteUploadRecord(_ recordID: CKRecord.ID) async throws {
                XCTFail("Upload must not delete cloud device record while catalog is unrefilled")
            }
        }

        let catalogURL = rootDirectory.appendingPathComponent("library-catalog.sqlite")
        let catalog = try LibraryCatalog(path: catalogURL.path)
        try catalog.markAuthoritative()
        try catalog.markRebuiltAfterCorruption()

        let sync = LibrarySnapshotSync(storageDirectoryURL: rootDirectory)
        LibrarySnapshotSync.uploadDatabaseForTesting = RejectingUploadDatabase()

        let result = await sync.uploadNowResult(owner: .explicit)
        if case .failure(.snapshotPreparationFailed) = result {
            // Expected fail-closed rejection.
        } else {
            XCTFail("Expected .failure(.snapshotPreparationFailed), got \(result)")
        }

        // Also fail closed if catalog file on disk is corrupt/unreadable.
        try Data("corrupt-bytes".utf8).write(to: catalogURL, options: .atomic)
        let corruptResult = await sync.uploadNowResult(owner: .explicit)
        if case .failure(.snapshotPreparationFailed) = corruptResult {
            // Expected fail-closed rejection.
        } else {
            XCTFail("Expected .failure(.snapshotPreparationFailed) on corrupt catalog, got \(corruptResult)")
        }
    }

    // MARK: - 01:P2-5 Real outlook & background task for in-memory pending small state

    func testRealOutlookAndBackgroundGrantWithOnlyPendingSmallStateChanged() async throws {
        let suite = "wave-f4-bg-grant-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        LibrarySnapshotSync.automaticUploadDefaultsForTesting = defaults
        defer {
            LibrarySnapshotSync.automaticUploadDefaultsForTesting = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let library = MusicLibrary(storageDirectory: rootDirectory, deferredMaintenanceAllowed: { false })
        await library.whenReady()
        let song = Song(
            id: "s-bg-1", title: "Track", albumTitle: "Album", artistName: "Artist",
            duration: 180, fileFormat: .flac, filePath: "/t.flac", sourceID: "src-1"
        )
        library.addSongs([song], affectedSourceIDs: ["src-1"])
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Failed to persist initial library")
        }

        let sync = LibrarySnapshotSync(storageDirectoryURL: rootDirectory)
        let initialFingerprint = try XCTUnwrap(sync.automaticUploadFingerprint())
        sync.recordCompletedAutomaticUpload(fingerprint: initialFingerprint)

        // Real outlook right after upload: disk unchanged -> isOwed == false AND isBackgroundGrantFeasible == false,
        // yet background grant for in-memory pending small state IS allowed.
        let realOutlook = sync.automaticUploadOutlook(forBackgroundGrant: true)
        XCTAssertFalse(realOutlook.isOwed)
        XCTAssertFalse(realOutlook.isBackgroundGrantFeasible)
        XCTAssertTrue(realOutlook.allowsBackgroundGrantForPendingSmallState)

        var begun = 0
        var ended = 0
        var persisted = 0
        var outlookCalls = 0
        var uploadedTriggers: [String] = []
        let env = LifecycleSnapshotUploadCoordinator.Environment(
            outlook: { forBackgroundGrant in
                outlookCalls += 1
                return sync.automaticUploadOutlook(forBackgroundGrant: forBackgroundGrant)
            },
            noteSkipped: { _ in },
            upload: { trigger, _ in uploadedTriggers.append(trigger) },
            cancelUpload: { _ in },
            beginBackgroundTime: { _ in
                begun += 1
                return LifecycleSnapshotUploadCoordinator.BackgroundTime { ended += 1 }
            },
            settleGrace: .milliseconds(500)
        )
        let coordinator = LifecycleSnapshotUploadCoordinator(environment: env)

        func waitUntil(_ condition: @MainActor () -> Bool) async throws {
            for _ in 0..<150 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        #if os(iOS)
        // 1. With pending small state: holds background time even though real outlook has isOwed == false.
        coordinator.sceneWillSettleInBackground(
            syncEnabled: true, isPlaybackActive: false, hasPendingSmallState: true
        )
        try await waitUntil { outlookCalls >= 1 }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(begun, 1)
        XCTAssertEqual(ended, 0, "Real outlook must keep background time held for pending small state")
        XCTAssertTrue(coordinator.holdsBackgroundTime)

        // 2. Without pending small state: releases background time immediately.
        coordinator.sceneWillSettleInBackground(
            syncEnabled: true, isPlaybackActive: false, hasPendingSmallState: false
        )
        try await waitUntil { !coordinator.holdsBackgroundTime && ended == 2 }
        XCTAssertEqual(ended, 2)
        XCTAssertFalse(coordinator.holdsBackgroundTime)
        #endif

        // 3. Background schedule with pending small state proceeds to persist + upload despite real isOwed == false.
        coordinator.schedule(
            trigger: "background", after: .zero, syncEnabled: true, hasPendingSmallState: true,
            mayUpload: { true }, persist: { persisted += 1; return true }
        )
        try await waitUntil { uploadedTriggers == ["background"] }
        XCTAssertEqual(persisted, 1)
        XCTAssertEqual(uploadedTriggers, ["background"])

        // 4. Huge infeasible library: allowsBackgroundGrantForPendingSmallState becomes false and releases background time.
        sync.automaticUploadTimings = AutomaticUploadTimeBudget.Measurements(
            exportMilliseconds: 20_000, preparationPageMilliseconds: 1_200, preparationFinishMilliseconds: 15_000,
            checkpointMilliseconds: 500, restoreMilliseconds: 100, totalSongs: 250_000, preparationPageSize: 1_000
        )
        let infeasibleOutlook = sync.automaticUploadOutlook(forBackgroundGrant: true)
        XCTAssertFalse(infeasibleOutlook.isOwed)
        XCTAssertFalse(infeasibleOutlook.isBackgroundGrantFeasible)
        XCTAssertFalse(infeasibleOutlook.allowsBackgroundGrantForPendingSmallState)
        #if os(iOS)
        coordinator.sceneWillSettleInBackground(
            syncEnabled: true, isPlaybackActive: false, hasPendingSmallState: true
        )
        try await waitUntil { !coordinator.holdsBackgroundTime }
        XCTAssertFalse(coordinator.holdsBackgroundTime, "Infeasible huge library must not hold background time")
        #endif
    }

    // MARK: - 01:P2-6 Offline PalveniFamilySession cert retry & MotionCover cross-device delete guard

    func testPalveniConnectRetriesCertificateRefreshAfterOfflineFailure() async throws {
        let suite = "palveni-cert-retry-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = PalveniConnectService(
            defaults: defaults,
            keychain: DeviceKeychain(service: "com.welape.primuse.test.\(UUID().uuidString)"),
            endpoints: PalveniConnectEndpointPool()
        )
        let client = try ConnectClient.restore(
            controlURL: "https://connect.example.invalid",
            alternateURLs: [],
            keychain: service.keychain
        )

        var outcomes = [false, true, true]
        var attempts = 0
        service.certificateRefresher = { _, _ in
            attempts += 1
            return outcomes.isEmpty ? true : outcomes.removeFirst()
        }

        // First refresh fails (offline launch): certificatesRefreshedAt must remain nil.
        await service.adopt(client, user: nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 1)
        XCTAssertNil(service.certificatesRefreshedAt)

        // Becoming active after regaining connectivity retries and succeeds.
        service.sceneDidBecomeActive()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 2)
        XCTAssertNotNil(service.certificatesRefreshedAt)

        // Subsequent active transition while certificates are fresh skips redundant refresh.
        service.sceneDidBecomeActive()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 2)
    }

    func testPalveniConnectStaleCertificateRefreshCannotClobberNewerTaskHandle() async throws {
        let suite = "palveni-cert-race-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = PalveniConnectService(
            defaults: defaults,
            keychain: DeviceKeychain(service: "com.welape.primuse.test.\(UUID().uuidString)"),
            endpoints: PalveniConnectEndpointPool()
        )
        let client1 = try ConnectClient.restore(
            controlURL: "https://connect.example.invalid", alternateURLs: [], keychain: service.keychain
        )
        let client2 = try ConnectClient.restore(
            controlURL: "https://connect.example.invalid", alternateURLs: [], keychain: service.keychain
        )

        var continuations: [CheckedContinuation<Bool, Never>] = []
        service.certificateRefresher = { _, _ in
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }

        await service.adopt(client1, user: nil)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(continuations.count, 1)

        await service.adopt(client2, user: nil)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(continuations.count, 2)
        XCTAssertNotNil(service.certificateRefreshTask)

        // Finish stale task 1: must NOT clear task 2's handle or mark certificates refreshed.
        continuations[0].resume(returning: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNotNil(service.certificateRefreshTask, "Stale refresh task must not clobber newer certificateRefreshTask")
        XCTAssertNil(service.certificatesRefreshedAt)

        // Finish active task 2: clears handle and records refresh timestamp.
        continuations[1].resume(returning: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(service.certificateRefreshTask)
        XCTAssertNotNil(service.certificatesRefreshedAt)
    }

    func testMotionCoverCloudDeleteDefersDuringGraceAndCancelsWhenReferenced() {
        let t0 = Date(timeIntervalSince1970: 1_730_000_000)
        let pending = MotionCoverCloudVideoTransfer.updatedPendingDeletes(
            existing: [:],
            uploads: [],
            deleted: ["hash-a", "hash-b"],
            now: t0
        )
        XCTAssertEqual(pending.count, 2)

        // Within grace window: nothing deleted yet; hash-a still referenced by another device is cancelled.
        let withinGrace = MotionCoverCloudVideoTransfer.evaluatePendingDeletes(
            pending: pending,
            referencedIDs: ["hash-a"],
            now: t0.addingTimeInterval(60),
            graceInterval: MotionCoverCloudVideoTransfer.deleteGraceInterval
        )
        XCTAssertTrue(withinGrace.readyToDelete.isEmpty)
        XCTAssertEqual(Array(withinGrace.deferred.keys), ["hash-b"])

        // Past grace window with zero references: hash-b is finally ready to delete.
        let pastGrace = MotionCoverCloudVideoTransfer.evaluatePendingDeletes(
            pending: withinGrace.deferred,
            referencedIDs: [],
            now: t0.addingTimeInterval(MotionCoverCloudVideoTransfer.deleteGraceInterval + 1),
            graceInterval: MotionCoverCloudVideoTransfer.deleteGraceInterval
        )
        XCTAssertEqual(pastGrace.readyToDelete, ["hash-b"])
        XCTAssertTrue(pastGrace.deferred.isEmpty)
    }
}
