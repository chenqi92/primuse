import CloudKit
import SwiftUI
import UIKit
import XCTest
import PrimuseKit
@testable import Primuse

/// 专辑 / 艺人简介存在曲库快照里:落盘、重开、跨设备合并都要保住后改的那份。
@MainActor
final class LibraryInsightRecordStoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private static func makeIsolatedStorageDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseLibraryInsightTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func record(_ summary: String, at offset: TimeInterval, deleted: Bool = false) -> LibraryInsightRecord {
        LibraryInsightRecord(
            id: "album-intro-test",
            kind: .album,
            albumTitle: "First Sample",
            artistName: "Tameshi",
            summary: deleted ? "" : summary,
            tags: deleted ? [] : ["Pop"],
            isUserEdited: true,
            updatedAt: t0.addingTimeInterval(offset),
            deletedAt: deleted ? t0.addingTimeInterval(offset) : nil
        )
    }

    private struct IncomingSnapshot: Encodable {
        var songs: [Song] = []
        var playlists: [Playlist] = []
        var libraryInsights: [LibraryInsightRecord]
    }

    private func incomingData(_ records: [LibraryInsightRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(IncomingSnapshot(libraryInsights: records))
    }

    func testSavedIntroSurvivesAReload() async throws {
        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let fullText = String(repeating: "专辑录制于冬季。", count: 500) + "\n\n尾声。"
        library.saveLibraryInsightRecord(record(fullText, at: 10))
        XCTAssertEqual(library.libraryInsightRecord(id: "album-intro-test")?.summary, fullText)
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Snapshot did not persist")
        }
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        XCTAssertEqual(reopened.libraryInsightRecord(id: "album-intro-test")?.summary, fullText)
        XCTAssertEqual(reopened.libraryInsightRecord(id: "album-intro-test")?.tags, ["Pop"])
    }

    func testAnOlderVersionDoesNotReplaceANewerOne() throws {
        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        library.saveLibraryInsightRecord(record("Newer", at: 20))
        library.saveLibraryInsightRecord(record("Older", at: 10))
        XCTAssertEqual(library.libraryInsightRecord(id: "album-intro-test")?.summary, "Newer")
    }

    func testADeletedIntroIsNotRevivedByAnotherDevicesOlderCopy() async throws {
        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        library.saveLibraryInsightRecord(record("Mine", at: 10))
        library.saveLibraryInsightRecord(record("", at: 20, deleted: true))
        XCTAssertNil(library.libraryInsightRecord(id: "album-intro-test"))
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Snapshot did not persist")
        }
        let localData = try Data(contentsOf: directory.appendingPathComponent("library-cache.json"))

        let stale = try MusicLibrary.mergingSnapshotUserState(
            localData: localData,
            incomingData: try incomingData([record("Stale", at: 15)]),
            locallyRetainedSongIDs: []
        )
        let staleDirectory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: staleDirectory) }
        try stale.write(to: staleDirectory.appendingPathComponent("library-cache.json"))
        XCTAssertNil(MusicLibrary(storageDirectory: staleDirectory).libraryInsightRecord(id: "album-intro-test"))

        let newer = try MusicLibrary.mergingSnapshotUserState(
            localData: localData,
            incomingData: try incomingData([record("Rewritten elsewhere", at: 30)]),
            locallyRetainedSongIDs: []
        )
        let newerDirectory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: newerDirectory) }
        try newer.write(to: newerDirectory.appendingPathComponent("library-cache.json"))
        XCTAssertEqual(
            MusicLibrary(storageDirectory: newerDirectory).libraryInsightRecord(id: "album-intro-test")?.summary,
            "Rewritten elsewhere"
        )
    }

    // MARK: - iCloud 逐条同步

    private struct SyncedDevice {
        let library: MusicLibrary
        let sync: CloudKitSyncService

        /// 这台设备上传一份:拼出要发的记录,服务器收下。
        @MainActor
        func upload(_ id: String) throws -> CKRecord {
            let key = try XCTUnwrap(LibraryInsightCloudRecord.key(for: id))
            let outcome = sync.recordBuildOutcomeForTesting(
                recordType: CloudKitSyncService.RecordType.libraryReview, localID: key
            )
            guard case .built(let record) = outcome else { throw CocoaError(.fileNoSuchFile) }
            sync.acknowledgeLibraryInsight(record)
            return record
        }

        @MainActor
        func uploads(among ids: [String]) -> [String] { sync.libraryInsightSyncPlan().uploads.filter(ids.contains) }
    }

    private func makeDevice() async throws -> SyncedDevice {
        let directory = try Self.makeIsolatedStorageDirectory()
        let suite = "library-insight-sync-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let sync = CloudKitSyncService(
            library: library,
            sourcesStore: SourcesStore(storageDirectoryURL: directory),
            radioStationsStore: RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json")),
            scraperSettingsStore: ScraperSettingsStore(defaults: defaults)
        )
        sync.libraryInsightSync = LibraryInsightSyncState(
            ledger: LibraryInsightSyncLedger(), ledgerURL: directory.appendingPathComponent("insight-ledger.json")
        )
        return SyncedDevice(library: library, sync: sync)
    }

    private func synced(
        _ id: String, _ summary: String, at offset: TimeInterval, edited: Bool = true, deleted: Bool = false
    ) -> LibraryInsightRecord {
        LibraryInsightRecord(
            id: id, kind: .album, albumTitle: "First Sample", artistName: "Tameshi", summary: summary, tags: [],
            isUserEdited: edited, updatedAt: t0.addingTimeInterval(offset), deletedAt: deleted ? t0.addingTimeInterval(offset) : nil
        )
    }

    func testHandwrittenIntrosTravelAsTheirOwnCloudRecords() async throws {
        let id = "album-\(UUID().uuidString.lowercased())"
        let (first, second) = (try await makeDevice(), try await makeDevice())
        first.library.saveLibraryInsightRecord(synced(id, "Written here", at: 10.5))
        XCTAssertEqual(first.uploads(among: [id]), [id])

        let record = try first.upload(id)
        XCTAssertEqual(record.recordType, CloudKitSyncService.RecordType.libraryReview)
        XCTAssertEqual(record.recordID.zoneID, CloudKitSyncService.zoneID)
        XCTAssertTrue(first.uploads(among: [id]).isEmpty, "a confirmed upload is no longer owed")
        await second.sync.receiveFetchedRecordsForTesting([record])
        XCTAssertEqual(second.library.libraryInsightRecord(id: id)?.summary, "Written here")
        XCTAssertTrue(second.uploads(among: [id]).isEmpty, "what arrived is not sent back")

        // 另一台删掉,这边也没了;旧的再送来也不回来。
        second.library.saveLibraryInsightRecord(synced(id, "", at: 20, deleted: true))
        XCTAssertEqual(second.uploads(among: [id]), [id])
        await first.sync.receiveFetchedRecordsForTesting([try second.upload(id)])
        XCTAssertNil(first.library.libraryInsightRecord(id: id))
        await first.sync.receiveFetchedRecordsForTesting([record])
        XCTAssertNil(first.library.libraryInsightRecord(id: id))
        XCTAssertEqual(first.uploads(among: [id]), [id], "the deletion goes back up over the stale copy")
    }

    func testUnseenAutomaticTextYieldsAndAutomaticTextAloneIsNotUploaded() async throws {
        let id = "album-\(UUID().uuidString.lowercased())"
        let (tv, phone) = (try await makeDevice(), try await makeDevice())
        phone.library.saveLibraryInsightRecord(synced(id, "Generated later", at: 900, edited: false))
        XCTAssertTrue(phone.uploads(among: [id]).isEmpty)
        tv.library.saveLibraryInsightRecord(synced(id, "Written on the TV", at: 10))
        await phone.sync.receiveFetchedRecordsForTesting([try tv.upload(id)])
        XCTAssertEqual(phone.library.libraryInsightRecord(id: id)?.summary, "Written on the TV")
        XCTAssertEqual(phone.uploads(among: [id]), [id])
        await tv.sync.receiveFetchedRecordsForTesting([try phone.upload(id)])
        XCTAssertEqual(tv.library.libraryInsightRecord(id: id)?.summary, "Written on the TV")
        XCTAssertTrue(tv.uploads(among: [id]).isEmpty)
    }

    func testAMissingLibraryIsRefilledFromICloudAndALostRecordIsSentAgain() async throws {
        let id = "album-\(UUID().uuidString.lowercased())"
        let (first, emptied) = (try await makeDevice(), try await makeDevice())
        first.library.saveLibraryInsightRecord(synced(id, "Still in iCloud", at: 10))
        let record = try first.upload(id)
        // 账本还在、曲库空了:去取,不传也不删。
        emptied.sync.libraryInsightLedger.note(synced(id, "Still in iCloud", at: 10))
        XCTAssertTrue(emptied.sync.libraryInsightSyncPlan().fetches.contains(id))
        XCTAssertTrue(emptied.uploads(among: [id]).isEmpty)
        emptied.sync.applyFetchedLibraryInsights([record.recordID: .success(record)])
        XCTAssertEqual(emptied.library.libraryInsightRecord(id: id)?.summary, "Still in iCloud")
        XCTAssertFalse(emptied.sync.libraryInsightSyncPlan().fetches.contains(id))

        emptied.sync.applyFetchedLibraryInsights([record.recordID: .failure(CKError(.networkUnavailable))])
        XCTAssertTrue(emptied.uploads(among: [id]).isEmpty)
        emptied.sync.applyFetchedLibraryInsights([record.recordID: .failure(CKError(.unknownItem))])
        XCTAssertEqual(emptied.uploads(among: [id]), [id])
    }

    func testIntrosFollowThePlaylistSyncSwitchAndAccountChanges() async throws {
        let id = "album-\(UUID().uuidString.lowercased())"
        let (sender, receiver) = (try await makeDevice(), try await makeDevice())
        sender.library.saveLibraryInsightRecord(synced(id, "Written here", at: 10))
        let record = try sender.upload(id)

        let key = CloudSyncChannel.playlists.defaultsKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(false, forKey: key)
        await receiver.sync.receiveFetchedRecordsForTesting([record])
        XCTAssertNil(receiver.library.libraryInsightRecord(id: id))
        UserDefaults.standard.set(true, forKey: key)
        XCTAssertTrue(receiver.sync.libraryInsightSyncPlan().fetches.contains(id), "skipped while off, still known to be there")

        // 换账号:上一个账号确认过的不算数。
        sender.sync.clearSystemFieldsCache()
        XCTAssertEqual(sender.uploads(among: [id]), [id])
    }

    func testRatingsStillUseTheirOwnPayloadInTheSharedRecordType() async throws {
        let (first, second) = (try await makeDevice(), try await makeDevice())
        let album = UUID().uuidString.lowercased()
        first.library.updateLibraryReview(for: .album(album), rating: 4, comment: "Good")
        let storageKey = try XCTUnwrap(first.library.libraryReviewStorageKeysForSync.first { $0.contains(album) })
        let outcome = first.sync.recordBuildOutcomeForTesting(
            recordType: CloudKitSyncService.RecordType.libraryReview,
            localID: CloudRecordNameEncoding.recordName(for: storageKey)
        )
        guard case .built(let record) = outcome else { return XCTFail("The rating record was not built") }
        await second.sync.receiveFetchedRecordsForTesting([record])
        XCTAssertEqual(second.library.libraryReviewForSync(storageKey: storageKey)?.rating, 4)
        XCTAssertNil(second.sync.decodedLibraryInsight(record))
    }

    func testArtistIntroImportWaitsForAsyncSongsInsteadOfLockingEmptyAttempt() async throws {
        LibraryInsightWriteback.resetImportAttemptsForTesting()
        defer { LibraryInsightWriteback.resetImportAttemptsForTesting() }

        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))

        let subsonicSource = MusicSource(id: "navidrome-1", name: "Navidrome", type: .navidrome, host: "music.invalid")
        sourcesStore.add(subsonicSource)
        let connector = StubInsightConnector(
            sourceID: subsonicSource.id,
            subsonicBiography: "<p>试野歌，创作歌手。</p><a href=\"https://www.last.fm\">Read more on Last.fm</a>"
        )
        let sourceManager = SourceManager(
            sourcesProvider: { [subsonicSource] },
            connectorFactory: { _ in connector }
        )

        let subject = LibraryInsightSubject.artist(name: "試野うた", genres: [], albums: [], tracks: [])
        let store = LibraryInsightStore.shared
        let emptyKey = LibraryInsightWriteback.importTaskKey(for: subject, store: store, songs: [])

        // First render before CatalogGroupSongs finishes loading off-main: songs is empty.
        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: [],
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            persistAfter: 5
        )
        XCTAssertNil(store.record(for: subject, in: library))
        let earlyReads = await connector.subsonicReadCount
        XCTAssertEqual(earlyReads, 0)

        // Off-main song read completes and delivers the artist's tracks.
        let song = Song(
            id: "song-shino-1",
            title: "First Sample",
            artistName: "試野うた",
            duration: 257,
            fileFormat: .flac,
            filePath: "subsonic://track-1",
            sourceID: subsonicSource.id
        )
        let loadedKey = LibraryInsightWriteback.importTaskKey(for: subject, store: store, songs: [song])
        XCTAssertNotEqual(emptyKey, loadedKey, "Task identity must advance once async songs arrive")

        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: [song],
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            persistAfter: 5
        )

        let imported = try XCTUnwrap(store.record(for: subject, in: library))
        XCTAssertEqual(imported.summary, "试野歌，创作歌手。")
        XCTAssertEqual(imported.importedFrom, "Navidrome")
        let finalReads = await connector.subsonicReadCount
        XCTAssertEqual(finalReads, 1)
    }

    func testCancelledArtistIntroImportRollsBackAttemptAndSucceedsOnReentry() async throws {
        LibraryInsightWriteback.resetImportAttemptsForTesting()
        defer { LibraryInsightWriteback.resetImportAttemptsForTesting() }

        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))

        let source = MusicSource(id: "jellyfin-1", name: "Jellyfin", type: .jellyfin, host: "jf.invalid")
        sourcesStore.add(source)
        let connector = StubInsightConnector(
            sourceID: source.id,
            mediaServerOverview: "日本摇滚乐队。",
            blocksFirstReadUntilCancelled: true
        )
        let sourceManager = SourceManager(
            sourcesProvider: { [source] },
            connectorFactory: { _ in connector }
        )
        let subject = LibraryInsightSubject.artist(name: "テストラ", genres: [], albums: [], tracks: [])
        let song = Song(
            id: "song-testora-1",
            title: "試し島",
            artistName: "テストラ",
            duration: 305,
            fileFormat: .flac,
            filePath: "jellyfin://item-1",
            sourceID: source.id
        )

        let firstTask = Task { @MainActor in
            await LibraryInsightWriteback.importIfAvailable(
                subject: subject,
                songs: [song],
                library: library,
                sourceManager: sourceManager,
                sourcesStore: sourcesStore,
                persistAfter: 5
            )
        }
        await connector.waitForBlockedRead()
        firstTask.cancel()
        await firstTask.value
        XCTAssertNil(LibraryInsightStore.shared.record(for: subject, in: library))

        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: [song],
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            persistAfter: 5
        )
        XCTAssertEqual(LibraryInsightStore.shared.record(for: subject, in: library)?.summary, "日本摇滚乐队。")
    }

    func testArtistIntroImportChecksLaterSourceAfterFirstSourceHasNoBiography() async throws {
        LibraryInsightWriteback.resetImportAttemptsForTesting()
        defer { LibraryInsightWriteback.resetImportAttemptsForTesting() }

        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))

        let emptySource = MusicSource(id: "a-empty-navidrome", name: "EmptyNavidrome", type: .navidrome, host: "a.invalid")
        let richSource = MusicSource(id: "b-rich-navidrome", name: "RichNavidrome", type: .navidrome, host: "b.invalid")
        sourcesStore.add(emptySource)
        sourcesStore.add(richSource)

        let emptyConnector = StubInsightConnector(sourceID: emptySource.id, subsonicBiography: nil)
        let richConnector = StubInsightConnector(sourceID: richSource.id, subsonicBiography: "来自第二个音乐源的歌手简介。")
        let sourceManager = SourceManager(
            sourcesProvider: { [emptySource, richSource] },
            connectorFactory: { $0.id == emptySource.id ? emptyConnector : richConnector }
        )

        let subject = LibraryInsightSubject.artist(name: "試野ゆき", genres: [], albums: [], tracks: [])
        let firstSong = Song(
            id: "song-yuki-1",
            title: "紙船サンプル",
            artistName: "試野ゆき",
            duration: 235,
            fileFormat: .flac,
            filePath: "subsonic://a-1",
            sourceID: emptySource.id
        )
        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: [firstSong],
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            persistAfter: 5
        )
        XCTAssertNil(LibraryInsightStore.shared.record(for: subject, in: library))

        let secondSong = Song(
            id: "song-yuki-2",
            title: "ためし",
            artistName: "試野ゆき",
            duration: 328,
            fileFormat: .flac,
            filePath: "subsonic://b-1",
            sourceID: richSource.id
        )
        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: [firstSong, secondSong],
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            persistAfter: 5
        )
        XCTAssertEqual(LibraryInsightStore.shared.record(for: subject, in: library)?.summary, "来自第二个音乐源的歌手简介。")
        let emptyReads = await emptyConnector.subsonicReadCount
        let richReads = await richConnector.subsonicReadCount
        XCTAssertEqual(emptyReads, 1, "Already-checked source must not be polled again")
        XCTAssertEqual(richReads, 1)
    }

    func testDualRouteServerConnectorsRetainInsightCapabilities() {
        let dualEndpoints = SourceConnectionConfiguration(
            localEndpoint: .init(host: "lan.invalid", port: 8096, useSsl: false),
            publicEndpoint: .init(host: "wan.invalid", port: 443, useSsl: true)
        )
        for type in [MusicSourceType.jellyfin, .emby, .plex] {
            var source = MusicSource(id: "dual-\(type.rawValue)", name: "Dual \(type.rawValue)", type: type)
            source.connectionConfiguration = dualEndpoints
            let snapshot = source
            let stub = StubInsightConnector(sourceID: source.id, mediaServerOverview: "Overview")
            let manager = SourceManager(sourcesProvider: { [snapshot] }, connectorFactory: { _ in stub })
            let routed = manager.connector(for: source)
            XCTAssertFalse(routed is StubInsightConnector)
            XCTAssertTrue(routed is any LibraryInsightServerConnector, "\(type) dual-route wrapper dropped LibraryInsightServerConnector")
        }
        for type in [MusicSourceType.navidrome, .subsonic, .airsonic, .gonic, .zspace] {
            var source = MusicSource(id: "dual-\(type.rawValue)", name: "Dual \(type.rawValue)", type: type)
            source.connectionConfiguration = dualEndpoints
            let snapshot = source
            let stub = StubInsightConnector(sourceID: source.id, subsonicBiography: "Bio")
            let manager = SourceManager(sourcesProvider: { [snapshot] }, connectorFactory: { _ in stub })
            let routed = manager.connector(for: source)
            XCTAssertFalse(routed is StubInsightConnector)
            XCTAssertTrue(routed is any ServerInsightReadingConnector, "\(type) dual-route wrapper dropped ServerInsightReadingConnector")
        }
    }

    func testAlbumInsightImportsAfterDeferredTrackLoad() async throws {
        LibraryInsightWriteback.resetImportAttemptsForTesting()
        defer { LibraryInsightWriteback.resetImportAttemptsForTesting() }

        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let source = MusicSource(id: "jellyfin-album-1", name: "Home Jellyfin", type: .jellyfin, host: "jf.invalid")
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        sourcesStore.add(source)

        let connector = StubInsightConnector(
            sourceID: source.id,
            mediaServerOverview: "Tameshi Uta's debut studio album released in 1999."
        )
        let sourceManager = SourceManager(
            sourcesProvider: { [source] },
            connectorFactory: { _ in connector }
        )

        let subject = LibraryInsightBatchItem.album(
            Album(id: "album-first-sample", title: "First Sample", artistName: "Tameshi")
        ).subject
        let track = Song(
            id: "jf-album-track-1",
            title: "Second Sample",
            albumTitle: "First Sample",
            artistName: "Tameshi",
            albumArtistName: "Tameshi",
            duration: 312,
            fileFormat: .flac,
            filePath: "item-album-track-1",
            sourceID: source.id
        )

        let emptyKey = LibraryInsightWriteback.importTaskKey(for: subject, store: .shared, songs: [])
        let loadedKey = LibraryInsightWriteback.importTaskKey(for: subject, store: .shared, songs: [track])
        XCTAssertNotEqual(emptyKey, loadedKey)

        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: [],
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            persistAfter: 0
        )
        let earlyReads = await connector.mediaServerReadCount
        XCTAssertEqual(earlyReads, 0)

        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: [track],
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            persistAfter: 0
        )

        let recordID = LibraryInsightStore.shared.recordID(for: subject)
        XCTAssertEqual(
            library.storedLibraryInsightRecord(id: recordID)?.summary,
            "Tameshi Uta's debut studio album released in 1999."
        )
        await library.catalogHost?.mirror.stop()
    }

    func testNowPlayingResolvedSongLinksRecoversAlbumAndArtistAfterColdStartMiss() async throws {
        let directory = try Self.makeIsolatedStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(storageDirectory: directory)
        let playingSong = Song(
            id: "restored-song-1",
            title: "First Sample",
            albumTitle: "First Sample",
            artistName: "Tameshi",
            albumArtistName: "Tameshi",
            duration: 257,
            fileFormat: .flac,
            filePath: "/music/first-sample.flac",
            sourceID: "local-1"
        )

        let recorder = ResolvedLinksRecorder()
        let hosting = UIHostingController(
            rootView: ResolvedLinksProbeView(song: playingSong, library: library, recorder: recorder)
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        window.rootViewController = hosting
        window.isHidden = false
        hosting.view.layoutIfNeeded()
        addTeardownBlock {
            window.isHidden = true
            window.rootViewController = nil
        }

        // 冷启动首帧曲库尚未收录该曲目（或目录尚未完成准备）时挂载播放页，随后入库发布专辑与艺人。
        try await Task.sleep(for: .milliseconds(80))
        library.addSongs([playingSong], affectedSourceIDs: [playingSong.sourceID])

        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if recorder.links.album != nil, !recorder.links.artists.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(recorder.links.album?.title, "First Sample")
        XCTAssertEqual(recorder.links.artists.map(\.name), ["Tameshi"])
        await library.catalogHost?.mirror.stop()
    }
}

