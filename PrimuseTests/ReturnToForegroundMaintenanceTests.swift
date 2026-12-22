import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// DL5:后台挂起之后回到前台时的例行维护计时 —— 等认领的云端身份从曲库目录重试,搜索索引欠着的准备在挂起恢复宽限期内等待并随场景切换取消。
@MainActor
final class ReturnToForegroundMaintenanceTests: LibraryReleasedTwinTestCase {
    override func setUp() async throws {
        try await super.setUp()
        MusicLibrary.launchMaintenanceEventsForTesting = []
    }

    override func tearDown() async throws {
        MusicLibrary.launchMaintenanceEventsForTesting = nil
        MusicLibrary.catalogIdentityResolutionUnavailableForTesting = false
        MusicLibrary.BackgroundMaintenanceTimer.delayForTesting = nil
        MusicLibrary.BackgroundMaintenanceTimer.firedAfterSuspensionForTesting = nil
        try await super.tearDown()
    }

    // MARK: Fixture

    private struct Identities {
        let history: [SongIdentity]
        let playlist: [SongIdentity]
        let arriving: [Song]
    }

    private static let playlistID = "dl5-remote-playlist"

    private func remoteIdentities(_ songs: [Song], prefix: String) -> Identities {
        func identity(_ id: String, _ title: String, _ artist: String?, _ duration: Double, path: String) -> SongIdentity {
            SongIdentity(songID: id, title: title, artistName: artist, duration: duration, cloudAccountID: nil, filePath: path)
        }
        let present = identity(songs[0].id, songs[0].title, songs[0].artistName, songs[0].duration, path: songs[0].filePath)
        let presentInPlaylist = identity(songs[1].id, songs[1].title, songs[1].artistName, songs[1].duration,
                                         path: songs[1].filePath)
        let arrivingByID = identity("\(prefix)-arrive-1", "Arrive One", "Ada", 201, path: "/Music/Ada/Arrivals/1.flac")
        let arrivingByTitle = identity("remote-arrive-2", "Arrive Two", "Ada", 202.4, path: "/Elsewhere/arrive-2.flac")
        let nowhere = identity("remote-none", "Nowhere", nil, 10, path: "/Elsewhere/none.flac")
        func song(_ id: String, _ title: String, _ duration: Double, _ track: Int) -> Song {
            Song(id: id, title: title, albumTitle: "Arrivals", artistName: "Ada", albumArtistName: "Ada", trackNumber: track,
                 discNumber: 1, duration: duration, fileFormat: .flac, filePath: "/Music/Ada/Arrivals/\(track).flac",
                 sourceID: Self.sourceA, genre: "Pop", year: 2002)
        }
        return Identities(
            history: [present, arrivingByID, arrivingByTitle, nowhere],
            playlist: [presentInPlaylist, arrivingByTitle, nowhere, arrivingByID],
            arriving: [song("\(prefix)-arrive-1", "Arrive One", 201, 1), song("\(prefix)-arrive-2", "Arrive Two", 202, 2)]
        )
    }

    private func pendingIdentityFixture(_ name: String, arrive: Bool) async throws -> (directory: URL, identities: Identities) {
        let songs = Self.fixture(prefix: name)
        let identities = remoteIdentities(songs, prefix: name)
        let (library, storage) = try makeLaunchedTwin(name, songs: songs)
        library.applyRemotePlaybackHistory(songIDs: identities.history.map(\.songID), identities: identities.history)
        library.applyRemotePlaylist(
            Playlist(id: Self.playlistID, name: "From another device"),
            songIDs: identities.playlist.map(\.songID), identities: identities.playlist
        )
        XCTAssertEqual(library.recentPlaybackSongIDsForSync, [songs[0].id], "\(name): the present one resolves at once")
        XCTAssertEqual(library.rawSongIDs(forPlaylist: Self.playlistID).first, songs[1].id, name)
        if arrive { library.addSongs(identities.arriving, affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false) }
        library.suspendPendingIdentityResolution()
        XCTAssertEqual(library.pendingHistoryIdentitiesForTesting.count, 3, "\(name): three history identities wait")
        XCTAssertEqual(library.recentPlaybackSongIDsForSync, [songs[0].id], name)
        library.markPortableSnapshotDirtyForTesting()
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        return (storage, identities)
    }

    private struct Outcome: Equatable {
        var members: [String]
        var pending: [String]
        var history: [String]
        var historyPending: [String]
    }

    private func outcome(_ library: MusicLibrary) -> Outcome {
        Outcome(
            members: library.rawSongIDs(forPlaylist: Self.playlistID),
            pending: library.pendingSongIdentities(forPlaylist: Self.playlistID).map(\.songID),
            history: library.recentPlaybackSongIDsForSync,
            historyPending: library.pendingHistoryIdentitiesForTesting.map(\.songID)
        )
    }

