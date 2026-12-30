import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class ServerListeningStatsServiceTests: XCTestCase {
    func testClearListeningCacheRemovesOnlySnapshotsAndReloadsOnDemand() async throws {
        try await withSnapshotStore { store, directory in
            let source = makeSource()
            let service = ServerListeningStatsService(snapshotStore: store) { _ in
                self.makePayload(account: "a", playCount: 3)
            }
            await service.activate(source: source)
            await service.refresh(source: source)
            let payload = await service.musicPayload(for: source)
            XCTAssertNotNil(payload)
            let history = directory.appendingPathComponent(ListeningLedger.filename)
            let original = Data("untouched".utf8)
            try original.write(to: history)
            let expected = try [ServerListeningStatsSnapshotStore.fileName, ServerListeningStatsSnapshotStore.backupFileName]
                .reduce(0) { $0 + (try Data(contentsOf: directory.appendingPathComponent($1))).count }
            let bytes = try await service.cacheBytes()
            XCTAssertEqual(bytes, Int64(expected))
            try await service.clearCache()
            try await service.clearCache()
            let remaining = try await service.cacheBytes()
            let reloaded = await service.loadCachedIfNeeded(for: source)
            XCTAssertEqual(remaining, 0)
            XCTAssertNil(reloaded.snapshot)
            XCTAssertNil(service.snapshot)
            XCTAssertEqual(try Data(contentsOf: history), original)
            await service.ensureLoaded(for: source)
            XCTAssertEqual(service.state(for: source).snapshot?.payload.tracks.first?.playCount, 3)
        }
    }

    func testClearedCacheIsNotRestoredByAnInFlightFetch() async throws {
        try await withSnapshotStore { store, _ in
            let source = makeSource()
            let probe = FetchProbe()
            let service = ServerListeningStatsService(snapshotStore: store) { _ in
                probe.started = true
                try? await Task.sleep(for: .seconds(30))
                return self.makePayload(account: "late")
            }
            let fetch = Task { await service.refreshSourceSnapshot(source) }
            while !probe.started { await Task.yield() }
            try await service.clearCache()
            await fetch.value
            let bytes = try await service.cacheBytes()
            XCTAssertEqual(bytes, 0)
            XCTAssertEqual(service.state(for: source), .init())
        }
    }

    func testLegacyCacheWithoutContentMetadataRequiresRefresh() async throws {
        try await withSnapshotStore { store, directoryURL in
            let source = makeSource()
            try await store.save(makeSnapshot(source: source, account: "account", fetchedAt: Date()))
            let url = directoryURL.appendingPathComponent(ServerListeningStatsSnapshotStore.fileName)
            var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            legacy["version"] = 1
            try JSONSerialization.data(withJSONObject: legacy).write(to: url)
            let loaded = await store.load(for: source)
            XCTAssertNil(loaded, "Old all-media cache must not appear before a classified refresh")
        }
    }

    func testSnapshotStoreSeparatesSourcesAndConfigurations() async throws {
        try await withSnapshotStore { store, _ in
            let first = makeSource(id: "first", username: "alice")
            let second = makeSource(id: "second", username: "alice")
            let firstSnapshot = makeSnapshot(
                source: first,
                account: "account-a",
                fetchedAt: Date(timeIntervalSince1970: 100)
            )

            try await store.save(firstSnapshot)
            let loadedFirst = await store.load(for: first)
            let loadedSecond = await store.load(for: second)
            XCTAssertEqual(loadedFirst?.snapshot, firstSnapshot)
            XCTAssertNil(loadedSecond)

            var edited = first
            edited.username = "bob"
            let loadedEditedBeforeSave = await store.load(for: edited)
            XCTAssertNil(loadedEditedBeforeSave)

            let editedSnapshot = makeSnapshot(
                source: edited,
                account: "account-b",
                fetchedAt: Date(timeIntervalSince1970: 200)
            )
            try await store.save(editedSnapshot)
            let loadedOldConfiguration = await store.load(for: first)
            let loadedEdited = await store.load(for: edited)
            XCTAssertNil(loadedOldConfiguration)
            XCTAssertEqual(loadedEdited?.snapshot, editedSnapshot)
        }
    }

    func testSnapshotStoreRecoversLastTrustedBackup() async throws {
        try await withSnapshotStore { store, directoryURL in
            let source = makeSource()
            let first = makeSnapshot(
                source: source,
                account: "account-a",
                fetchedAt: Date(timeIntervalSince1970: 100)
            )
            let second = makeSnapshot(
                source: source,
                account: "account-a",
                fetchedAt: Date(timeIntervalSince1970: 200)
            )
            try await store.save(first)
            try await store.save(second)

            try Data("not-json".utf8).write(
                to: directoryURL.appendingPathComponent(
                    ServerListeningStatsSnapshotStore.fileName
                )
            )
            let loaded = await store.load(for: source)
            let recovered = try XCTUnwrap(loaded)
            XCTAssertEqual(recovered.snapshot, first)
            XCTAssertTrue(recovered.recoveredFromBackup)
        }
    }

    func testOfflineRefreshKeepsExpiredSnapshotAndMarksItStale() async throws {
        try await withSnapshotStore { store, _ in
            let now = Date(timeIntervalSince1970: 500_000)
            let source = makeSource()
            let cached = makeSnapshot(
                source: source,
                account: "account-a",
                fetchedAt: now.addingTimeInterval(
                    -ServerListeningStatsService.freshnessInterval - 1
                )
            )
            try await store.save(cached)
            let service = ServerListeningStatsService(
                snapshotStore: store,
                now: { now },
                fetchPayload: { _ in throw FixtureError.offline }
            )

            await service.activate(source: source)

            XCTAssertEqual(service.snapshot, cached)
            XCTAssertTrue(service.staleReasons.contains(.expired))
            XCTAssertTrue(service.staleReasons.contains(.refreshFailed))
            XCTAssertNotNil(service.errorMessage)
            XCTAssertFalse(service.isRefreshing)
        }
    }

    func testFutureDatedSnapshotIsMarkedForClockChange() async throws {
        try await withSnapshotStore { store, _ in
            let now = Date(timeIntervalSince1970: 500_000)
            let source = makeSource()
            try await store.save(makeSnapshot(
                source: source,
                account: "account-a",
                fetchedAt: now.addingTimeInterval(
                    ServerListeningStatsService.futureClockTolerance + 1
                )
            ))
            let service = ServerListeningStatsService(
                snapshotStore: store,
                now: { now },
                fetchPayload: { _ in throw FixtureError.offline }
            )

            await service.activate(source: source)

            XCTAssertTrue(service.staleReasons.contains(.clockChanged))
            XCTAssertTrue(service.staleReasons.contains(.refreshFailed))
        }
    }

    func testInitialRefreshFailureDoesNotClaimCachedDataIsShown() async {
        let directoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "primuse-listening-stats-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let service = ServerListeningStatsService(
            snapshotStore: ServerListeningStatsSnapshotStore(directoryURL: directoryURL),
            fetchPayload: { _ in throw FixtureError.offline }
        )

        await service.activate(source: makeSource())

        XCTAssertNil(service.snapshot)
        XCTAssertTrue(service.staleReasons.isEmpty)
        XCTAssertFalse(service.isStale)
        XCTAssertNotNil(service.errorMessage)
    }

    func testSuccessfulRefreshReplacesCachedAccountAndClearsStaleState() async throws {
        try await withSnapshotStore { store, _ in
            let now = Date(timeIntervalSince1970: 500_000)
            let source = makeSource()
            try await store.save(makeSnapshot(
                source: source,
                account: "old-account",
                fetchedAt: now.addingTimeInterval(-100_000)
            ))
            let newPayload = makePayload(account: "new-account", playCount: 9)
            let service = ServerListeningStatsService(
                snapshotStore: store,
                now: { now },
                fetchPayload: { _ in newPayload }
            )

            await service.activate(source: source)

            XCTAssertEqual(service.snapshot?.payload, newPayload)
            XCTAssertEqual(service.snapshot?.fetchedAt, now)
            XCTAssertTrue(service.staleReasons.isEmpty)
            XCTAssertNil(service.errorMessage)
            let stored = await store.load(for: source)
            XCTAssertEqual(stored?.snapshot.payload.accountFingerprint, "new-account")
        }
    }

    func testCancellationDoesNotOverwriteCachedSnapshotOrBecomeFailure() async throws {
        try await withSnapshotStore { store, _ in
            let now = Date(timeIntervalSince1970: 500_000)
            let source = makeSource()
            let cached = makeSnapshot(
                source: source,
                account: "cached-account",
                fetchedAt: now
            )
            try await store.save(cached)
            let probe = FetchProbe()
            let service = ServerListeningStatsService(
                snapshotStore: store,
                now: { now },
                fetchPayload: { _ in
                    probe.started = true
                    try await Task.sleep(for: .seconds(30))
                    return self.makePayload(account: "late-account", playCount: 99)
                }
            )

            let task = Task { await service.activate(source: source) }
            while !probe.started {
                await Task.yield()
            }
            task.cancel()
            await task.value

            XCTAssertEqual(service.snapshot, cached)
            XCTAssertFalse(service.staleReasons.contains(.refreshFailed))
            XCTAssertNil(service.errorMessage)
            XCTAssertFalse(service.isRefreshing)
            let stored = await store.load(for: source)
            XCTAssertEqual(stored?.snapshot.payload.accountFingerprint, "cached-account")
        }
    }

    func testPerSourceLoadingSharesSnapshotsWithoutClobberingAnotherActiveSource() async throws {
        try await withSnapshotStore { store, _ in
            let now = Date(timeIntervalSince1970: 500_000)
            let homeSource = makeSource(id: "navidrome-home", username: "alice")
            let settingsSource = makeSource(id: "plex-settings", username: "bob")
            let homeCached = makeSnapshot(source: homeSource, account: "home-v1", fetchedAt: now)
            try await store.save(homeCached)

            let service = ServerListeningStatsService(
                snapshotStore: store,
                now: { now },
                fetchPayload: { source in
                    self.makePayload(
                        account: source.id == homeSource.id ? "home-v2" : "settings-v1",
                        playCount: source.id == homeSource.id ? 100 : 12
                    )
                }
            )

            // Home loads its cached source while Settings activates a different server source.
            let loadedHome = await service.loadCachedIfNeeded(for: homeSource)
            XCTAssertEqual(loadedHome.snapshot, homeCached)
            XCTAssertFalse(service.shouldRefreshInBackground(for: homeSource))

            await service.activate(source: settingsSource)
            XCTAssertEqual(service.sourceID, settingsSource.id)
            XCTAssertEqual(service.snapshot?.payload.accountFingerprint, "settings-v1")
            // Home's cached snapshot for navidrome-home remains intact and isolated.
            XCTAssertEqual(service.state(for: homeSource).snapshot, homeCached)
            let cachedPayload = await service.musicPayload(for: homeSource)
            XCTAssertEqual(cachedPayload?.tracks.first?.playCount, 3)

            // Manual refresh on Home updates disk + per-source state without hijacking Settings' active sourceID.
            await service.refreshSourceSnapshot(homeSource)
            XCTAssertEqual(service.sourceID, settingsSource.id)
            let refreshedPayload = await service.musicPayload(for: homeSource)
            XCTAssertEqual(refreshedPayload?.tracks.first?.playCount, 100)
        }
    }

    func testHomeShowsLocalRanksBeforeLoadingCachedSourcesTogether() async throws {
        try await withSnapshotStore { store, directory in
            let sources = [makeSource(id: "first"), makeSource(id: "second")]
            let now = Date()
            for (index, source) in sources.enumerated() {
                let track = ServerListeningTrackAggregate(
                    remoteTrackID: source.id, title: source.id, playCount: 5 + index, lastPlayedAt: now.addingTimeInterval(-600),
                    content: .init(songID: source.id, filePath: "/\(source.id).mp3")
                )
                try await store.save(.init(
                    sourceID: source.id, sourceType: source.type,
                    configurationFingerprint: ServerListeningStatsFingerprint.configuration(for: source), fetchedAt: now,
                    payload: .init(accountFingerprint: source.id, temporalDetail: .aggregate, tracks: [track])
                ))
            }
            let service = ServerListeningStatsService(snapshotStore: store, now: { now }) { _ in
                XCTFail("Fresh snapshots must not require a network fetch")
                return nil
            }
            let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent))
            defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
            let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"),
                                           temporaryLedger: true, defaults: defaults)
            let song = Song(id: "local", title: "Local", duration: 180, fileFormat: .mp3, filePath: "/local.mp3", sourceID: "local")
            history.record(song: song, startedAt: now.addingTimeInterval(-300), listenedSec: 180)
            var previews: [[String]] = []
            let board = await HomeListeningMergedRanking.compute(
                sources: sources, stats: service, reader: nil, limit: 10, membership: 1, folders: nil,
                period: .all, category: .songs, calendar: ListeningCalendar.current,
                artistNameConfiguration: .defaultValue, historyStore: history
            ) { local in
                XCTAssertEqual(service.snapshotsRevision, 0)
                previews.append(local.ranks.map(\.title))
            }
            XCTAssertEqual(previews, [["Local"]])
            XCTAssertEqual(service.snapshotsRevision, 1)
            XCTAssertEqual(board?.ranks.map(\.title), ["second", "first", "Local"])
            XCTAssertEqual(board?.ranks.map(\.playCount), [6, 5, 1])
        }
    }

    func testMusicFilteringSharesTheScanUntilClassificationOrSnapshotChanges() async throws {
        try await withSnapshotStore { store, directory in
            let source = makeSource()
            let now = Date()
            try await store.save(makeSnapshot(source: source, account: "a", fetchedAt: now))
            let service = ServerListeningStatsService(snapshotStore: store, now: { now }) { _ in
                self.makePayload(account: "b", playCount: 12)
            }
            _ = await service.loadCachedIfNeeded(for: source)
            let spoken = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
            let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent))
            defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
            let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"),
                                           temporaryLedger: true, defaults: defaults, spokenWordStore: spoken)
            defer { history.flush() }
            let first = try XCTUnwrap(service.musicPayloadTask(for: source, history: history))
            XCTAssertEqual(first, service.musicPayloadTask(for: source, history: history))
            let initial = await first.value
            XCTAssertEqual(initial.tracks.map(\.playCount), [3])
            let song = Song(id: "track-1", title: "Track", albumTitle: "Album", artistName: "Artist",
                            duration: 180, fileFormat: .mp3, filePath: "/track-1.mp3", sourceID: source.id)
            let revision = history.snapshotRevision
            history.record(song: song, startedAt: now, listenedSec: 120)
            XCTAssertNotEqual(revision.history, history.snapshotRevision.history)
            XCTAssertEqual(first, service.musicPayloadTask(for: source, history: history))

            spoken.setKind(.spokenWord, forSongIDs: [song.id])
            history.refreshClassification()
            let classified = try XCTUnwrap(service.musicPayloadTask(for: source, history: history))
            XCTAssertNotEqual(first, classified)
            let filtered = await classified.value
            XCTAssertTrue(filtered.tracks.isEmpty)
            await service.refreshSourceSnapshot(source)
            let refreshed = try XCTUnwrap(service.musicPayloadTask(for: source, history: history))
            let replacement = await refreshed.value
            XCTAssertEqual(replacement.accountFingerprint, "b")
            XCTAssertNil(service.musicPayloadTask(for: makeSource(username: "other"), history: history))
            try await service.clearCache()
            XCTAssertNil(service.musicPayloadTask(for: source, history: history))
        }
    }

    private func withSnapshotStore(
        _ body: (
            ServerListeningStatsSnapshotStore,
            URL
        ) async throws -> Void
    ) async throws {
        let directoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "primuse-listening-stats-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let store = ServerListeningStatsSnapshotStore(directoryURL: directoryURL)
        try await body(store, directoryURL)
    }

    private func makeSource(
        id: String = "server",
        username: String = "alice"
    ) -> MusicSource {
        MusicSource(
            id: id,
            name: "Server",
            type: .navidrome,
            host: "music.example.com",
            username: username,
            modifiedAt: Date(timeIntervalSince1970: 10)
        )
    }

    private func makePayload(
        account: String,
        playCount: Int = 3
    ) -> ServerListeningStatsPayload {
        ServerListeningStatsPayload(
            accountFingerprint: account,
            temporalDetail: .aggregate,
            tracks: [
                ServerListeningTrackAggregate(
                    remoteTrackID: "track-1",
                    title: "Track",
                    playCount: playCount,
                    lastPlayedAt: Date(timeIntervalSince1970: 100)
                ),
            ]
        )
    }

    private func makeSnapshot(
        source: MusicSource,
        account: String,
        fetchedAt: Date
    ) -> ServerListeningStatsSnapshot {
        ServerListeningStatsSnapshot(
            sourceID: source.id,
            sourceType: source.type,
            configurationFingerprint: ServerListeningStatsFingerprint.configuration(for: source),
            fetchedAt: fetchedAt,
            payload: makePayload(account: account)
        )
    }

    private enum FixtureError: Error {
        case offline
    }

    @MainActor
    private final class FetchProbe {
        var started = false
    }
}