@MainActor
private final class ResolvedLinksRecorder {
    var links = NowPlayingResolvedSongLinks()
}

private struct ResolvedLinksProbeView: View {
    let song: Song?
    let library: MusicLibrary
    let recorder: ResolvedLinksRecorder
    @State private var links = NowPlayingResolvedSongLinks()

    var body: some View {
        Color.clear
            .nowPlayingResolvedSongLinks($links, song: song, in: library)
            .onChange(of: links, initial: true) { _, updated in
                recorder.links = updated
            }
    }
}

private actor StubInsightConnector: MusicSourceConnector, ServerInsightReadingConnector, LibraryInsightServerConnector {
    let sourceID: String
    private let subsonicBiography: String?
    private let mediaServerOverview: String?
    private var blocksFirstReadUntilCancelled: Bool
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var didEnterBlockedRead = false
    private(set) var subsonicReadCount = 0
    private(set) var mediaServerReadCount = 0

    init(
        sourceID: String,
        subsonicBiography: String? = nil,
        mediaServerOverview: String? = nil,
        blocksFirstReadUntilCancelled: Bool = false
    ) {
        self.sourceID = sourceID
        self.subsonicBiography = subsonicBiography
        self.mediaServerOverview = mediaServerOverview
        self.blocksFirstReadUntilCancelled = blocksFirstReadUntilCancelled
    }

    func waitForBlockedRead() async {
        if didEnterBlockedRead { return }
        await withCheckedContinuation { blockedWaiters.append($0) }
    }

    func serverInsightOverview(
        _ kind: LibraryInsightKind,
        subjectName: String,
        for song: Song
    ) async throws -> String? {
        subsonicReadCount += 1
        return subsonicBiography
    }

    func collectionOverview(_ collection: LibraryInsightKind, for song: Song) async throws -> String? {
        mediaServerReadCount += 1
        if blocksFirstReadUntilCancelled {
            blocksFirstReadUntilCancelled = false
            didEnterBlockedRead = true
            blockedWaiters.forEach { $0.resume() }
            blockedWaiters.removeAll()
            try await Task.sleep(for: .seconds(10))
        }
        return mediaServerOverview
    }

    func writeCollectionOverview(
        _ summary: String,
        tags: [String],
        collection: LibraryInsightKind,
        for song: Song
    ) async throws {}

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { URL(fileURLWithPath: path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