    private func catalogLaunch(_ directory: URL, _ name: String) async throws -> MusicLibrary {
        let library = await launch(try copyOfDirectory(directory, name), unloaded: true)
        try await waitUntilUsable(library)
        for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel || library.readableCatalogReader == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(library.appliesSmallStateWithoutTheModel, name)
        library.suspendPendingIdentityResolution()
        return library
    }

    private func referenceLaunch(_ directory: URL, _ name: String) async throws -> MusicLibrary {
        let library = await launch(try copyOfDirectory(directory, name), unloaded: false)
        library.suspendPendingIdentityResolution()
        XCTAssertTrue(library.isUsable, name)
        return library
    }

    private func events(_ site: MusicLibrary.LaunchMaintenanceSite) -> [String] {
        (MusicLibrary.launchMaintenanceEventsForTesting ?? []).filter { $0.site == site }.map(\.event)
    }

    private func waitFor(_ condition: () -> Bool, seconds: Int = 15) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func searchIndexDefaults(clean: Bool) throws -> (defaults: UserDefaults, suite: String) {
        let suite = "dl5-search-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if clean {
            defaults.set(true, forKey: "primuse.librarySearchIndex.reportedPathsPrepared.v1")
            defaults.set(false, forKey: "primuse.librarySearchIndex.preparationPending.v1")
            defaults.set(7, forKey: "primuse.librarySearchIndex.preparationGeneration.v1")
            defaults.set(7, forKey: "primuse.librarySearchIndex.completedPreparationGeneration.v1")
        }
        XCTAssertEqual(LibrarySearchIndex.hasPendingPreparation(defaults: defaults), !clean)
        return (defaults, suite)
    }

    // MARK: The device sequence

    func testSessionReturnsToTheForegroundAndRetriesIdentitiesFromCatalogWhenNothingChanged() async throws {
        let plain = try await launchFixture("dl5-plain", songs: Self.fixture(prefix: "dl5-plain"))
        let (directory, _) = try await pendingIdentityFixture("dl5-idle", arrive: false)
        let empty = try await catalogLaunch(plain.directory, "dl5-plain-never")
        let candidate = try await catalogLaunch(directory, "dl5-idle-never")
        let reference = try await referenceLaunch(directory, "dl5-idle-loaded")
        XCTAssertFalse(empty.hasPendingIdentityResolution)
        XCTAssertTrue(candidate.hasPendingIdentityResolution, "the small state carried the waiting identities")
        let before = outcome(candidate)
        XCTAssertEqual(before, outcome(reference), "the same launch state")

        MusicLibrary.BackgroundMaintenanceTimer.delayForTesting = .milliseconds(200)
        MusicLibrary.BackgroundMaintenanceTimer.firedAfterSuspensionForTesting = true
        for library in [empty, candidate] { library.resumePendingIdentityResolution() }

        let late = MusicLibrary.BackgroundMaintenanceTimer(delay: .seconds(3), armedAt: ContinuousClock.now - .seconds(150))
        let preparation = Task { await candidate.prepareSearchIndexIfNeeded(timer: late) }
        try await Task.sleep(for: .milliseconds(300))
        preparation.cancel()
        await preparation.value

        try await waitFor { self.events(.pendingIdentities).contains("without the song model") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(events(.pendingIdentities).contains("without the song model"))
        XCTAssertEqual(outcome(candidate), before, "nothing new resolves; nothing is dropped")
        XCTAssertEqual(candidate.pendingHistoryIdentitiesForTesting.map(\.songID),
                       ["dl5-idle-arrive-1", "remote-arrive-2", "remote-none"])
    }

    /// 后台每次唤醒都会重试一次:上一次读遍目录一个也没认领到、身份和目录都没变时,这一次不再整库读。
    func testRetryAfterAMissSkipsTheCatalogReadWhileNothingChanged() async throws {
        let (directory, _) = try await pendingIdentityFixture("dl5-repeat", arrive: false)
        let candidate = try await catalogLaunch(directory, "dl5-repeat-never")
        let before = outcome(candidate)
        MusicLibrary.BackgroundMaintenanceTimer.delayForTesting = .milliseconds(200)

        candidate.resumePendingIdentityResolution()
        try await waitFor { self.events(.pendingIdentities).contains("without the song model") }
        XCTAssertNotNil(candidate.pendingIdentityCatalogMiss, "a read that found none is remembered")

        candidate.resumePendingIdentityResolution()
        try await waitFor { self.events(.pendingIdentities).contains("skipped") }
        let events = events(.pendingIdentities)
        XCTAssertEqual(events.filter { $0 == "without the song model" }.count, 1, "the second retry does not read again")
        XCTAssertEqual(events.last, "skipped", "\(events)")
        XCTAssertEqual(outcome(candidate), before, "skipping drops nothing")
        XCTAssertEqual(candidate.pendingHistoryIdentitiesForTesting.count, 3)
    }

    // MARK: Real work

    func testUnrelatedScanBatchesBackOffButTheExactIDBypassesTheWait() async throws {
        let (directory, identities) = try await pendingIdentityFixture("dl5-burst", arrive: false)
        let library = try await catalogLaunch(directory, "dl5-burst-catalog")
        defer { library.suspendPendingIdentityResolution() }
        let original = outcome(library)
        library.schedulePendingIdentityFlush(after: .zero)
        try await waitFor { library.pendingIdentityCatalogMiss != nil }
        let deadline = try XCTUnwrap(library.pendingIdentityCatalogMiss?.retryAt)
        for i in 0..<2 {
            let unrelated = Song(id: "unrelated-\(i)", title: "Unrelated \(i)", fileFormat: .flac,
                                 filePath: "/else/\(i).flac", sourceID: Self.sourceA)
            library.addSongs([unrelated], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
            await library.waitForPendingIndex()
            await library.waitForCatalogMirror()
            MusicLibrary.launchMaintenanceEventsForTesting = []
            library.schedulePendingIdentityFlush(after: .zero)
            try await waitFor { self.events(.pendingIdentities).contains("waiting") }
            XCTAssertTrue(events(.pendingIdentities).contains("waiting"))
            XCTAssertFalse(events(.pendingIdentities).contains("without the song model"))
            XCTAssertEqual(library.pendingIdentityCatalogMiss?.retryAt, deadline, "a later batch cannot postpone the retry")
            XCTAssertEqual(outcome(library), original)
        }
        let arriving = identities.arriving[0]
        library.addSongs([arriving], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        library.schedulePendingIdentityFlush(after: .zero)
        try await waitFor { library.recentPlaybackSongIDsForSync.first == arriving.id }
        XCTAssertEqual(library.pendingHistoryIdentitiesForTesting.count, 2)
        XCTAssertTrue(library.rawSongIDs(forPlaylist: Self.playlistID).contains(arriving.id))
        XCTAssertNil(library.pendingIdentityCatalogMiss)
    }

    func testLastScanBatchStillRetriesTitleMatchWithoutAnotherCatalogChange() async throws {
        let (directory, identities) = try await pendingIdentityFixture("dl5-trailing", arrive: false)
        let library = try await catalogLaunch(directory, "dl5-trailing-catalog")
        defer { library.suspendPendingIdentityResolution() }
        library.schedulePendingIdentityFlush(after: .zero)
        try await waitFor { library.pendingIdentityCatalogMiss != nil }
        let miss = try XCTUnwrap(library.pendingIdentityCatalogMiss)
        let arriving = identities.arriving[1]
        library.addSongs([arriving], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        library.pendingIdentityCatalogMiss = .init(identities: miss.identities, exactIDOnly: miss.exactIDOnly,
            catalog: miss.catalog, attempts: miss.attempts, retryAt: .now + .seconds(1))
        MusicLibrary.launchMaintenanceEventsForTesting = []
        library.schedulePendingIdentityFlush(after: .zero)
        try await waitFor { library.recentPlaybackSongIDsForSync.first == arriving.id }
        XCTAssertTrue(events(.pendingIdentities).contains("waiting"))
        XCTAssertEqual(events(.pendingIdentities).filter { $0 == "without the song model" }.count, 1)
        XCTAssertEqual(library.pendingHistoryIdentitiesForTesting.count, 2)
        XCTAssertTrue(library.rawSongIDs(forPlaylist: Self.playlistID).contains(arriving.id))
        XCTAssertFalse(library.rawSongIDs(forPlaylist: Self.playlistID).contains("remote-arrive-2"))
    }

    func testIdentitiesThatNowResolveAreResolvedFromTheCatalogAndPersistAcrossRelaunch() async throws {
        let (directory, identities) = try await pendingIdentityFixture("dl5-arrive", arrive: true)
        let candidate = try await catalogLaunch(directory, "dl5-arrive-never")
        let reference = try await referenceLaunch(directory, "dl5-arrive-loaded")
        XCTAssertEqual(outcome(candidate), outcome(reference), "the same launch state")
        XCTAssertEqual(candidate.pendingHistoryIdentitiesForTesting.count, 3, "the identities still wait at launch")

        MusicLibrary.BackgroundMaintenanceTimer.delayForTesting = .milliseconds(200)
        MusicLibrary.BackgroundMaintenanceTimer.firedAfterSuspensionForTesting = true
        candidate.resumePendingIdentityResolution()
        reference.resumePendingIdentityResolution()
        try await waitFor { candidate.pendingHistoryIdentitiesForTesting.count == 1 }
        try await waitFor { reference.pendingHistoryIdentitiesForTesting.count == 1 }

        let expected = outcome(reference)
        XCTAssertEqual(expected.historyPending, ["remote-none"])
        XCTAssertEqual(expected.pending, ["remote-none"])
        XCTAssertEqual(Array(expected.history.prefix(2)), identities.arriving.map(\.id), "promoted into the history")
        XCTAssertEqual(expected.members.count, 4, "the slots are kept")
        XCTAssertEqual(Array(expected.members.prefix(2)), ["dl5-arrive-blue-2", identities.arriving[1].id])
        XCTAssertEqual(outcome(candidate), expected, "resolved from the catalog: the same members, pending and history")

        guard case .success = await candidate.persistNowAndWait(materializePortableSnapshot: true) else {
            return XCTFail("the small state persists")
        }
        await candidate.waitForCatalogMirror()
        await candidate.stopCatalogMirror()
        let again = try await catalogLaunch(self.directory.appendingPathComponent("dl5-arrive-never"), "dl5-arrive-relaunch")
        XCTAssertEqual(outcome(again), expected, "the resolved state survives a relaunch")
    }

    func testWhenTheCatalogCannotAnswerIdentitiesDeferWithoutDroppingAndResolveOnceAvailable() async throws {
        let (directory, _) = try await pendingIdentityFixture("dl5-cannot", arrive: true)
        let candidate = try await catalogLaunch(directory, "dl5-cannot-never")
        let reference = try await referenceLaunch(directory, "dl5-cannot-loaded")
        MusicLibrary.catalogIdentityResolutionUnavailableForTesting = true
        MusicLibrary.BackgroundMaintenanceTimer.delayForTesting = .milliseconds(200)
        MusicLibrary.BackgroundMaintenanceTimer.firedAfterSuspensionForTesting = true

        candidate.resumePendingIdentityResolution()
        try await waitFor { self.events(.pendingIdentities).contains("deferred") }
        candidate.suspendPendingIdentityResolution()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(candidate.pendingHistoryIdentitiesForTesting.count, 3, "cannot answer is not none: all still wait")

        MusicLibrary.catalogIdentityResolutionUnavailableForTesting = false
        MusicLibrary.BackgroundMaintenanceTimer.firedAfterSuspensionForTesting = false
        MusicLibrary.launchMaintenanceEventsForTesting = []
        candidate.resumePendingIdentityResolution()
        reference.resumePendingIdentityResolution()
        try await waitFor { candidate.pendingHistoryIdentitiesForTesting.count == 1 }
        try await waitFor { reference.pendingHistoryIdentitiesForTesting.count == 1 }
        XCTAssertEqual(outcome(candidate), outcome(reference))
    }

    func testSearchIndexTimerWaitsOutPostSuspensionGraceAndDropsOnCancellation() async throws {
        let fixture = try await launchFixture("dl5-search", songs: Self.fixture(prefix: "dl5-search"))
        let library = try await catalogLaunch(fixture.directory, "dl5-search-never")
        let owed = try searchIndexDefaults(clean: false)
        defer { owed.defaults.removePersistentDomain(forName: owed.suite) }
        let late = MusicLibrary.BackgroundMaintenanceTimer(delay: .seconds(3), armedAt: ContinuousClock.now - .seconds(150))
        XCTAssertTrue(late.firedAfterSuspension, "150 s late: suspended in between")
        XCTAssertFalse(MusicLibrary.BackgroundMaintenanceTimer(delay: .seconds(3), armedAt: ContinuousClock.now - .seconds(3)).firedAfterSuspension)

        let returning = Task { await library.searchIndexTimerMayProceed(late, defaults: owed.defaults) }
        try await Task.sleep(for: .milliseconds(300))
        returning.cancel()
        let proceeded = await returning.value
        XCTAssertFalse(proceeded)
        XCTAssertEqual(events(.searchIndex), ["waits", "dropped"])
        XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation(defaults: owed.defaults), "still owed")

        MusicLibrary.launchMaintenanceEventsForTesting = []
        let backgroundProceeded = await library.searchIndexTimerMayProceed(late, defaults: owed.defaults)
        XCTAssertTrue(backgroundProceeded)
        XCTAssertEqual(events(.searchIndex), ["waits"])

        MusicLibrary.launchMaintenanceEventsForTesting = []
        let clean = try searchIndexDefaults(clean: true)
        defer { clean.defaults.removePersistentDomain(forName: clean.suite) }
        let cleanProceeded = await library.searchIndexTimerMayProceed(late, defaults: clean.defaults)
        XCTAssertFalse(cleanProceeded)
    }
}
